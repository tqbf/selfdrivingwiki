#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiFSCore

// pattern: Imperative Shell

/// Coordinates activation upgrades and readiness recovery on one serial
/// inference queue. The lock protects admissions and job bookkeeping.
// swiftlint:disable:next unchecked_sendable
final class DaemonSearchUpgradeRunner: @unchecked Sendable {
    private static let sourceBatch = 32
    private static let retirementPoll: Duration = .milliseconds(25)

    /// A successful check admits a write. Retirement closes admission and
    /// the job drain waits for writes already admitted. All state is guarded
    /// by `lock`, which is what makes the unchecked conformance safe.
    // swiftlint:disable:next unchecked_sendable
    private final class Fence: @unchecked Sendable {
        private let lock = NSLock()
        private var retired = false

        var isRetired: Bool { lock.withLock { retired } }

        func retire() {
            lock.withLock { retired = true }
        }

        func publish<Result>(_ body: () throws -> Result) rethrows -> Result? {
            guard !isRetired else { return nil }
            return try body()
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
        let fence = Fence()
        var activation: StartReply?
        var recoveryRunning = false
        var recoveryCursor: SourceID?
        var recoveryModelID: String?
        var readinessComplete = false
    }

    private struct Job: Sendable {
        let wikiID: WikiID
        let task: Task<Void, Never>
    }

    private let executor = DispatchQueue(label: "wikid.embedding-inference", qos: .utility)
    private let lock = NSLock()
    private let retirementDeadline: Duration
    private let recoveryInterval: Duration
    private let currentModel: @Sendable () -> SourceEmbeddingModel?
    private var admissions: [WikiID: Admission] = [:]
    private var jobs: [UUID: Job] = [:]
    private var retiredStores: [WikiID: [ObjectIdentifier: GRDBWikiStore]] = [:]
    private var readiness: Task<Void, Never>?
    private var configure: (@Sendable () async -> Void)?
    private var configuration: Task<Void, Never>?
    private var stopped = false

    init(
        retirementDeadline: Duration = .seconds(2),
        recoveryInterval: Duration = .seconds(30),
        currentModel: @escaping @Sendable () -> SourceEmbeddingModel? = { SourceEmbeddingModel.current() }
    ) {
        self.retirementDeadline = retirementDeadline
        self.recoveryInterval = recoveryInterval
        self.currentModel = currentModel
    }

    deinit {
        readiness?.cancel()
        configuration?.cancel()
        for job in jobs.values { job.task.cancel() }
    }

    func register(
        wikiID: WikiID,
        store: GRDBWikiStore,
        configure: @escaping @Sendable () async -> Void
    ) {
        lock.withLock {
            guard !stopped, admissions[wikiID] == nil else { return }
            admissions[wikiID] = Admission(store: store)
            self.configure = configure
            if let model = currentModel() {
                scheduleRecoveryLocked(wikiID: wikiID, model: model)
            }
            if readiness == nil {
                readiness = Task.detached(priority: .utility) { [weak self, recoveryInterval] in
                    while !Task.isCancelled {
                        guard await self?.reconcileReadyWikis() != nil else { return }
                        do {
                            try await Task.sleep(for: recoveryInterval)
                        } catch {
                            return
                        }
                    }
                }
            }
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
            let task = Task.detached(priority: .utility) { [self] in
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
            if let admission = admissions.removeValue(forKey: wikiID) {
                retireLocked(admission, wikiID: wikiID)
            }
            for job in jobs.values where job.wikiID == wikiID { job.task.cancel() }
        }
    }

    private func retireLocked(_ admission: Admission, wikiID: WikiID) {
        admission.fence.retire()
        let store = admission.store
        store.retireSourceEmbeddingJobs()
        guard store.hasActiveSourceEmbeddingJobs else { return }
        let identity = ObjectIdentifier(store)
        retiredStores[wikiID, default: [:]][identity] = store
        Task.detached(priority: .utility) { [weak self, weak store] in
            while store?.hasActiveSourceEmbeddingJobs == true {
                do {
                    try await Task.sleep(for: Self.retirementPoll)
                } catch {
                    return
                }
            }
            guard let self else { return }
            lock.withLock {
                retiredStores[wikiID]?.removeValue(forKey: identity)
                if retiredStores[wikiID]?.isEmpty == true { retiredStores[wikiID] = nil }
            }
        }
    }

    func isRunning(wikiID: WikiID) -> Bool {
        lock.withLock { admissions[wikiID]?.activation != nil }
    }

    func hasJobs(wikiID: WikiID) -> Bool {
        lock.withLock {
            retiredStores[wikiID] != nil || jobs.values.contains { $0.wikiID == wikiID }
        }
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
            readiness?.cancel()
            configuration?.cancel()
            for (wikiID, admission) in admissions { retireLocked(admission, wikiID: wikiID) }
            admissions.removeAll()
            for job in jobs.values { job.task.cancel() }
        }
    }

    private func readyModel() async -> SourceEmbeddingModel? {
        if let model = currentModel() { return model }
        let task = lock.withLock { () -> Task<Void, Never>? in
            if let configuration { return configuration }
            guard !stopped, let configure else { return nil }
            let task = Task.detached(priority: .utility) { [weak self] in
                await configure()
                guard let self else { return }
                lock.withLock { configuration = nil }
            }
            configuration = task
            return task
        }
        await task?.value
        return currentModel()
    }

    private func reconcileReadyWikis() async {
        guard let model = await readyModel(), !Task.isCancelled else { return }
        reconcileWithModel(model)
    }

    private func scheduleRecoveryLocked(wikiID: WikiID, model: SourceEmbeddingModel) {
        guard var admission = admissions[wikiID], !admission.recoveryRunning else { return }
        admission.recoveryRunning = true
        if admission.recoveryModelID != model.identifier {
            admission.recoveryModelID = model.identifier
            admission.recoveryCursor = nil
            admission.readinessComplete = false
        }
        admissions[wikiID] = admission

        let token = UUID()
        let fence = admission.fence
        let store = admission.store
        let cursor = admission.recoveryCursor
        let kind: SourceEmbeddingWorkKind = admission.readinessComplete ? .recovery : .readiness
        let task = Task.detached(priority: .utility) { [self] in
            let result = await recoverSources(
                wikiID: wikiID, store: store, model: model, fence: fence, kind: kind, cursor: cursor)
            lock.withLock {
                guard admissions[wikiID]?.fence === fence else { return }
                admissions[wikiID]?.recoveryRunning = false
                switch result {
                case .next(let nextCursor):
                    admissions[wikiID]?.recoveryCursor = nextCursor
                    if nextCursor == nil { admissions[wikiID]?.readinessComplete = true }
                case .retry:
                    break
                case .modelMismatch:
                    admissions[wikiID]?.recoveryCursor = nil
                    if let current = currentModel(), current.identifier != model.identifier {
                        scheduleRecoveryLocked(wikiID: wikiID, model: current)
                    }
                }
            }
        }
        trackJobLocked(task, wikiID: wikiID, token: token)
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

    private enum RecoveryResult {
        case next(SourceID?)
        case retry
        case modelMismatch
    }

    private func recoverSources(
        wikiID: WikiID,
        store: GRDBWikiStore,
        model: SourceEmbeddingModel,
        fence: Fence,
        kind: SourceEmbeddingWorkKind,
        cursor: SourceID?
    ) async -> RecoveryResult {
        do {
            guard currentModel()?.identifier == model.identifier else { return .modelMismatch }
            guard !Task.isCancelled,
                  try fence.publish({ try store.reconcileEmbeddingModel(model.identifier) }) != nil
            else { return .next(nil) }
            let sourceIDs = try store.sourceEmbeddingWork(
                model: model, kind: kind, limit: Self.sourceBatch, after: cursor)
            if !sourceIDs.isEmpty {
                DebugLog.store("wikid source embedding recovery \(wikiID.rawValue): visiting \(sourceIDs.count) pending sources")
            }
            for id in sourceIDs {
                guard !Task.isCancelled else { return .next(nil) }
                if await embedSource(id, model: model, store: store, fence: fence) == .modelMismatch {
                    return .modelMismatch
                }
            }
            return .next(sourceIDs.count == Self.sourceBatch ? sourceIDs.last : nil)
        } catch {
            DebugLog.store("wikid source embedding recovery \(wikiID.rawValue) failed: \(error)")
            return .retry
        }
    }

    private struct Work: Sendable {
        let pages: [(id: PageID, text: String)]
        let sources: [SourceID]
        let chats: [(id: ChatID, text: String)]
        var total: Int { pages.count + sources.count + chats.count }
    }

    private func collectWork(store: GRDBWikiStore, model: SourceEmbeddingModel, fence: Fence) throws -> Work {
        guard currentModel()?.identifier == model.identifier,
              try fence.publish({ try store.reconcileEmbeddingModel(model.identifier) }) != nil else {
            throw CancellationError()
        }
        var sources: [SourceID] = []
        while !Task.isCancelled {
            let batch = try store.sourceEmbeddingWork(
                model: model, kind: .upgrade, limit: Self.sourceBatch, after: sources.last)
            sources.append(contentsOf: batch)
            if batch.count < Self.sourceBatch { break }
        }
        try Task.checkCancellation()
        return Work(
            pages: store.missingPageEmbeddingWork(),
            sources: sources,
            chats: store.missingChatEmbeddingWork())
    }

    private func runActivation(
        wikiID: WikiID,
        store: GRDBWikiStore,
        fence: Fence,
        reply: StartReply,
        deliver: @escaping @Sendable (DaemonSearchUpgradeEvent) -> Void
    ) async {
        guard let model = await readyModel(), !Task.isCancelled else {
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
            reconcileWithModel(model)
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
                await offload {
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
                let outcome = await embedSource(id, model: model, store: store, fence: fence, upgrade: true)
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
        if !Task.isCancelled, let currentModel = currentModel() {
            reconcileWithModel(currentModel)
        }
    }

    private func reconcileWithModel(_ model: SourceEmbeddingModel) {
        lock.withLock {
            for wikiID in Array(admissions.keys) {
                scheduleRecoveryLocked(wikiID: wikiID, model: model)
            }
        }
    }

    private func embedSource(
        _ id: SourceID,
        model: SourceEmbeddingModel,
        store: GRDBWikiStore,
        fence: Fence,
        upgrade: Bool = false
    ) async -> SourceEmbeddingPublication? {
        let outcome: SourceEmbeddingPublication? = await offload {
            guard self.currentModel()?.identifier == model.identifier else { return .modelMismatch }
            do {
                let result = try store.reembedSourceIfNeeded(
                    sourceID: id, model: model,
                    shouldCancel: { fence.isRetired },
                    withPublication: { publish in
                        guard self.currentModel()?.identifier == model.identifier else { return .modelMismatch }
                        return try fence.publish(publish)
                    })
                if upgrade && result == .superseded {
                    _ = try fence.publish {
                        try store.markSourceUpgradeVisited(sourceID: id, model: model)
                    }
                }
                return result
            } catch {
                DebugLog.store("wikid source embedding for \(id.rawValue) failed: \(error)")
                return nil
            }
        }
        if outcome == .modelMismatch, let current = await readyModel(), !Task.isCancelled {
            do {
                _ = try fence.publish { try store.reconcileEmbeddingModel(current.identifier) }
            } catch {
                DebugLog.store("wikid: embedding model reconciliation failed: \(error)")
            }
        }
        return outcome
    }

    private func offload<Result: Sendable>(
        _ operation: @escaping @Sendable () -> Result
    ) async -> Result {
        await withCheckedContinuation { continuation in
            executor.async { continuation.resume(returning: operation()) }
        }
    }
}
#endif
