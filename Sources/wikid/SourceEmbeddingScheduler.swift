#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiFSCore

// pattern: Imperative Shell

/// Serializes blocking embedding operations away from the Swift executor.
final class DaemonEmbeddingExecutor: Sendable {
    private let queue = DispatchQueue(label: "wikid.embedding-inference", qos: .utility)

    func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }
}

/// The lock serializes publication admission with retirement. An admitted
/// write can finish after retirement begins, so its owner must drain it.
// swiftlint:disable:next unchecked_sendable
final class DaemonEmbeddingFence: @unchecked Sendable {
    private let lock = NSLock()
    private var retired = false
    private var activeAccess = 0

    var isRetired: Bool { lock.withLock { retired } }
    var hasActiveAccess: Bool { lock.withLock { activeAccess > 0 } }

    func retire() {
        lock.withLock { retired = true }
    }

    func publish<Result>(_ work: () throws -> Result) rethrows -> Result? {
        let admitted = lock.withLock {
            guard !retired else { return false }
            activeAccess += 1
            return true
        }
        guard admitted else { return nil }
        defer { lock.withLock { activeAccess -= 1 } }
        return try work()
    }
}

actor SourceEmbeddingScheduler {
    struct Clock: Sendable {
        let now: @Sendable () -> Duration
        let sleepUntil: @Sendable (Duration) async throws -> Void

        static var continuous: Self {
            let clock = ContinuousClock()
            let origin = clock.now
            return Self(
                now: { origin.duration(to: clock.now) },
                sleepUntil: { try await clock.sleep(until: origin.advanced(by: $0)) })
        }
    }

    struct Policy: Sendable {
        let batchSize: Int
        let recoveryInterval: Duration
        let initialRetry: Duration
        let maximumRetry: Duration

        init(
            batchSize: Int = 32,
            recoveryInterval: Duration = .seconds(30),
            initialRetry: Duration = .seconds(1),
            maximumRetry: Duration = .seconds(30)
        ) {
            precondition(batchSize > 0 && recoveryInterval > .zero)
            precondition(initialRetry > .zero && maximumRetry >= initialRetry)
            self.batchSize = batchSize
            self.recoveryInterval = recoveryInterval
            self.initialRetry = initialRetry
            self.maximumRetry = maximumRetry
        }
    }

    private struct Retry {
        let delay: Duration
        let due: Duration
    }

    private struct Admission {
        let store: GRDBWikiStore
        let fence: DaemonEmbeddingFence
        let configure: @Sendable () async -> Void
        var reconciledModel: String?
        var readinessComplete = false
        var reconciliationRetry: Retry?
        var scanRetry: Retry?
        var scanCursor: SourceID?
        var rescan = false
        var nextRecovery: Duration
        var readinessWaiters: [CheckedContinuation<SourceEmbeddingModel?, Never>] = []
    }

    private struct Work: Hashable {
        enum Kind: Hashable {
            case scan
            case source(SourceID)
        }

        let wikiID: WikiID
        let incarnation: ObjectIdentifier
        let kind: Kind
    }

    private struct Pending {
        let queuedAt: Duration
        var retryUpgrade = false
        var upgradeWaiters: [CheckedContinuation<SourceEmbeddingPublication?, Never>] = []
    }

    private struct Active {
        let token = UUID()
        let work: Work
    }

    private enum SourceResult {
        case outcome(SourceEmbeddingPublication)
        case ineligible
        case retry
        case retired
    }

    private let executor: DaemonEmbeddingExecutor
    private let currentModel: @Sendable () -> SourceEmbeddingModel?
    private let clock: Clock
    private let policy: Policy
    private var admissions: [WikiID: Admission] = [:]
    private var registrations: [WikiID] = []
    private var fifo: [Work] = []
    private var pending: [Work: Pending] = [:]
    private var sourceRetries: [Work: Retry] = [:]
    private var active: Active?
    private var worker: Task<Void, Never>?
    private var configuration: Task<Void, Never>?
    private var configurationRetry: Retry?
    private var timer: Task<Void, Never>?
    private var timerDeadline: Duration?
    private var drainWaiters: [WikiID: [UUID: AsyncStream<Void>.Continuation]] = [:]
    private var idleWaiters: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var stopped = false

    init(
        executor: DaemonEmbeddingExecutor,
        currentModel: @escaping @Sendable () -> SourceEmbeddingModel? = { SourceEmbeddingModel.current() },
        clock: Clock = .continuous,
        policy: Policy = .init()
    ) {
        self.executor = executor
        self.currentModel = currentModel
        self.clock = clock
        self.policy = policy
    }

    deinit {
        timer?.cancel()
        worker?.cancel()
        configuration?.cancel()
    }

    func register(
        wikiID: WikiID,
        store: GRDBWikiStore,
        fence: DaemonEmbeddingFence,
        configure: @escaping @Sendable () async -> Void
    ) {
        guard !stopped, !fence.isRetired else { return }
        if let previous = admissions[wikiID] {
            guard previous.fence.isRetired else { return }
            retire(wikiID: wikiID, fence: previous.fence)
        }
        admissions[wikiID] = Admission(
            store: store, fence: fence, configure: configure,
            nextRecovery: clock.now() + policy.recoveryInterval)
        registrations.append(wikiID)
        requestScan(wikiID: wikiID, fence: fence)
        schedule()
    }

    func wake(wikiID: WikiID, fence: DaemonEmbeddingFence, sourceID: SourceID? = nil) {
        wake(wikiID: wikiID, fence: fence, sourceIDs: sourceID.map { [$0] } ?? [])
    }

    func wake(wikiID: WikiID, fence: DaemonEmbeddingFence, sourceIDs: [SourceID]) {
        guard matches(wikiID, fence) else { return }
        if sourceIDs.isEmpty {
            requestScan(wikiID: wikiID, fence: fence)
        }
        for sourceID in sourceIDs {
            enqueue(Work(wikiID: wikiID, incarnation: ObjectIdentifier(fence), kind: .source(sourceID)))
        }
        schedule()
    }

    func retire(wikiID: WikiID, fence: DaemonEmbeddingFence) {
        fence.retire()
        guard admissions[wikiID]?.fence === fence else { return }
        completeReadiness(wikiID, with: nil)
        admissions[wikiID] = nil
        registrations.removeAll { $0 == wikiID }
        let retired = ObjectIdentifier(fence)
        fifo.removeAll { $0.incarnation == retired }
        for key in pending.keys.filter({ $0.incarnation == retired }) {
            complete(pending.removeValue(forKey: key), with: nil)
        }
        sourceRetries = sourceRetries.filter { $0.key.incarnation != retired }
        schedule()
    }

    func drain(wikiID: WikiID) async {
        guard hasActiveWork(wikiID: wikiID) else { return }
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        drainWaiters[wikiID, default: [:]][id] = continuation
        for await _ in stream {}
        drainWaiters[wikiID]?[id] = nil
    }

    func hasActiveWork(wikiID: WikiID) -> Bool {
        active?.work.wikiID == wikiID
    }

    func shutdown() {
        stopped = true
        for wikiID in registrations {
            if let admission = admissions[wikiID] {
                retire(wikiID: wikiID, fence: admission.fence)
            }
        }
        timer?.cancel()
        timer = nil
        timerDeadline = nil
        configuration?.cancel()
        worker?.cancel()
        signalIdle()
    }

    func waitUntilIdle() async {
        recoverDueWikis(at: clock.now())
        schedule()
        guard worker != nil else { return }
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        idleWaiters[id] = continuation
        for await _ in stream {}
        idleWaiters[id] = nil
    }

    func readyModel() async -> SourceEmbeddingModel? {
        guard !stopped else { return nil }
        if let model = currentModel() {
            configurationRetry = nil
            return model
        }
        if let configuration {
            await configuration.value
            return stopped ? nil : currentModel()
        }
        guard canStart(configurationRetry, at: clock.now()),
              let wikiID = registrations.first, let configure = admissions[wikiID]?.configure else { return nil }
        let task = Task.detached(priority: .utility) { [weak self] in
            await configure()
            await self?.configurationFinished()
        }
        configuration = task
        await task.value
        return stopped ? nil : currentModel()
    }

    private func configurationFinished() {
        configuration = nil
        if !stopped, currentModel() == nil {
            configurationRetry = nextRetry(after: configurationRetry)
            DebugLog.store("wikid embedding model unavailable, retry in \(configurationRetry?.delay ?? .zero)")
        } else {
            configurationRetry = nil
        }
        schedule()
    }

    func readyModel(wikiID: WikiID, fence: DaemonEmbeddingFence) async -> SourceEmbeddingModel? {
        guard matches(wikiID, fence) else { return nil }
        if let model = currentModel(), admissions[wikiID]?.reconciledModel == model.identifier {
            return model
        }
        let now = clock.now()
        guard canStart(admissions[wikiID]?.reconciliationRetry, at: now),
              currentModel() != nil || canStart(configurationRetry, at: now) else { return nil }
        return await withCheckedContinuation { continuation in
            admissions[wikiID]?.readinessWaiters.append(continuation)
            requestScan(wikiID: wikiID, fence: fence)
            schedule()
        }
    }

    func runUpgradeSource(
        wikiID: WikiID, sourceID: SourceID, fence: DaemonEmbeddingFence
    ) async -> SourceEmbeddingPublication? {
        guard matches(wikiID, fence) else { return nil }
        let work = Work(wikiID: wikiID, incarnation: ObjectIdentifier(fence), kind: .source(sourceID))
        let now = clock.now()
        guard canStart(sourceRetries[work], at: now),
              canStart(admissions[wikiID]?.reconciliationRetry, at: now),
              currentModel() != nil || canStart(configurationRetry, at: now) else { return nil }
        return await withCheckedContinuation { continuation in
            enqueue(work)
            pending[work]?.upgradeWaiters.append(continuation)
            schedule()
        }
    }

    private func matches(_ wikiID: WikiID, _ fence: DaemonEmbeddingFence) -> Bool {
        !stopped && !fence.isRetired && admissions[wikiID]?.fence === fence
    }

    private func enqueue(_ work: Work) {
        guard pending[work] == nil else { return }
        pending[work] = Pending(queuedAt: clock.now())
        fifo.append(work)
    }

    private func requestScan(wikiID: WikiID, fence: DaemonEmbeddingFence) {
        let work = Work(wikiID: wikiID, incarnation: ObjectIdentifier(fence), kind: .scan)
        if admissions[wikiID]?.scanCursor != nil || active?.work == work {
            admissions[wikiID]?.rescan = true
        }
        enqueue(work)
    }

    private func schedule() {
        guard !stopped else { return }
        let now = clock.now()
        if worker == nil, nextWorkIndex(at: now) != nil,
           currentModel() != nil || canStart(configurationRetry, at: now) {
            worker = Task(priority: .utility) { [weak self] in await self?.run() }
        }
        armTimer(at: now)
    }

    private func nextWorkIndex(at now: Duration) -> Int? {
        fifo.firstIndex { work in
            guard let admission = admissions[work.wikiID], !admission.fence.isRetired,
                  ObjectIdentifier(admission.fence) == work.incarnation,
                  canStart(admission.reconciliationRetry, at: now) else { return false }
            return canStart(work.kind == .scan ? admission.scanRetry : sourceRetries[work], at: now)
        }
    }

    private func run() async {
        defer {
            worker = nil
            schedule()
            signalIdle()
        }
        while !stopped, nextWorkIndex(at: clock.now()) != nil {
            guard let model = await readyModel() else {
                parkModelWaiters()
                return
            }
            guard !stopped, let index = nextWorkIndex(at: clock.now()) else { return }
            let work = fifo.remove(at: index)
            guard let request = pending.removeValue(forKey: work),
                  let admission = admissions[work.wikiID] else { continue }
            let job = Active(work: work)
            active = job
            await perform(job, request: request, admission: admission, model: model)
            guard active?.token == job.token else { return }
            active = nil
            if let waiters = drainWaiters.removeValue(forKey: work.wikiID) {
                for waiter in waiters.values { waiter.finish() }
            }
        }
    }

    private func perform(_ job: Active, request: Pending, admission: Admission, model: SourceEmbeddingModel) async {
        let work = job.work
        guard await reconcile(job, admission: admission, model: model) else {
            complete(request, with: nil)
            if matches(work.wikiID, admission.fence) { requeue(work, carrying: request) }
            return
        }

        switch work.kind {
        case .scan:
            await scan(job, admission: admission, model: model)
        case .source(let sourceID):
            let result = await embed(work, sourceID: sourceID, request: request, admission: admission, model: model)
            guard isCurrent(job, admission) else {
                complete(request, with: nil)
                return
            }
            finishSource(result, work: work, request: request, admission: admission)
        }
    }

    private func reconcile(_ job: Active, admission: Admission, model: SourceEmbeddingModel) async -> Bool {
        let work = job.work
        if admission.reconciledModel != model.identifier {
            let reconciled = await executor.run { [currentModel] in
                do {
                    return try admission.fence.publish {
                        guard currentModel()?.identifier == model.identifier else { return false }
                        try admission.store.reconcileEmbeddingModel(model.identifier)
                        return true
                    } ?? false
                } catch {
                    DebugLog.store("wikid embedding model reconciliation failed wiki=\(work.wikiID.rawValue): \(error)")
                    return false
                }
            }
            guard isCurrent(job, admission) else { return false }
            guard reconciled, currentModel()?.identifier == model.identifier else {
                admissions[work.wikiID]?.reconciliationRetry = nextRetry(after: admission.reconciliationRetry)
                completeReadiness(work.wikiID, with: nil)
                parkUpgrades(in: work.wikiID)
                return false
            }
            admissions[work.wikiID]?.reconciledModel = model.identifier
            admissions[work.wikiID]?.reconciliationRetry = nil
            admissions[work.wikiID]?.readinessComplete = false
            admissions[work.wikiID]?.scanCursor = nil
            if work.kind != .scan {
                enqueue(Work(wikiID: work.wikiID, incarnation: work.incarnation, kind: .scan))
            }
        }
        completeReadiness(work.wikiID, with: model)
        return true
    }

    private func scan(_ job: Active, admission: Admission, model: SourceEmbeddingModel) async {
        let work = job.work
        guard let state = admissions[work.wikiID] else { return }
        let kind: SourceEmbeddingWorkKind = state.readinessComplete ? .recovery : .readiness
        let sources: [SourceID]? = await executor.run { [policy] in
            guard !admission.fence.isRetired else { return nil }
            do {
                return try admission.fence.publish {
                    try admission.store.sourceEmbeddingWork(
                        model: model, kind: kind, limit: policy.batchSize, after: state.scanCursor)
                }
            } catch {
                DebugLog.store("wikid source embedding scan failed wiki=\(work.wikiID.rawValue): \(error)")
                return nil
            }
        }
        guard isCurrent(job, admission) else { return }
        guard let sources else {
            admissions[work.wikiID]?.scanRetry = nextRetry(after: state.scanRetry)
            enqueue(work)
            return
        }
        admissions[work.wikiID]?.scanRetry = nil
        for sourceID in sources {
            enqueue(Work(wikiID: work.wikiID, incarnation: work.incarnation, kind: .source(sourceID)))
        }
        if sources.count == policy.batchSize {
            admissions[work.wikiID]?.scanCursor = sources.last
            enqueue(work)
        } else {
            admissions[work.wikiID]?.scanCursor = nil
            if admissions[work.wikiID]?.rescan == true {
                admissions[work.wikiID]?.rescan = false
                enqueue(work)
            } else {
                admissions[work.wikiID]?.readinessComplete = true
            }
        }
        DebugLog.store("wikid source embedding scan wiki=\(work.wikiID.rawValue) count=\(sources.count)")
    }

    private func embed(
        _ work: Work, sourceID: SourceID, request: Pending, admission: Admission, model: SourceEmbeddingModel
    ) async -> SourceResult {
        let upgrade = request.retryUpgrade || !request.upgradeWaiters.isEmpty
        let age = clock.now() - request.queuedAt
        return await executor.run { [currentModel, clock] in
            let label = "wiki=\(work.wikiID.rawValue) source=\(sourceID.rawValue)"
            guard !admission.fence.isRetired else { return .retired }
            guard currentModel()?.identifier == model.identifier else { return .outcome(.modelMismatch) }
            do {
                if !upgrade {
                    guard let eligible = try admission.fence.publish({
                        try admission.store.sourceEmbeddingWork(
                            model: model, kind: .readiness, limit: 1, sourceID: sourceID)
                    }) else { return .retired }
                    guard !eligible.isEmpty else {
                        DebugLog.store("wikid source embedding skipped \(label)")
                        return .ineligible
                    }
                }
                let started = clock.now()
                DebugLog.store("wikid source embedding started \(label) pending=\(age)")
                let outcome = try admission.store.reembedSourceIfNeeded(
                    sourceID: sourceID, model: model,
                    shouldCancel: { admission.fence.isRetired },
                    withPublication: { publish in
                        let publicationStart = clock.now()
                        let result: SourceEmbeddingPublication? = try admission.fence.publish {
                            guard currentModel()?.identifier == model.identifier else { return .modelMismatch }
                            return try publish()
                        }
                        DebugLog.store("wikid source embedding \(label) inference=\(publicationStart - started) publication=\(clock.now() - publicationStart)")
                        return result
                    })
                if upgrade && outcome == .superseded {
                    _ = try admission.fence.publish {
                        try admission.store.markSourceUpgradeVisited(sourceID: sourceID, model: model)
                    }
                }
                guard let outcome else { return admission.fence.isRetired ? .retired : .retry }
                DebugLog.store("wikid source embedding finished \(label) outcome=\(outcome) elapsed=\(clock.now() - started)")
                return .outcome(outcome)
            } catch {
                DebugLog.store("wikid source embedding failed \(label): \(error)")
                return .retry
            }
        }
    }

    private func finishSource(_ result: SourceResult, work: Work, request: Pending, admission: Admission) {
        switch result {
        case .retry:
            let retry = nextRetry(after: sourceRetries[work])
            sourceRetries[work] = retry
            requeue(work, carrying: request)
            if case .source(let sourceID) = work.kind {
                DebugLog.store("wikid source embedding retry wiki=\(work.wikiID.rawValue) source=\(sourceID.rawValue) delay=\(retry.delay)")
            }
            complete(request, with: nil)
        case .outcome(.modelMismatch):
            admissions[work.wikiID]?.reconciledModel = nil
            requestScan(wikiID: work.wikiID, fence: admission.fence)
            requeue(work, carrying: request)
            complete(request, with: .modelMismatch)
        case .outcome(let outcome):
            sourceRetries[work] = nil
            if outcome == .superseded {
                if pending[work] == nil {
                    enqueue(work)
                } else {
                    fifo.removeAll { $0 == work }
                    fifo.append(work)
                }
            }
            complete(request, with: outcome)
        case .ineligible, .retired:
            sourceRetries[work] = nil
            complete(request, with: nil)
        }
    }

    private func isCurrent(_ job: Active, _ admission: Admission) -> Bool {
        active?.token == job.token && matches(job.work.wikiID, admission.fence)
    }

    private func requeue(_ work: Work, carrying request: Pending) {
        enqueue(work)
        if request.retryUpgrade || !request.upgradeWaiters.isEmpty {
            pending[work]?.retryUpgrade = true
        }
    }

    private func nextRetry(after retry: Retry?) -> Retry {
        let delay = retry.map { min($0.delay * 2, policy.maximumRetry) } ?? policy.initialRetry
        return Retry(delay: delay, due: clock.now() + delay)
    }

    private func canStart(_ retry: Retry?, at now: Duration) -> Bool {
        retry.map { $0.due <= now } ?? true
    }

    private func complete(_ request: Pending?, with outcome: SourceEmbeddingPublication?) {
        for waiter in request?.upgradeWaiters ?? [] { waiter.resume(returning: outcome) }
    }

    private func completeReadiness(_ wikiID: WikiID, with model: SourceEmbeddingModel?) {
        let waiters = admissions[wikiID]?.readinessWaiters ?? []
        admissions[wikiID]?.readinessWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: model) }
    }

    private func parkUpgrades(in wikiID: WikiID) {
        for key in pending.keys.filter({ $0.wikiID == wikiID }) {
            guard let request = pending[key], !request.upgradeWaiters.isEmpty else { continue }
            complete(request, with: nil)
            pending[key]?.retryUpgrade = true
            pending[key]?.upgradeWaiters.removeAll()
        }
    }

    private func parkModelWaiters() {
        for wikiID in registrations {
            completeReadiness(wikiID, with: nil)
            parkUpgrades(in: wikiID)
        }
    }

    private func signalIdle() {
        guard worker == nil else { return }
        for waiter in idleWaiters.values { waiter.finish() }
        idleWaiters.removeAll()
    }

    private func armTimer(at now: Duration) {
        var deadlines = admissions.values.filter { !$0.fence.isRetired }.map(\.nextRecovery)
        // A ready retry stays represented by its FIFO entry until dispatched.
        deadlines += sourceRetries.values.map(\.due).filter { $0 > now }
        for admission in admissions.values {
            deadlines += [admission.reconciliationRetry?.due, admission.scanRetry?.due].compactMap { $0 }.filter { $0 > now }
        }
        if let due = configurationRetry?.due, due > now { deadlines.append(due) }
        let next = deadlines.min()
        guard next != timerDeadline else { return }
        timer?.cancel()
        timerDeadline = next
        timer = next.map { deadline in
            Task(priority: .utility) { [weak self, clock] in
                do {
                    try await clock.sleepUntil(deadline)
                    guard !Task.isCancelled else { return }
                    await self?.timerFired(deadline)
                } catch is CancellationError {
                    // The previous deadline was replaced or the daemon stopped.
                } catch {
                    DebugLog.store("wikid source embedding timer failed: \(error)")
                }
            }
        }
    }

    private func timerFired(_ deadline: Duration) {
        guard timerDeadline == deadline, !stopped else { return }
        timer = nil
        timerDeadline = nil
        recoverDueWikis(at: clock.now())
        schedule()
    }

    private func recoverDueWikis(at now: Duration) {
        for wikiID in registrations {
            guard let admission = admissions[wikiID], admission.nextRecovery <= now,
                  !admission.fence.isRetired else { continue }
            admissions[wikiID]?.nextRecovery = now + policy.recoveryInterval
            requestScan(wikiID: wikiID, fence: admission.fence)
        }
    }
}
#endif
