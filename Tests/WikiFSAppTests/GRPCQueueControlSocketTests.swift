#if os(macOS)
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import Testing
import WikiCtlCore
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiFSCore
import WikiFSEngine
import WikiFSTypes
@testable import wikid

/// The four queue lane controls (`PauseQueue`, `ResumeQueue`, `HaltQueue`,
/// `CancelAllInFlight`) served over a real gRPC socket by the real daemon
/// handlers (`makeGRPCStoreHandlers`) and driven by the exact app-side client
/// the queue engine proxy uses (`GRPCQueueCommandClient`).
///
/// The controls must name the extraction lane — the full `QueueWorkKind`
/// schema carries `EXTRACTION`, and the legacy transcription value targets
/// the extraction lane because the lanes merged (`QueueKind.canonical`).
/// Cancel-all must cancel app-wide when the request carries no wiki id (the
/// scope the app's cancel command and quit path rely on) and stay wiki-scoped
/// when it does.
///
/// Live work is simulated by planting `.running` rows through a direct
/// `QueueStore` connection on the daemon's `queue.sqlite` after the engine
/// has started: `cancelItem` and `requeue` transition store-only rows fine,
/// and the startup `resetRunningToQueued` runs only in `QueueEngine.start()`,
/// so rows planted after the first RPC keep their state. No test blocks the
/// cooperative pool; the socket readiness probe waits on `Task.sleep`.
@Suite(.serialized, .timeLimit(.minutes(6)))
struct GRPCQueueControlSocketTests {

    // MARK: - Fixture

    private struct FixtureHandle {
        let daemon: WikiDaemon
        let store: QueueStore
        let sessionClient: AppDaemonSessionClient
        let queueClient: GRPCQueueCommandClient

        func makeWiki(_ name: String) throws -> WikiID {
            let data = try #require(daemon.testFixtureCreateWiki(name: name))
            return try JSONDecoder().decode(WikiDescriptor.self, from: data).id
        }

        /// Plant a `.running` row on the given lane and wiki, bypassing the
        /// engine (no worker needed). Enqueue + `markRunning` happen with no
        /// await between them, so no engine dispatch scan can claim the row
        /// while it is momentarily `.queued`.
        func plantRunningItem(lane: QueueKind, wiki: WikiID) throws -> QueueItem.ID {
            // Canonical 26-char ULID shape: `GetQueueSnapshot` decodes every
            // row's payload through the typed mapping, which validates ids.
            let payload = QueueItemPayload(sourceIDs: [SourceID(rawValue: "01" + String(repeating: "0", count: 24))])
            let item = try store.enqueue(QueueItemRequest(queue: lane, wikiID: wiki, payload: payload))
            try store.markRunning(id: item.id, providerID: ProviderID(rawValue: "queue-control-socket-tests"))
            return item.id
        }
    }

    /// Serve the real daemon handlers on a fresh Unix socket, connect a real
    /// `AppDaemonSessionClient` through the full bootstrap handshake, and hand
    /// the app-side `GRPCQueueCommandClient` to the test.
    private static func withFixture(
        _ run: @escaping @Sendable (FixtureHandle) async throws -> Void
    ) async throws {
        // Keep the Unix socket path below Darwin's length limit, as in
        // AppDaemonChatRoutingTests.
        let suffix = String(UUID().uuidString.prefix(8))
        let directory = URL(fileURLWithPath: "/tmp/qc-\(suffix)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        // The daemon's engine and the tests share this queue DB through
        // separate connections; one close at fixture teardown.
        let store = try QueueStore(databaseURL: directory.appendingPathComponent("queue.sqlite"))
        defer { store.close() }

        let daemon = WikiDaemon(containerDirectory: directory)
        let sessions = DaemonSessionStore()
        let bearer = String(repeating: "a", count: 64)
        let bootstrap = String(repeating: "b", count: 64)
        sessions.seedBootstrapForFixtures(
            bootstrapHex: bootstrap, sessionHex: bearer,
            connectionID: "queue-control-socket-fixture")

        let provider = AppDaemonServiceProvider(
            store: sessions, hub: DaemonRegistryEventHub(),
            handlers: makeGRPCStoreHandlers(daemon: daemon))

        let socketPath = directory.appendingPathComponent("queue-controls.sock").path
        let serverTransport = HTTP2ServerTransport.Posix(
            address: .unixDomainSocket(path: socketPath), transportSecurity: .plaintext)
        let server = GRPCServer(transport: serverTransport, services: [provider])
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.serve() }
            // Runs after the body finishes and the clients have closed,
            // so teardown never cancels the server under a live client.
            defer { group.cancelAll() }

            // `serve()` binds the socket concurrently with this task; gate on
            // real readiness with a bounded bootstrap probe, exactly as
            // AppDaemonChatRoutingTests does. Task.sleep keeps the cooperative
            // pool free; no unbounded continuation, no blocking call.
            let readinessDeadline = ContinuousClock.now + .seconds(10)
            var probe: AppDaemonSessionClient?
            defer { probe?.close() }
            while ContinuousClock.now < readinessDeadline {
                if FileManager.default.fileExists(atPath: socketPath) {
                    if probe == nil {
                        probe = try AppDaemonSessionClient(admission: AppDaemonAdmission(
                            socketPath: socketPath, bootstrapCredentialHex: bootstrap,
                            daemonInstanceID: sessions.daemonInstanceID,
                            expiresAt: Date().addingTimeInterval(120)))
                    }
                    do {
                        try await probe?.bootstrap()
                        break
                    } catch {
                        // The listener is not serving yet; retry.
                    }
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            guard probe?.authenticatedInstanceID != nil else {
                throw AppDaemonFailure(
                    code: .unavailable,
                    message: "queue-control fixture listener never became ready")
            }

            let admission = AppDaemonAdmission(
                socketPath: socketPath, bootstrapCredentialHex: bootstrap,
                daemonInstanceID: sessions.daemonInstanceID,
                expiresAt: Date().addingTimeInterval(60))
            let sessionClient = try AppDaemonSessionClient(admission: admission)
            try await sessionClient.bootstrap()
            defer { sessionClient.close() }

            let handle = FixtureHandle(
                daemon: daemon, store: store, sessionClient: sessionClient,
                queueClient: GRPCQueueCommandClient(session: sessionClient, bootstrap: nil))

            // Force the daemon's queue engine to start before any planted row
            // exists: the engine's crash-recovery reset only runs in
            // `start()`, and this probe is the first queue operation.
            let probeWiki = try handle.makeWiki("queue-control probe wiki")
            _ = try await handle.queueClient.hasActiveWork(for: probeWiki)

            try await run(handle)
        }
    }

    // MARK: - Pause / Halt / Resume on the extraction lane

    @Test func pauseHaltResumeExtractionLaneThroughSocket() async throws {
        try await Self.withFixture { f in
            let wiki = try f.makeWiki("extraction lane")
            let item = try f.plantRunningItem(lane: .extraction, wiki: wiki)

            // Pause: the lane run state lands in the daemon store and the
            // snapshot exposes it to the app.
            try await f.queueClient.pause(.extraction)
            #expect(try f.store.queueRunState(for: .extraction) == .paused)
            let pausedSnapshot = try await f.queueClient.snapshot()
            #expect(pausedSnapshot.runStates[.extraction] == .paused)

            // Halt: pauses the lane AND drops live work — the planted running
            // row returns to `.queued`, and the reply carries the count.
            let halted = try await f.queueClient.halt(.extraction)
            #expect(halted == 1)
            #expect(try f.store.queueRunState(for: .extraction) == .paused)
            #expect(try f.store.getItem(item)?.state == .queued)

            // Cancel the requeued row so the resume scan has nothing to claim.
            try await f.queueClient.cancelItem(item)
            #expect(try f.store.getItem(item)?.state == .cancelled)

            // Resume: the lane runs again.
            try await f.queueClient.resume(.extraction)
            #expect(try f.store.queueRunState(for: .extraction) != .paused)
            let resumedSnapshot = try await f.queueClient.snapshot()
            #expect(resumedSnapshot.runStates[.extraction] != .paused)
        }
    }

    @Test func pauseAndResumeIngestionLaneThroughSocket() async throws {
        try await Self.withFixture { f in
            try await f.queueClient.pause(.ingestion)
            #expect(try f.store.queueRunState(for: .ingestion) == .paused)
            // Lane specificity: the extraction lane is untouched.
            #expect(try f.store.queueRunState(for: .extraction) != .paused)

            try await f.queueClient.resume(.ingestion)
            #expect(try f.store.queueRunState(for: .ingestion) != .paused)
            #expect(try f.store.queueRunState(for: .extraction) != .paused)
        }
    }

    /// The legacy transcription work kind targets the extraction lane: the
    /// lanes merged, and the daemon canonicalizes the wire value.
    @Test func legacyTranscriptionLaneKindTargetsExtractionThroughSocket() async throws {
        try await Self.withFixture { f in
            try await f.queueClient.pause(.transcription)
            #expect(try f.store.queueRunState(for: .extraction) == .paused)
            #expect(try f.store.queueRunState(for: .ingestion) != .paused)

            try await f.queueClient.resume(.transcription)
            #expect(try f.store.queueRunState(for: .extraction) != .paused)
        }
    }

    // MARK: - Cancel-all scope

    /// No wiki id in the request: app-wide — every running item in every lane
    /// and wiki, the scope the app's cancel command and quit path rely on.
    @Test func cancelAllInFlightWithoutWikiSpansWikisAndLanesThroughSocket() async throws {
        try await Self.withFixture { f in
            let wikiA = try f.makeWiki("cancel-all wiki A")
            let wikiB = try f.makeWiki("cancel-all wiki B")
            let itemA = try f.plantRunningItem(lane: .ingestion, wiki: wikiA)
            let itemB = try f.plantRunningItem(lane: .extraction, wiki: wikiB)

            let cancelled = try await f.queueClient.cancelAllInFlight()
            #expect(cancelled == 2)
            #expect(try f.store.getItem(itemA)?.state == .cancelled)
            #expect(try f.store.getItem(itemB)?.state == .cancelled)
        }
    }

    /// A wiki id in the request stays wiki-scoped: only that wiki's running
    /// items are cancelled; the other wiki's keep running.
    @Test func cancelAllInFlightWithWikiStaysWikiScopedThroughSocket() async throws {
        try await Self.withFixture { f in
            let wikiA = try f.makeWiki("wiki-scoped wiki A")
            let wikiB = try f.makeWiki("wiki-scoped wiki B")
            let itemA = try f.plantRunningItem(lane: .ingestion, wiki: wikiA)
            let itemB = try f.plantRunningItem(lane: .extraction, wiki: wikiB)

            let scoped = try await f.sessionClient.cancelAllInFlight(.with {
                $0.wikiID.value = wikiA.rawValue
            })
            #expect(scoped.cancelled == 1)
            #expect(try f.store.getItem(itemA)?.state == .cancelled)
            #expect(try f.store.getItem(itemB)?.state == .running)

            // The absent-wiki arm on the same request type clears the rest.
            let rest = try await f.sessionClient.cancelAllInFlight(.init())
            #expect(rest.cancelled == 1)
            #expect(try f.store.getItem(itemB)?.state == .cancelled)
        }
    }

    // MARK: - Typed failure

    /// An unspecified lane kind fails typed rather than guessing a lane.
    @Test func unspecifiedLaneKindFailsTypedThroughSocket() async throws {
        try await Self.withFixture { f in
            var failed = false
            do {
                try await f.sessionClient.pauseQueue(.with { $0.kind = .unspecified })
            } catch {
                failed = true
            }
            #expect(failed)

            failed = false
            do {
                try await f.sessionClient.haltQueue(.with { $0.kind = .unspecified })
            } catch {
                failed = true
            }
            #expect(failed)
        }
    }
}
#endif
