#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiFSCore

// pattern: Imperative Shell

/// Owns activation progress and store admission. Source jobs and model
/// readiness belong to the scheduler. Both use the same inference queue.
// swiftlint:disable:next unchecked_sendable
final class DaemonSearchUpgradeRunner: @unchecked Sendable {
    private static let sourceBatch = 32
    private static let retirementPoll: Duration = .milliseconds(25)

    /// Each source gets one entry until the actor receives this batch. The
    /// stream carries only a wake signal, so repeated writes do not queue tasks.
    // swiftlint:disable:next unchecked_sendable
    private final class WakeInbox: @unchecked Sendable {
        let signals = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        private let lock = NSLock()
        private var order: [SourceID] = []
        private var seen: Set<SourceID> = []
        private var needsScan = false

        func signal(_ sourceID: SourceID?) {
            lock.withLock {
                if let sourceID {
                    if seen.insert(sourceID).inserted { order.append(sourceID) }
                } else {
                    needsScan = true
                }
                signals.continuation.yield(())
            }
        }

        func take() -> (sources: [SourceID], scan: Bool) {
            lock.withLock {
                let result = (order, needsScan)
                order.removeAll()
                seen.removeAll()
                needsScan = false
                return result
            }
        }
    }

    private actor StartReply {
        private var reply: DaemonSearchUpgradeStartReply?
        private var waiters: [CheckedContinuation<DaemonSearchUpgradeStartReply, Never>] = []

        func value() async -> DaemonSearchUpgradeStartReply {
            if let reply { return reply }
            return await withCheckedContinuation { waiters.append($0) }
        }

        func send(_ reply: DaemonSearchUpgradeStartReply) {
            self.reply = reply
            for waiter in waiters { waiter.resume(returning: reply) }
            waiters.removeAll()
        }
    }

    private struct Admission: Sendable {
        let store: GRDBWikiStore
        let fence: DaemonEmbeddingFence
        let bus: WikiEventBus?
        let subscription: SubscriptionToken?
        let inbox: WakeInbox
        let registration: Task<Void, Never>
        let observer: Task<Void, Never>
        var activation: StartReply?

        func closeNotifications() {
            if let subscription { bus?.unsubscribe(subscription) }
            inbox.signals.continuation.finish()
            observer.cancel()
        }
    }

    private struct Job: Sendable {
        let wikiID: WikiID
        let task: Task<Void, Never>
    }

    private let executor: DaemonEmbeddingExecutor
    let sourceScheduler: SourceEmbeddingScheduler
    private let lock = NSLock()
    private let retirementDeadline: Duration
    private let currentModel: @Sendable () -> SourceEmbeddingModel?
    private var admissions: [WikiID: Admission] = [:]
    private var jobs: [UUID: Job] = [:]
    private var stopped = false

    init(
        retirementDeadline: Duration = .seconds(2),
        recoveryInterval: Duration = .seconds(30),
        currentModel: @escaping @Sendable () -> SourceEmbeddingModel? = { SourceEmbeddingModel.current() }
    ) {
        self.retirementDeadline = retirementDeadline
        self.currentModel = currentModel
        let executor = DaemonEmbeddingExecutor()
        self.executor = executor
        sourceScheduler = SourceEmbeddingScheduler(
            executor: executor, currentModel: currentModel,
            policy: .init(recoveryInterval: recoveryInterval))
    }

    deinit {
        for admission in admissions.values {
            admission.fence.retire()
            admission.store.retireSourceEmbeddingJobs()
            admission.closeNotifications()
        }
        for job in jobs.values { job.task.cancel() }
        let scheduler = sourceScheduler
        Task { await scheduler.shutdown() }
    }

    func register(
        wikiID: WikiID,
        store: GRDBWikiStore,
        configure: @escaping @Sendable () async -> Void
    ) {
        lock.withLock {
            guard !stopped, admissions[wikiID] == nil else { return }
            let fence = DaemonEmbeddingFence()
            let inbox = WakeInbox()
            let scheduler = sourceScheduler
            let bus = store.eventBus
            // Cache admission has already installed the bus. Capture subsequent
            // commits while the actor prepares its initial scan.
            let subscription = bus?.subscribe(nil) { event in
                guard event.kind == .source || event.kind == nil else { return }
                inbox.signal(event.kind == .source ? SourceID(rawValue: event.id) : nil)
            }
            let registration = Task(priority: .utility) {
                await scheduler.register(wikiID: wikiID, store: store, fence: fence, configure: configure)
            }
            let observer = Task(priority: .utility) {
                await registration.value
                for await _ in inbox.signals.stream {
                    guard !Task.isCancelled, !fence.isRetired else { return }
                    let wake = inbox.take()
                    if !wake.sources.isEmpty {
                        await scheduler.wake(wikiID: wikiID, fence: fence, sourceIDs: wake.sources)
                    }
                    if wake.scan { await scheduler.wake(wikiID: wikiID, fence: fence) }
                }
            }
            admissions[wikiID] = Admission(
                store: store, fence: fence, bus: bus, subscription: subscription,
                inbox: inbox, registration: registration, observer: observer)
        }
    }

    func start(
        wikiID: WikiID,
        store: GRDBWikiStore,
        deliver: @escaping @Sendable (DaemonSearchUpgradeEvent) -> Void
    ) async -> DaemonSearchUpgradeStartReply {
        let response = lock.withLock { () -> StartReply? in
            guard var admission = admissions[wikiID], admission.store === store else { return nil }
            if let activation = admission.activation { return activation }

            let activation = StartReply()
            admission.activation = activation
            admissions[wikiID] = admission
            let token = UUID()
            let fence = admission.fence
            let registration = admission.registration
            let task = Task.detached(priority: .utility) { [self] in
                await registration.value
                await runActivation(
                    wikiID: wikiID, store: store, fence: fence,
                    reply: activation, deliver: deliver)
            }
            trackJobLocked(task, wikiID: wikiID, token: token) { [weak self] in
                if self?.admissions[wikiID]?.fence === fence {
                    self?.admissions[wikiID]?.activation = nil
                }
            }
            return activation
        }
        guard let response else {
            return DaemonSearchUpgradeStartReply(outcome: .embedderUnavailable, total: 0)
        }
        return await response.value()
    }

    func retire(wikiID: WikiID) {
        lock.withLock {
            for job in jobs.values where job.wikiID == wikiID { job.task.cancel() }
            if let admission = admissions.removeValue(forKey: wikiID) {
                retireLocked(admission, wikiID: wikiID)
            }
        }
    }

    private func retireLocked(_ admission: Admission, wikiID: WikiID) {
        admission.fence.retire()
        let store = admission.store
        store.retireSourceEmbeddingJobs()
        admission.closeNotifications()
        let scheduler = sourceScheduler
        let fence = admission.fence
        let cleanup = Task(priority: .utility) {
            await scheduler.retire(wikiID: wikiID, fence: fence)
            await scheduler.drain(wikiID: wikiID)
        }
        // Fence retirement synchronizes with short scans and publications. An
        // admitted source call can still own the connection until inference
        // exits, so include its drain in the daemon's existing delete barrier.
        if fence.hasActiveAccess || store.hasActiveSourceEmbeddingJobs {
            trackJobLocked(cleanup, wikiID: wikiID, token: UUID())
        }
    }

    func isRunning(wikiID: WikiID) -> Bool {
        lock.withLock { admissions[wikiID]?.activation != nil }
    }

    func hasJobs(wikiID: WikiID) -> Bool {
        lock.withLock { jobs.values.contains { $0.wikiID == wikiID } }
    }

    func waitForRetirement(wikiID: WikiID) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: retirementDeadline)
        while hasJobs(wikiID: wikiID) {
            guard clock.now < deadline else { return false }
            do {
                try await clock.sleep(until: min(deadline, clock.now.advanced(by: Self.retirementPoll)))
            } catch {
                return false
            }
        }
        return true
    }

    func drain(wikiID: WikiID) async -> Bool {
        while hasJobs(wikiID: wikiID) {
            let tasks = lock.withLock { jobs.values.filter { $0.wikiID == wikiID }.map(\.task) }
            for task in tasks { await task.value }
            do {
                try await Task.sleep(for: Self.retirementPoll)
            } catch {
                return false
            }
        }
        return true
    }

    func shutdown() {
        lock.withLock {
            stopped = true
            for job in jobs.values { job.task.cancel() }
            for (wikiID, admission) in admissions { retireLocked(admission, wikiID: wikiID) }
            admissions.removeAll()
        }
        let scheduler = sourceScheduler
        Task { await scheduler.shutdown() }
    }

    private func trackJobLocked(
        _ task: Task<Void, Never>, wikiID: WikiID, token: UUID,
        onExitLocked: @escaping @Sendable () -> Void = {}
    ) {
        jobs[token] = Job(wikiID: wikiID, task: task)
        Task.detached(priority: .utility) { [weak self] in
            await task.value
            guard let self else { return }
            lock.withLock {
                onExitLocked()
                jobs[token] = nil
            }
        }
    }

    private struct Work: Sendable {
        let pages: [(id: PageID, text: String)]
        let sources: [SourceID]
        let chats: [(id: ChatID, text: String)]
        var total: Int { pages.count + sources.count + chats.count }
    }

    private func collectWork(store: GRDBWikiStore, model: SourceEmbeddingModel, fence: DaemonEmbeddingFence) throws -> Work {
        guard currentModel()?.identifier == model.identifier else { throw CancellationError() }
        var sources: [SourceID] = []
        while !Task.isCancelled {
            guard let batch = try fence.publish({
                try store.sourceEmbeddingWork(
                    model: model, kind: .upgrade, limit: Self.sourceBatch, after: sources.last)
            }) else { throw CancellationError() }
            sources.append(contentsOf: batch)
            if batch.count < Self.sourceBatch { break }
        }
        try Task.checkCancellation()
        guard let work = fence.publish({
            Work(pages: store.missingPageEmbeddingWork(),
                 sources: sources, chats: store.missingChatEmbeddingWork())
        }) else { throw CancellationError() }
        return work
    }

    private func runActivation(
        wikiID: WikiID,
        store: GRDBWikiStore,
        fence: DaemonEmbeddingFence,
        reply: StartReply,
        deliver: @escaping @Sendable (DaemonSearchUpgradeEvent) -> Void
    ) async {
        guard let model = await sourceScheduler.readyModel(wikiID: wikiID, fence: fence), !Task.isCancelled else {
            await reply.send(DaemonSearchUpgradeStartReply(outcome: .embedderUnavailable, total: 0))
            return
        }
        let work: Work
        do {
            work = try collectWork(store: store, model: model, fence: fence)
        } catch {
            DebugLog.store("wikid search upgrade scan failed: \(error)")
            await reply.send(DaemonSearchUpgradeStartReply(outcome: .embedderUnavailable, total: 0))
            return
        }
        guard work.total > 0 else {
            await reply.send(DaemonSearchUpgradeStartReply(outcome: .notNeeded, total: 0))
            return
        }

        await reply.send(DaemonSearchUpgradeStartReply(outcome: .started, total: work.total))
        var done = 0
        func emit(_ phase: DaemonSearchUpgradeEvent.Phase, state: DaemonSearchUpgradeEvent.State = .running) {
            deliver(DaemonSearchUpgradeEvent(
                wikiID: wikiID.rawValue, phase: phase, done: done, total: work.total, state: state))
        }

        func embedLoop<ID: Sendable>(
            _ items: [(id: ID, text: String)],
            phase: DaemonSearchUpgradeEvent.Phase,
            storeChunks: @escaping @Sendable (ID, [Data]) throws -> Void
        ) async {
            guard !Task.isCancelled else { return }
            emit(phase)
            for (id, text) in items {
                guard !Task.isCancelled else { return }
                await executor.run {
                    guard !fence.isRetired,
                          let chunks = model.embedChunks(for: text, shouldCancel: { fence.isRetired }),
                          !chunks.isEmpty, self.currentModel()?.identifier == model.identifier else { return }
                    do {
                        _ = try fence.publish { try storeChunks(id, chunks) }
                    } catch {
                        DebugLog.store("wikid search upgrade chunk write failed: \(error)")
                    }
                }
                guard !Task.isCancelled else { return }
                done += 1
                emit(phase)
            }
        }

        await embedLoop(work.pages, phase: .pages) { id, chunks in
            try store.storePageChunks(id: id, chunks: chunks)
        }
        var modelMismatch = false
        if !Task.isCancelled {
            emit(.sources)
            for id in work.sources {
                guard !Task.isCancelled else { break }
                let outcome = await sourceScheduler.runUpgradeSource(wikiID: wikiID, sourceID: id, fence: fence)
                if outcome == .modelMismatch {
                    modelMismatch = true
                    break
                }
                guard !Task.isCancelled else { break }
                done += 1
                emit(.sources)
            }
        }
        if !modelMismatch {
            await embedLoop(work.chats, phase: .chats) { id, chunks in
                try store.storeChatChunks(id: id, chunks: chunks)
            }
        }

        emit(.chats, state: Task.isCancelled || modelMismatch ? .failed : .complete)
    }
}
#endif
