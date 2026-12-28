#if os(macOS)
import Foundation
import Synchronization
import Testing
import WikiCtlCore
import WikiDaemonContract
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiFSCore
import WikiFSEngine
@testable import WikiFS

// The live-socket proof that every app event stream rides the daemon's gRPC
// `SubscribeEvents` families (QUEUE + CHAT + REGISTRY) and decodes
// identically to the XPC firehose it replaced, plus the `waitForCompletion`
// semantics the queue callers rely on.
//
// Every wait is bounded (the watchdog pattern from AppDaemonAdmissionTests)
// and the suite is serialized + time-limited — live gRPC servers on private
// temp sockets.

@Suite("App Daemon event families (live sockets)", .serialized, .timeLimit(.minutes(6)))
struct AppDaemonEventFamiliesTests {

    // MARK: - (a) Queue lifecycle parity with the XPC envelope path

    /// A queue item driven through its lifecycle produces the same events
    /// the app's sink decodes today: each XPC `QueueEventEnvelope` fixture,
    /// converted by the daemon-side seam (`AppDaemonQueueEvent(envelope:)`)
    /// and streamed over the QUEUE family, decodes — through the feed and
    /// the sink — into the same `QueueEvent` the envelope's own
    /// `toQueueEvent()` yields, in order.
    @Test("queue lifecycle over gRPC decodes identically to the XPC envelope path")
    func queueLifecycleMatchesXPCEnvelopeFixtures() async throws {
        let harness = try await TestHarness.make()
        defer { harness.stopInBackground() }
        let fixture = try await Fixture.admitted(harness, connectionID: "queue-lifecycle")

        let received = Mutex<[QueueEvent]>([])
        let expected = Self.lifecycleFixtures().count
        let collector = Task {
            for await event in fixture.sink.events {
                let done = received.withLock { events -> Bool in
                    events.append(event)
                    return events.count == expected
                }
                if done { break }
            }
        }
        defer { collector.cancel() }
        try await Fixture.awaitSubscriptions(harness, atLeast: 1)

        // The daemon-side seam: exactly what `pushQueueEvent` ships.
        for envelope in Self.lifecycleFixtures() {
            guard let proto = AppDaemonQueueEvent(envelope: envelope) else {
                Issue.record("lifecycle fixture \(envelope.kind.rawValue) must convert")
                continue
            }
            harness.hub.publish(queueEvent: proto)
        }

        try await Self.awaitBounded(
            until: { received.withLock { $0.count } >= expected },
            timeout: .seconds(5), label: "lifecycle events")
        collector.cancel()

        // Decode parity: the gRPC frames decode to the same QueueEvents the
        // XPC envelopes decode to, in order. (QueueEvent is not Equatable;
        // the fixtures are fully deterministic, so the descriptions compare.)
        let events = received.withLock { $0 }
        #expect(events.count == expected)
        for (index, envelope) in Self.lifecycleFixtures().enumerated()
        where index < events.count {
            let decoded = envelope.toQueueEvent().map(String.init(describing:)) ?? "nil"
            #expect(
                String(describing: events[index]) == decoded,
                "event \(index) (\(envelope.kind.rawValue)) decoded differently over gRPC")
        }
    }

    // MARK: - (b) A chat event reaches the sink

    @Test("chat sync update reaches the sink demuxed by chat id")
    func chatSyncUpdateReachesTheSink() async throws {
        let harness = try await TestHarness.make()
        defer { harness.stopInBackground() }
        let fixture = try await Fixture.admitted(harness, connectionID: "chat-event")

        let chatID = ChatID(rawValue: "01HZY4WXQ8PJ7RKP3GV9X8QW6T")
        let update = Self.makeSyncUpdate(sequence: 7)
        let envelope = QueueEventEnvelope.chatSyncUpdate(chatID: chatID, update: update)
        guard let proto = AppDaemonChatEvent(envelope: envelope) else {
            Issue.record("chatSyncUpdate envelope must convert")
            return
        }

        let received = Mutex<[(ChatID, ChatSyncUpdate)]>([])
        let collector = Task {
            for await (chatID, update) in fixture.sink.chatEnvelopes {
                received.withLock { $0.append((chatID, update)) }
                break
            }
        }
        defer { collector.cancel() }
        try await Fixture.awaitSubscriptions(harness, atLeast: 2) // queue + chat loops

        harness.hub.publish(chatEvent: proto)
        try await Self.awaitBounded(
            until: { !received.withLock({ $0 }).isEmpty },
            timeout: .seconds(5), label: "chat update")
        collector.cancel()

        let updates = received.withLock { $0 }
        #expect(updates.count == 1)
        #expect(updates.first?.0 == chatID)
        #expect(updates.first?.1 == update)
    }

    // MARK: - (c) A registry change reloads the registry

    @Test("registry change over gRPC reloads the registry client")
    @MainActor
    func registryChangeReloadsTheRegistry() async throws {
        let harness = try await TestHarness.make()
        defer { harness.stopInBackground() }

        // A real registry client over a fixture wikis.json; the stub invoker
        // never mutates anything (lifecycle ops are not under test here).
        let container = Fixture.tempContainer()
        let wiki = WikiDescriptor(
            id: WikiID(rawValue: TestHarness.fixtureWikiID),
            displayName: "Before", createdAt: Date(timeIntervalSince1970: 1),
            lastUsedAt: Date(timeIntervalSince1970: 1))
        try Fixture.writeWikisJSON([wiki], into: container)
        let registry = WikiRegistryClient(
            containerDirectory: container, accessMode: .remote,
            daemonInvoker: NoopRegistryInvoker())

        let router = DaemonStoreEventRouter(registryClient: registry)
        router.startRegistryEvents(bootstrap: {
            try await Fixture.admittedClient(harness, connectionID: "registry-feed")
        })

        // Mutate the FILE (the daemon's authoritative write) and publish the
        // corresponding registry event; the reload must observe it.
        let renamed = WikiDescriptor(
            id: wiki.id, displayName: "After",
            createdAt: wiki.createdAt, lastUsedAt: wiki.lastUsedAt)
        try Fixture.writeWikisJSON([renamed], into: container)
        try await Fixture.awaitSubscriptions(harness, atLeast: 1)
        harness.hub.publish(kind: .renamed, wikiIDRawValue: TestHarness.fixtureWikiID,
                            displayName: "After")

        try await Self.awaitBounded(until: {
            await MainActor.run { registry.wikis.first?.displayName == "After" }
        }, timeout: .seconds(5), label: "registry reload")
    }

    // MARK: - (d) waitForCompletion semantics

    @Test("waitForCompletion resolves with the payload on completion and failure")
    func waitForCompletionResolvesPayload() async throws {
        // The snapshot shows the item non-terminal (queued), so the wait
        // goes to the stream; the terminal events then resolve it.
        let harness = try await TestHarness.make(
            snapshotItems: [Self.runningItem(state: .queued)])
        defer { harness.stopInBackground() }
        let fixture = try await Fixture.admitted(harness, connectionID: "wait-completion")
        let proxy = fixture.proxy
        try await Fixture.awaitSubscriptions(harness, atLeast: 2)

        // Completed: the terminal event resolves .success. The settle delay
        // lets the wait task establish its broadcaster subscription BEFORE
        // the frame is published (the subscription lives inside the task).
        let completed = Task { try await proxy.waitForCompletion(of: Self.waitItemID) }
        try await Fixture.awaitSubscriptions(harness, atLeast: 2)
        try await Task.sleep(for: .milliseconds(200))
        harness.hub.publish(queueEvent: Self.completedFrame())
        let completedResult = try await Self.awaitBoundedValue(
            of: completed, timeout: .seconds(5), label: "completion")
        guard case .success = completedResult else {
            Issue.record("expected a success payload, got \(completedResult)")
            return
        }

        // Failed: the error message rides the payload translation.
        let failed = Task { try await proxy.waitForCompletion(of: Self.waitItemID) }
        try await Task.sleep(for: .milliseconds(200))
        harness.hub.publish(queueEvent: Self.failedFrame("worker boom"))
        let failedResult = try await Self.awaitBoundedValue(
            of: failed, timeout: .seconds(5), label: "failure")
        guard case .failure(let failure as QueueItemCompletionError) = failedResult else {
            Issue.record("expected a failure payload, got \(failedResult)")
            return
        }
        #expect(failure == QueueItemCompletionError(message: "worker boom"))
    }

    @Test("waitForCompletion honors the timeout bound and cancellation")
    func waitForCompletionHonorsTimeoutAndCancellation() async throws {
        // The snapshot shows the item non-terminal and no event ever comes.
        let harness = try await TestHarness.make(
            snapshotItems: [Self.runningItem(state: .queued)])
        defer { harness.stopInBackground() }
        let fixture = try await Fixture.admitted(harness, connectionID: "wait-timeout",
                                                 completionWaitBound: .milliseconds(300))
        let proxy = fixture.proxy
        try await Fixture.awaitSubscriptions(harness, atLeast: 2)

        // Timeout: the bounded wait throws the same shape the XPC transport
        // produced (DaemonXPCError.timeout).
        let timedOut = Task { try await proxy.waitForCompletion(of: Self.waitItemID) }
        do {
            _ = try await Self.awaitBoundedValue(
                of: timedOut, timeout: .seconds(5), label: "timeout")
            Issue.record("expected a timeout throw")
        } catch let error as DaemonXPCError {
            guard case .timeout = error else {
                Issue.record("expected .timeout, got \(error)")
                return
            }
        }

        // Cancellation: cancelling the waiting task ends the wait promptly.
        let cancelled = Task { try await proxy.waitForCompletion(of: Self.waitItemID) }
        try await Task.sleep(for: .milliseconds(100))
        cancelled.cancel()
        do {
            _ = try await Self.awaitBoundedValue(
                of: cancelled, timeout: .seconds(3), label: "cancellation")
            Issue.record("expected a cancellation throw")
        } catch is CancellationError {
            // The awaited shape.
        }
    }

    // MARK: - (e) Re-subscribe survival

    @Test("a re-subscribed stream delivers events the old path would have delivered")
    func resubscribedStreamDeliversSubsequentEvents() async throws {
        let harness = try await TestHarness.make()
        defer { harness.stopInBackground() }

        // The feed's session re-admits on rejection (the coordinator's
        // bootstrap shape), so revoking the first session forces the
        // stream's resubscribe path.
        let reAdmission = try await Fixture.ReAdmission(harness: harness, connectionID: "resub-feed")
        let commands = GRPCQueueSession(client: reAdmission.client, bootstrap: reAdmission.bootstrap)
        let feed = GRPCQueueEventFeed(session: commands)
        let sink = DaemonQueueEventSink()
        sink.attach(feed)

        let received = Mutex<[QueueEvent]>([])
        let collector = Task {
            for await event in sink.events {
                let done = received.withLock { events -> Bool in
                    events.append(event)
                    return events.count == 2
                }
                if done { break }
            }
        }
        defer { collector.cancel() }
        try await Fixture.awaitSubscriptions(harness, atLeast: 2)

        // Event before the interruption.
        harness.hub.publish(queueEvent: Self.frame(QueueEventEnvelope(
            from: .enqueued(Self.runningItem(state: .queued)))!))
        try await Self.awaitBounded(
            until: { received.withLock { $0.count } >= 1 },
            timeout: .seconds(5), label: "pre-resubscribe event")

        // Force the stream to die: revoke this admission. The feed
        // re-bootstraps and resubscribes (bounded backoff).
        harness.store.revokeSession(connectionID: "resub-feed")
        try await Fixture.awaitResubscription(harness)

        // Event after the resubscribe — the old XPC path re-registered the
        // sink on interruption and delivered this; the gRPC path must too.
        harness.hub.publish(queueEvent: Self.frame(QueueEventEnvelope(
            from: .started(Self.runningItem(state: .running)))!))
        try await Self.awaitBounded(
            until: { received.withLock { $0.count } >= 2 },
            timeout: .seconds(10), label: "post-resubscribe event")
        collector.cancel()

        let events = received.withLock { $0 }
        #expect(events.count == 2)
        #expect(String(describing: events.first) == String(describing: Optional(QueueEvent.enqueued(Self.runningItem(state: .queued)))))
        #expect(String(describing: events.last) == String(describing: Optional(QueueEvent.started(Self.runningItem(state: .running)))))
    }

    // MARK: - Fixtures

    private static let waitItemID = QueueItem.ID(rawValue: "01HZY4WXQ8PJ7RKP3GV9X8QW4T")

    /// The daemon-side seam under test: envelope → proto frame.
    private static func frame(_ envelope: QueueEventEnvelope) -> AppDaemonQueueEvent {
        AppDaemonQueueEvent(envelope: envelope)!
    }

    /// Terminal queue-event frames for the completion-wait tests. They must
    /// carry the WAITED-FOR item's id — the wait matches on it.
    private static func completedFrame() -> AppDaemonQueueEvent {
        AppDaemonQueueEvent(envelope: QueueEventEnvelope(
            from: .completed(waitItem(state: .completed)))!)!
    }
    private static func failedFrame(_ message: String) -> AppDaemonQueueEvent {
        AppDaemonQueueEvent(envelope: QueueEventEnvelope(
            from: .failed(waitItem(state: .failed), error: message))!)!
    }

    private static func waitItem(state: QueueItemState) -> QueueItem {
        QueueItem(
            id: waitItemID,
            queue: .extraction,
            wikiID: WikiID(rawValue: TestHarness.fixtureWikiID),
            payload: QueueItemPayload(sourceIDs: [SourceID(rawValue: "01HZY4WXQ8PJ7RKP3GV9X8QW5T")]),
            state: state,
            orderingKey: 1,
            attempt: 1,
            error: state == .failed ? "boom" : nil,
            createdAt: 1_700_000_000_000)
    }

    /// The lifecycle fixtures, in daemon emission order. These are the same
    /// envelopes the XPC firehose carried (the daemon built them with
    /// `QueueEventEnvelope(from:)`).
    private static func lifecycleFixtures() -> [QueueEventEnvelope] {
        let queued = runningItem(state: .queued)
        let done = runningItem(state: .completed)
        return [
            QueueEventEnvelope(from: .enqueued(queued))!,
            QueueEventEnvelope(from: .started(runningItem(state: .running)))!,
            QueueEventEnvelope(from: .progress(queued.id, line: "extracting page 2"))!,
            QueueEventEnvelope(from: .completed(done))!,
            QueueEventEnvelope(from: .failed(runningItem(state: .failed), error: "boom"))!,
            QueueEventEnvelope(from: .cancelled(runningItem(state: .cancelled)))!,
        ]
    }

    private static func runningItem(state: QueueItemState) -> QueueItem {
        QueueItem(
            id: QueueItem.ID(rawValue: "01HZY4WXQ8PJ7RKP3GV9X8QW3T"),
            queue: .extraction,
            wikiID: WikiID(rawValue: TestHarness.fixtureWikiID),
            payload: QueueItemPayload(sourceIDs: [SourceID(rawValue: "01HZY4WXQ8PJ7RKP3GV9X8QW5T")]),
            state: state,
            orderingKey: 1,
            attempt: 1,
            error: state == .failed ? "boom" : nil,
            createdAt: 1_700_000_000_000)
    }

    /// The minimal chat sync fixture (the ChatDaemonCoordinatorTests shape).
    private static func makeSyncUpdate(sequence: Int64) -> ChatSyncUpdate {
        ChatSyncUpdate(
            reason: .sessionEvent(.started(turnID: ChatTurnID(rawValue: "turn-1"))),
            projection: ChatSyncProjection(
                chatID: ChatID(rawValue: "01HZY4WXQ8PJ7RKP3GV9X8QW6T"),
                generation: ChatSessionGenerationID(rawValue: "generation-1"),
                lifecycle: .ready,
                activeTurn: nil,
                queuedTurns: [],
                attention: .none,
                capabilities: .unavailable,
                providerState: ChatProviderState(
                    providerID: ProviderID(rawValue: "provider-1"),
                    modelID: ModelID(rawValue: "model-1"),
                    providerSessionID: nil),
                usage: nil,
                diagnostics: ChatDiagnosticsState(),
                transcriptOverlay: [],
                committedCursor: .zero,
                lastIncludedSequence: ChatUpdateSequence(rawValue: sequence),
                pendingPermission: nil,
                runMetadata: .empty))
    }

    /// The watchdog's own error, distinct from every RPC outcome (the
    /// AppDaemonAdmissionTests pattern).
    private struct Watchdog: Error {}

    /// Bounded condition wait: polls until the condition holds or the
    /// watchdog fires (never blocks the cooperative pool). File-shared with
    /// the Fixture helpers below.
    static func awaitBounded(
        until condition: @escaping @Sendable () async -> Bool, timeout: Duration, label: String
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                while !(await condition()) {
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                Issue.record("'\(label)' not observed within \(timeout)")
                throw Watchdog()
            }
            try await group.next()
            group.cancelAll()
        }
    }

    /// Bounded task-result wait.
    private static func awaitBoundedValue<T: Sendable>(
        of task: Task<T, Error>, timeout: Duration, label: String
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await task.value }
            group.addTask {
                try await Task.sleep(for: timeout)
                Issue.record("'\(label)' not settled within \(timeout)")
                throw Watchdog()
            }
            let first = try await group.next()
            group.cancelAll()
            guard let first else { throw Watchdog() }
            return first
        }
    }
}

/// The live harness: listener + provider + hub + store over a private temp
/// container, with a wired `getQueueSnapshot` handler.
private struct TestHarness {
    static let fixtureWikiID = "01HZY4WXQ8PJ7RKP3GV9X8QW2T"

    let container: URL
    let listener: DaemonGRPCListener
    let store: DaemonSessionStore
    let hub: DaemonRegistryEventHub

    static func makeContainer() throws -> URL {
        let suffix = String(format: "%08llx", UInt64.random(in: 0 ..< UInt64.max))
        let base = URL(fileURLWithPath: "/tmp/wg-ev-\(suffix)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    static func make(snapshotItems: [QueueItem] = []) async throws -> TestHarness {
        let resolved = try makeContainer()
        let hub = DaemonRegistryEventHub()
        let store = DaemonSessionStore()
        var handlers = AppDaemonServiceProvider.Handlers(listWikis: { AppDaemonListWikisReply() })
        let items = snapshotItems
        handlers.getQueueSnapshot = { _, _ in
            .with {
                $0.rows = items.enumerated().map { index, item in
                    var row = AppDaemonQueueSnapshotRow()
                    row.itemID.value = item.id.rawValue
                    row.wikiID.value = item.wikiID.rawValue
                    row.kind = .transcription
                    row.state = switch item.state {
                    case .queued: .queued
                    case .running: .running
                    case .completed: .completed
                    case .failed: .failed
                    case .cancelled: .cancelled
                    }
                    row.order = UInt64(index)
                    row.attempt = UInt64(item.attempt)
                    row.enqueuedAt = .init(date: Date(timeIntervalSince1970: 1_700_000_000))
                    row.itemPayload = GRPCQueuePayload.encode(item.payload)
                    row.workKind = GRPCQueuePayload.encodeKind(item.queue)
                    row.orderingKey = item.orderingKey
                    return row
                }
            }
        }
        let provider = AppDaemonServiceProvider(store: store, hub: hub, handlers: handlers)
        let listener = try DaemonGRPCListener(
            containerDirectory: resolved,
            provider: provider,
            wikiAPIProvider: WikiApiServiceProvider(
                authorizer: SessionAuthorizer(store: store),
                principal: { _ in WikiApiServiceProvider.Principal(login: NSUserName()) },
                reads: .init()),
            onShutdown: { store.revokeAll(); hub.closeAll() })
        try listener.start()
        try await listener.waitUntilServing(timeout: .seconds(10))
        return TestHarness(
            container: resolved, listener: listener, store: store, hub: hub)
    }

    func admissionOffer(connectionID: String) -> AppDaemonAdmission? {
        guard let offer = store.admissionOffer(
            socketPath: listener.socketPath, connectionID: connectionID)
        else { return nil }
        return AppDaemonAdmission(
            socketPath: offer.socketPath,
            bootstrapCredentialHex: offer.bootstrapCredentialHex,
            daemonInstanceID: offer.daemonInstanceID,
            expiresAt: offer.expiresAt)
    }

    func stopInBackground() {
        let listener = listener
        Task.detached(priority: .utility) {
            await listener.stop()
        }
        // Test-teardown/cleanup: the failure path is the assertion above.
        // swiftlint:disable:next silent_try_optional
        try? FileManager.default.removeItem(at: container)
    }
}

/// A registry invoker that never mutates (lifecycle ops are not under test).
private struct NoopRegistryInvoker: WikiRegistryDaemonInvoker {
    func createWiki(name: String) async throws -> WikiDescriptor {
        WikiDescriptor.make(displayName: name)
    }
    func renameWiki(id: WikiID, to name: String) async throws -> Bool { true }
    func deleteWiki(id: WikiID) async throws -> Bool { true }
}

/// Everything one test needs on top of the harness: an admitted session, the
/// session-scoped commands, the feed-fed sink, and the queue proxy.
private struct Fixture {
    let sink: DaemonQueueEventSink
    let proxy: XPCQueueEngineProxy

    /// One admitted session client (fresh admission each call).
    static func admittedClient(
        _ harness: TestHarness, connectionID: String
    ) async throws -> AppDaemonSessionClient {
        guard let admission = harness.admissionOffer(connectionID: connectionID) else {
            throw AppDaemonFailure(code: .unauthenticated, message: "admission refused")
        }
        let client = try AppDaemonSessionClient(admission: admission)
        try await client.bootstrap()
        return client
    }

    /// The feed+sink+proxy stack on one admitted admission.
    static func admitted(
        _ harness: TestHarness, connectionID: String,
        completionWaitBound: Duration = .seconds(Int(DaemonWorkloadClient.defaultTimeout))
    ) async throws -> Fixture {
        let commands = GRPCQueueSession(
            client: try await admittedClient(harness, connectionID: connectionID),
            bootstrap: nil)
        let feed = GRPCQueueEventFeed(session: commands)
        let sink = DaemonQueueEventSink()
        sink.attach(feed)
        let proxy = XPCQueueEngineProxy(
            workloadClient: try DaemonWorkloadClient(socketContainerDirectory: harness.container),
            eventSink: sink,
            queueCommands: GRPCQueueCommandClient(session: commands),
            completionWaitBound: completionWaitBound)
        return Fixture(sink: sink, proxy: proxy)
    }

    /// The bootstrap closure + first client for the re-admission shape (the
    /// coordinator's reconnect: a revoked session re-admits fresh).
    struct ReAdmission: Sendable {
        let client: AppDaemonSessionClient
        let bootstrap: @Sendable () async throws -> AppDaemonSessionClient

        init(harness: TestHarness, connectionID: String) async throws {
            let harnessBox = HarnessBox(harness: harness)
            self.client = try await Fixture.admittedClient(
                harnessBox.harness, connectionID: connectionID)
            self.bootstrap = {
                guard let admission = harnessBox.harness.admissionOffer(
                    connectionID: connectionID + "-re") else {
                    throw AppDaemonFailure(code: .unauthenticated, message: "re-admission refused")
                }
                let client = try AppDaemonSessionClient(admission: admission)
                try await client.bootstrap()
                return client
            }
        }
    }

    /// Sendable box so the bootstrap closure can carry the harness (the
    /// listener/store/hub are all internally synchronized).
    final class HarnessBox: @unchecked Sendable {
        let harness: TestHarness
        init(harness: TestHarness) { self.harness = harness }
    }

    /// Poll until the hub sees the expected subscriber count.
    static func awaitSubscriptions(_ harness: TestHarness, atLeast minimum: Int) async throws {
        try await AppDaemonEventFamiliesTests.awaitBounded(
            until: { harness.hub.subscriptionCount >= minimum },
            timeout: .seconds(5), label: "subscriptions >= \(minimum)")
    }

    /// Poll through a resubscribe: the count first DROPS (the revoked
    /// stream's subscriber leaves the hub) then climbs back.
    static func awaitResubscription(_ harness: TestHarness) async throws {
        try await AppDaemonEventFamiliesTests.awaitBounded(
            until: { harness.hub.subscriptionCount < 2 },
            timeout: .seconds(5), label: "stream drop")
        try await AppDaemonEventFamiliesTests.awaitBounded(
            until: { harness.hub.subscriptionCount >= 2 },
            timeout: .seconds(5), label: "resubscribed")
    }

    static func tempContainer() -> URL {
        let suffix = String(format: "%08llx", UInt64.random(in: 0 ..< UInt64.max))
        let base = URL(fileURLWithPath: "/tmp/wg-ev-reg-\(suffix)", isDirectory: true)
        // Test-teardown/cleanup: the failure path is the assertion below.
        // swiftlint:disable:next silent_try_optional
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    static func writeWikisJSON(_ wikis: [WikiDescriptor], into container: URL) throws {
        // The registry's own persistence shape (iso8601 dates, keyed envelope)
        // — the file the daemon's mutations rewrite.
        try WikiRegistry(wikis: wikis).save(to: container)
    }
}
#endif
