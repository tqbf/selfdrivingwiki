#if os(macOS)
import CryptoKit
import Foundation
import Testing
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiAPIContract
import WikiCtlCore
import WikiFSCore
import WikiFSTypes
import wikid
@testable import WikiFS

/// The PRODUCTION submission path of the `wiki.api.v1` upload adoption
/// (Phase 2 item 4 of plans/single-application-api.md): the app's enqueue
/// entry — `GRPCQueueEngineProxy.enqueueContent`, the same proxy every app
/// view enqueues through — routes content-carrying submissions through the
/// queue command client and the typed `wiki.api.v1` session client to the
/// real daemon job operations. The suite drives that full app-facing chain
/// over the live socket, not the helper alone.
@Suite("Queue content submission", .serialized, .timeLimit(.minutes(4)))
struct QueueContentSubmissionTests {

    static let fixtureWikiID = "01HZY4WXQ8PJ7RKP3GV9X8QW2T"

    /// Records the bytes the engine's `createSource` seam receives, so the
    /// test can assert the job pipeline got exactly the submitted content.
    private final class SourceRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [Data] = []

        func record(_ bytes: Data) {
            lock.withLock { recorded.append(bytes) }
        }

        var all: [Data] {
            lock.withLock { recorded }
        }
    }

    // MARK: - Harness

    private struct Harness {
        let container: URL
        let listener: DaemonGRPCListener
        let session: AppDaemonSessionClient
        let queueStore: QueueStore
        let sources: SourceRecorder
        /// The app's real enqueue entry, wired exactly as production wires
        /// it: one admitted session, the command client on it, the proxy on
        /// top.
        let proxy: GRPCQueueEngineProxy

        static func make() async throws -> Harness {
            let suffix = String(format: "%08llx", UInt64.random(in: 0 ..< UInt64.max))
            let base = URL(fileURLWithPath: "/tmp/wg-queue-content-\(suffix)", isDirectory: true)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let store = DaemonSessionStore()
            let hub = DaemonRegistryEventHub()
            let queueStore = try QueueStore(
                databaseURL: base.appendingPathComponent("queue.sqlite", isDirectory: false))
            let uploadSessions = WikiApiUploadSessions()
            let recorder = SourceRecorder()
            let engine = WikiApiJobEngine(
                enqueue: { _, request, dedupeKey in
                    // The Phase 1 enqueue path: the store creates the QUEUED
                    // job row and links queue_items.job_id in one call.
                    try queueStore.enqueue(QueueItemRequest(
                        queue: request.queue, wikiID: request.wikiID,
                        payload: request.payload, dedupeKey: dedupeKey,
                        retryOfJobID: request.retryOfJobID)).id
                },
                cancel: { _, itemID in
                    try queueStore.markCancelled(id: itemID)
                },
                retry: { _, itemID in
                    try queueStore.retryItem(id: itemID)
                },
                createSource: { _, command in
                    recorder.record(command.bytes)
                    return SourceID(rawValue: ULID.generate())
                })
            let provider = AppDaemonServiceProvider(
                store: store, hub: hub,
                handlers: .init(listWikis: { AppDaemonListWikisReply() }))
            let wikiAPI = WikiApiServiceProvider(
                authorizer: SessionAuthorizer(store: store),
                principal: { _ in WikiApiServiceProvider.Principal(login: NSUserName()) },
                reads: .init(),
                serverInstanceID: store.daemonInstanceID,
                uploads: .sessions(uploadSessions),
                jobs: WikiApiJobOperations.jobs(
                    queueStore: queueStore, uploadSessions: uploadSessions, engine: engine))
            let listener = try DaemonGRPCListener(
                containerDirectory: base,
                provider: provider,
                wikiAPIProvider: wikiAPI,
                onShutdown: { store.revokeAll(); hub.closeAll() })
            try listener.start()
            try await listener.waitUntilServing(timeout: .seconds(10))

            guard let offer = store.admissionOffer(
                socketPath: listener.socketPath, connectionID: "content-submission")
            else {
                throw WikiApiFailure(
                    code: .unavailable, reason: .unavailable,
                    message: "admission refused")
            }
            let admission = AppDaemonAdmission(
                socketPath: offer.socketPath,
                bootstrapCredentialHex: offer.bootstrapCredentialHex,
                daemonInstanceID: offer.daemonInstanceID,
                expiresAt: offer.expiresAt)
            let session = try AppDaemonSessionClient(admission: admission)
            try await session.bootstrap()
            let proxy = GRPCQueueEngineProxy(
                eventSink: DaemonQueueEventSink(),
                queueCommands: GRPCQueueCommandClient(session: session))
            return Harness(
                container: base, listener: listener, session: session,
                queueStore: queueStore, sources: recorder, proxy: proxy)
        }

        func stop() async {
            session.close()
            await listener.stop()
            // Test-container cleanup is best-effort; a failure leaves a
            // temp dir for the next run's OS cleanup and cannot fail an
            // assertion.
            // swiftlint:disable:next silent_try_optional
            try? FileManager.default.removeItem(at: container)
        }
    }

    // MARK: - Production path

    @Test("the app's enqueue entry stages content above the inline bound through the upload session and replays to the original job")
    func enqueueContentRunsTheProductionPath() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }

        // The bound comes from the session's capabilities reply — the same
        // source the production split reads.
        let capabilities = try await WikiApiSessionClient(session: harness.session)
            .capabilities()
        let content = Data((0 ..< Int(capabilities.maxInlineBytes) + 1).map {
            UInt8(truncatingIfNeeded: $0)
        })
        let wikiID = WikiID(rawValue: Self.fixtureWikiID)
        let dedupeKey = QueueItemDedupeKey(rawValue: "content-submission-1")

        // The submission goes through the app's enqueue entry; the daemon
        // stages the bytes through the upload session (they exceed the
        // inline bound) and the job pipeline receives exactly them.
        let jobID = try await harness.proxy.enqueueContent(
            wikiID: wikiID, queue: .extraction, displayName: "big.md",
            mediaType: "text/markdown", content: content, dedupeKey: dedupeKey)
        #expect(!jobID.rawValue.isEmpty)
        #expect(harness.sources.all == [content])

        // The byte-identical replay under the same dedupe key returns the
        // original job: the recorded command is compared before any upload
        // check, and the derived upload_request_id reuses the same sealed
        // upload instead of staging a second one.
        let replay = try await harness.proxy.enqueueContent(
            wikiID: wikiID, queue: .extraction, displayName: "big.md",
            mediaType: "text/markdown", content: content, dedupeKey: dedupeKey)
        #expect(replay == jobID)
        #expect(try harness.queueStore.jobs(wikiID: wikiID).count == 1)
    }
}
#endif
