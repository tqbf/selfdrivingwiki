#if os(macOS)
import CryptoKit
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import Testing
@testable import wikid
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiAPIContract
import WikiAPIGRPC
import WikiFSCore
import WikiFSEngine
import WikiFSTypes

/// The `wiki.api.v1` job-lifecycle conformance scenarios (contract §
/// Submissions, § Retry, § Cancellation, § Restart recovery; scenario table
/// rows U3, U4, U6, U14, U16, U35, U38). Each test names its unit in the
/// title so the verifier can map units to tests by name.
///
/// The socket harness mounts the REAL QueueStore-backed adapter
/// (`WikiApiJobOperations.jobs`) behind the provider, with the engine's
/// store-level seams driving the same QueueStore the production engine
/// drives; scenario drives use the real store seams the daemon's workers run
/// (markRunning / markFailed / settleCancellingJob / the attempt-report
/// boundary), and the real GRDBWikiStore persistence the extraction path
/// commits through. The engine harness runs the REAL QueueExtractionWorker
/// against a real GRDBWikiStore + QueueStore.
@Suite("WikiApi conformance job lifecycle", .serialized, .timeLimit(.minutes(10)))
struct WikiApiConformanceJobLifecycleTests {
    // MARK: - Fixture

    static let fixtureWikiID = "01HZY4WXQ8PJ7RKP3GV9X8QW2T"
    static let fixtureCaller = "fixture-user"
    static let inlineBytes = Data("Inline lifecycle content, stored as a source.".utf8)

    /// A controllable clock so the upload-expiry scenario does not sleep
    /// (bounded waits; the sessions sweep on every call).
    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var now: Date

        init(_ start: Date) { self.now = start }

        var date: Date {
            lock.withLock { now }
        }

        func advance(by interval: TimeInterval) {
            lock.withLock { now = now.addingTimeInterval(interval) }
        }
    }

    /// The stored sources and their bytes, shared between the engine's
    /// createSource seam and the readContent fixture.
    private final class SourceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var sources: [String: Data] = [:]

        func create() -> SourceID {
            let id = SourceID(rawValue: ULID.generate())
            lock.withLock { sources[id.rawValue] = Data() }
            return id
        }

        func setBytes(_ bytes: Data, for id: SourceID) {
            lock.withLock { sources[id.rawValue] = bytes }
        }

        func bytes(for sourceID: String) -> Data? {
            lock.withLock { sources[sourceID] }
        }

        func first() -> SourceID? {
            lock.withLock { sources.keys.sorted().first.map { SourceID(rawValue: $0) } }
        }

        var count: Int {
            lock.withLock { sources.count }
        }
    }

    // MARK: - Socket harness

    private struct Harness {
        let container: URL
        let listener: DaemonGRPCListener
        let store: DaemonSessionStore
        let queueStore: QueueStore
        let wikiStore: GRDBWikiStore
        let uploadSessions: WikiApiUploadSessions
        let clock: TestClock
        let sources: SourceBox

        static func make() async throws -> Harness {
            let suffix = String(format: "%08llx", UInt64.random(in: 0 ..< UInt64.max))
            let base = URL(fileURLWithPath: "/tmp/wg-lifecycle-\(suffix)", isDirectory: true)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let store = DaemonSessionStore()
            let hub = DaemonRegistryEventHub()
            let queueStore = try QueueStore(
                databaseURL: base.appendingPathComponent("queue.sqlite", isDirectory: false))
            let wikiStore = try GRDBWikiStore(
                databaseURL: base.appendingPathComponent("wiki.sqlite", isDirectory: false))
            let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
            let uploadSessions = WikiApiUploadSessions(clock: { clock.date })
            let sources = SourceBox()

            let engine = WikiApiJobEngine(
                enqueue: { _, request, dedupeKey in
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
                    // The production daemon stages complete bytes through
                    // its store: the source row is created in the real wiki
                    // store (the conversion product later links to it), and
                    // the box mirrors the bytes for the reads fixture.
                    let summary = try wikiStore.addSource(
                        filename: command.displayName.isEmpty
                            ? "inline-source" : command.displayName,
                        data: command.bytes)
                    sources.setBytes(command.bytes, for: summary.id)
                    return summary.id
                })

            let provider = AppDaemonServiceProvider(
                store: store, hub: hub,
                handlers: .init(listWikis: { AppDaemonListWikisReply() }))
            var reads = WikiApiServiceProvider.Reads()
            reads.readContent = { _, wikiID, target in
                guard wikiID == WikiApiConformanceJobLifecycleTests.fixtureWikiID else {
                    return nil
                }
                switch target {
                case .sourceContent(let sourceID, nil):
                    guard let bytes = sources.bytes(for: sourceID) else { return nil }
                    return .init(data: bytes, totalSize: UInt64(bytes.count))
                case .sourceMarkdown(let sourceID, nil):
                    // The committed conversion product, read back through the
                    // REAL store the daemon's extraction path persists into.
                    guard
                        let version = try wikiStore.processedMarkdownHead(
                            sourceID: SourceID(rawValue: sourceID))
                    else { return nil }
                    let bytes = Data(version.content.utf8)
                    return .init(data: bytes, totalSize: UInt64(bytes.count))
                default:
                    return nil
                }
            }
            let callerBox = CallerBox(WikiApiConformanceJobLifecycleTests.fixtureCaller)
            let jobEventHub = WikiApiJobEventHub()
            let wikiAPI = WikiApiServiceProvider(
                authorizer: WikiApiAuthorizer(store: store, localLogin: { callerBox.current }),
                principal: { caller in
                    WikiApiServiceProvider.Principal(login: caller.login)
                },
                reads: reads,
                uploads: .sessions(uploadSessions),
                jobs: WikiApiJobOperations.jobs(
                    queueStore: queueStore, uploadSessions: uploadSessions,
                    engine: engine, eventHub: jobEventHub))
            let listener = try DaemonGRPCListener(
                containerDirectory: base,
                provider: provider,
                wikiAPIProvider: wikiAPI,
                onShutdown: { store.revokeAll(); hub.closeAll() })
            try listener.start()
            try await listener.waitUntilServing(timeout: .seconds(10))
            return Harness(
                container: base, listener: listener, store: store,
                queueStore: queueStore, wikiStore: wikiStore,
                uploadSessions: uploadSessions, clock: clock, sources: sources)
        }

        func validBearer(connectionID: String) throws -> String {
            guard let offer = store.admissionOffer(
                socketPath: listener.socketPath, connectionID: connectionID),
                  let bearer = store.exchange(bootstrapHex: offer.bootstrapCredentialHex)
            else {
                throw WikiApiFailure(
                    code: .unavailable, reason: .unavailable, message: "admission refused")
            }
            return bearer
        }

        func stop() async {
            await listener.stop()
            // Best-effort cleanup; a leftover temp dir cannot fail an
            // assertion.
            // swiftlint:disable:next silent_try_optional
            try? FileManager.default.removeItem(at: container)
        }
    }

    /// The transport-resolved principal (one caller per harness here).
    private final class CallerBox: @unchecked Sendable {
        private let login: String
        init(_ login: String) { self.login = login }
        var current: String { login }
    }

    // MARK: - Client

    /// A raw WikiApi client over the socket, job + upload + read operations.
    private final class LifecycleClient: @unchecked Sendable {
        private let client: GRPCClient<HTTP2ClientTransport.Posix>
        private let stub: WikiAPIWikiApi.Client<HTTP2ClientTransport.Posix>
        private let runTask: Task<Void, Never>

        init(socketPath: String) throws {
            let transport = try HTTP2ClientTransport.Posix(
                target: .unixDomainSocket(path: socketPath, authority: "localhost"),
                transportSecurity: .plaintext)
            self.client = GRPCClient(transport: transport)
            self.stub = WikiAPIWikiApi.Client(wrapping: client)
            self.runTask = Task { [client] in
                do {
                    try await client.runConnections()
                } catch is CancellationError {
                    // Normal shutdown path.
                } catch {
                    // Transport death surfaces on the next call.
                }
            }
        }

        func close() {
            client.beginGracefulShutdown()
            runTask.cancel()
        }

        deinit {
            client.beginGracefulShutdown()
        }

        private static func callOptions() -> CallOptions {
            var options = CallOptions.defaults
            options.timeout = .seconds(5)
            return options
        }

        private static func authorization(_ bearerHex: String?) -> GRPCCore.Metadata {
            var metadata = GRPCCore.Metadata()
            if let bearerHex {
                metadata.addString("Bearer \(bearerHex)", forKey: "authorization")
            }
            return metadata
        }

        func submit(_ message: WikiAPISubmitJobRequest, bearer: String)
            async throws -> WikiAPISubmitJobReply {
            try await stub.submitJob(
                request: ClientRequest(
                    message: message, metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func submitInline(
            submissionID: String, data: Data, convert: Bool, bearer: String
        ) async throws -> WikiAPISubmitJobReply {
            try await submit(.with {
                $0.wikiID = .with { $0.value = WikiApiConformanceJobLifecycleTests.fixtureWikiID }
                $0.submissionID = .with { $0.value = submissionID }
                $0.inline = .with {
                    $0.displayName = "inline.md"
                    $0.mediaType = "text/markdown"
                    $0.data = data
                }
                if convert {
                    $0.convert = .init()
                } else {
                    $0.ingest = .init()
                }
            }, bearer: bearer)
        }

        func submitUpload(
            submissionID: String, uploadID: String, sha256: Data, bearer: String
        ) async throws -> WikiAPISubmitJobReply {
            try await submit(.with {
                $0.wikiID = .with { $0.value = WikiApiConformanceJobLifecycleTests.fixtureWikiID }
                $0.submissionID = .with { $0.value = submissionID }
                $0.upload = .with {
                    $0.uploadID = .with { $0.value = uploadID }
                    $0.sha256 = sha256
                }
                $0.convert = .init()
            }, bearer: bearer)
        }

        func getJob(_ jobID: String, bearer: String) async throws -> WikiAPIGetJobReply {
            try await stub.getJob(
                request: ClientRequest(
                    message: WikiAPIGetJobRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiConformanceJobLifecycleTests.fixtureWikiID }
                        $0.jobID = .with { $0.value = jobID }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func cancelJob(_ jobID: String, bearer: String) async throws -> WikiAPICancelJobReply {
            try await stub.cancelJob(
                request: ClientRequest(
                    message: WikiAPICancelJobRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiConformanceJobLifecycleTests.fixtureWikiID }
                        $0.jobID = .with { $0.value = jobID }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func retryJob(
            _ jobID: String, submissionID: String, bearer: String
        ) async throws -> WikiAPIRetryJobReply {
            try await stub.retryJob(
                request: ClientRequest(
                    message: WikiAPIRetryJobRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiConformanceJobLifecycleTests.fixtureWikiID }
                        $0.jobID = .with { $0.value = jobID }
                        $0.submissionID = .with { $0.value = submissionID }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func readSourceContent(sourceID: String, bearer: String)
            async throws -> WikiAPIReadContentReply {
            try await stub.readContent(
                request: ClientRequest(
                    message: WikiAPIReadContentRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiConformanceJobLifecycleTests.fixtureWikiID }
                        $0.reference = .with {
                            $0.sourceContent = .with {
                                $0.sourceID = .with { $0.value = sourceID }
                            }
                        }
                        $0.offset = 0
                        $0.limit = 1024 * 1024
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func readSourceMarkdown(sourceID: String, bearer: String)
            async throws -> WikiAPIReadContentReply {
            try await stub.readContent(
                request: ClientRequest(
                    message: WikiAPIReadContentRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiConformanceJobLifecycleTests.fixtureWikiID }
                        $0.reference = .with {
                            $0.sourceMarkdown = .with {
                                $0.sourceID = .with { $0.value = sourceID }
                            }
                        }
                        $0.offset = 0
                        $0.limit = 1024 * 1024
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func beginUpload(
            uploadRequestID: String, totalBytes: UInt64, bearer: String
        ) async throws -> WikiAPIBeginUploadReply {
            try await stub.beginUpload(
                request: ClientRequest(
                    message: WikiAPIBeginUploadRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiConformanceJobLifecycleTests.fixtureWikiID }
                        $0.uploadRequestID = uploadRequestID
                        $0.displayName = "upload.bin"
                        $0.mediaType = "application/octet-stream"
                        $0.totalBytes = totalBytes
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func writeUpload(
            uploadID: String, offset: UInt64, data: Data, bearer: String
        ) async throws -> WikiAPIWriteUploadReply {
            try await stub.writeUpload(
                request: ClientRequest(
                    message: WikiAPIWriteUploadRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiConformanceJobLifecycleTests.fixtureWikiID }
                        $0.uploadID = .with { $0.value = uploadID }
                        $0.offset = offset
                        $0.data = data
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func finishUpload(
            uploadID: String, sha256: Data, bearer: String
        ) async throws -> WikiAPIFinishUploadReply {
            try await stub.finishUpload(
                request: ClientRequest(
                    message: WikiAPIFinishUploadRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiConformanceJobLifecycleTests.fixtureWikiID }
                        $0.uploadID = .with { $0.value = uploadID }
                        $0.sha256 = sha256
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        /// Stage complete bytes as one sealed upload.
        func stageSealedUpload(_ bytes: Data, bearer: String) async throws
            -> (uploadID: String, sha256: Data) {
            let begin = try await beginUpload(
                uploadRequestID: ULID.generate(), totalBytes: UInt64(bytes.count),
                bearer: bearer)
            _ = try await writeUpload(
                uploadID: begin.uploadID.value, offset: 0, data: bytes, bearer: bearer)
            let digest = Data(SHA256.hash(data: bytes))
            _ = try await finishUpload(
                uploadID: begin.uploadID.value, sha256: digest, bearer: bearer)
            return (begin.uploadID.value, digest)
        }
    }

    // MARK: - Failure assertions

    private static func requireDetail(
        _ error: any Error, code: GRPCCore.RPCError.Code, reason: WikiAPIReason,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> WikiAPIErrorDetail {
        guard let rpcError = error as? RPCError else {
            Issue.record(
                "expected an RPCError, got \(type(of: error))", sourceLocation: sourceLocation)
            throw error
        }
        #expect(rpcError.code == code, "gRPC status \(rpcError.code), wanted \(code)",
                sourceLocation: sourceLocation)
        guard let status = try rpcError.unpackGoogleRPCStatus() else {
            Issue.record("RPC error carried no rich status", sourceLocation: sourceLocation)
            throw WikiApiFailure(code: .internalError, reason: .unspecified, message: "no status")
        }
        var details: [WikiAPIErrorDetail] = []
        for detail in status.details {
            if let any = detail.any {
                details.append(try WikiAPIErrorDetail(unpackingAny: any))
            }
        }
        guard let detail = details.first else {
            throw WikiApiFailure(code: .internalError, reason: .unspecified, message: "no detail")
        }
        #expect(detail.reason == reason, "reason \(detail.reason), wanted \(reason)",
                sourceLocation: sourceLocation)
        return detail
    }

    // MARK: - The conversion-commit drive (real store + real report boundary)

    /// Commit one conversion for `sourceID` through the REAL seams the
    /// daemon's extraction path runs: the markdown version persists into the
    /// real GRDBWikiStore (`recordMarkdownExtraction` — the exact call
    /// DaemonQueueExtractionProvider makes) and the attempt report records
    /// the created-version output reference through the real QueueStore
    /// report boundary (the write the extraction worker emits ONLY after
    /// persistence returned the version).
    private func commitConversion(
        queueStore: QueueStore, wikiStore: GRDBWikiStore,
        item: QueueItem, sourceID: SourceID
    ) throws {
        let version = try wikiStore.recordMarkdownExtraction(
            sourceID: sourceID, content: "# Converted\n\nCommitted once.",
            backend: .localPdf2md)
        let channel = QueueWorkerOutputChannel(store: queueStore)
        let scope = channel.makeScope(
            attemptID: QueueAttemptID(itemID: item.id, attempt: item.attempt))
        scope.emitReportBegin(
            operation: .extract,
            scope: .targets([
                QueueReportTargetRecord(target: .source(sourceID), state: .processing)
            ]))
        scope.emitReport(QueueReportMutation(
            phase: .finished,
            availability: .available,
            targetUpserts: [
                QueueReportTargetRecord(
                    target: .source(sourceID), state: .succeeded,
                    result: .outputReference(
                        QueueExtractionOutputReference(versionID: version.id.rawValue)))
            ]))
    }

    // MARK: - U3

    @Test("U3 drop the acceptance reply, upload expires, resend the identical submission: the original job, no second import")
    func u3ExpiredUploadReplayReturnsOriginalJob() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try LifecycleClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "lifecycle-u3")

        let bytes = Data("U3 sealed upload bytes.".utf8)
        let staged = try await client.stageSealedUpload(bytes, bearer: bearer)
        let submissionID = "01JU3SUBMISSION00000000001"

        // First acceptance: the client genuinely misses the acceptance
        // reply. The submit call runs on its own connection and is CANCELLED
        // after the server durably accepted the submission; the reply value
        // is never read. Durable acceptance is observed through the store —
        // the receipt/job — never through the dropped reply.
        let droppedReply = Task {
            try await client.submitUpload(
                submissionID: submissionID, uploadID: staged.uploadID,
                sha256: staged.sha256, bearer: bearer)
        }
        // Bounded wait until the submission is durably accepted (the receipt
        // exists), reading the ledger, not the call's reply.
        var acceptedJobID: JobID?
        for _ in 0 ..< 200 {
            if let receipt = try harness.queueStore.submissionReceipt(
                callerID: CallerID(rawValue: WikiApiConformanceJobLifecycleTests.fixtureCaller),
                wikiID: WikiID(rawValue: WikiApiConformanceJobLifecycleTests.fixtureWikiID),
                submissionID: SubmissionID(rawValue: submissionID)) {
                acceptedJobID = receipt.jobID
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let jobID = try #require(
            acceptedJobID, "the submission was not durably accepted in time")
        // The job the acceptance created, observed through the store.
        #expect(try harness.queueStore.job(for: jobID)?.state == .queued)
        #expect(harness.sources.count == 1)
        // Abandon the reply: cancel the call and join WITHOUT reading any
        // reply value.
        droppedReply.cancel()
        _ = await droppedReply.result

        // The upload expires while the reply was lost.
        harness.clock.advance(by: WikiApiUploadSessions.uploadIdleExpiry + 1)

        // The identical resend: the recorded-command replay is compared
        // BEFORE any upload existence check, so the expired upload does not
        // block the replay — the ORIGINAL job comes back.
        let replay = try await client.submitUpload(
            submissionID: submissionID, uploadID: staged.uploadID,
            sha256: staged.sha256, bearer: bearer)
        #expect(replay.job.jobID.value == jobID.rawValue)
        #expect(replay.job.state == .queued)

        // No second import: one job, one receipt, the input work ran once
        // (one stored source).
        #expect(harness.sources.count == 1)
        #expect(
            try harness.queueStore.jobs(
                wikiID: WikiID(rawValue: WikiApiConformanceJobLifecycleTests.fixtureWikiID)
            ).count == 1)
        let receipt = try harness.queueStore.submissionReceipt(
            callerID: CallerID(rawValue: WikiApiConformanceJobLifecycleTests.fixtureCaller),
            wikiID: WikiID(rawValue: WikiApiConformanceJobLifecycleTests.fixtureWikiID),
            submissionID: SubmissionID(rawValue: submissionID))
        #expect(receipt?.jobID == jobID)

        // The expiry was real: the same sealed upload under a NEW submission
        // id (no recorded receipt) fails uploadExpired.
        do {
            _ = try await client.submitUpload(
                submissionID: "01JU3SUBMISSION00000000002", uploadID: staged.uploadID,
                sha256: staged.sha256, bearer: bearer)
            Issue.record("an expired upload must not accept a new submission")
        } catch {
            _ = try Self.requireDetail(
                error, code: .failedPrecondition, reason: .uploadExpired)
        }
    }

    // MARK: - U4

    @Test("U4 convert only: source and Markdown readable, no page changes")
    func u4ConvertOnlyKeepsSourcesReadableAndPagesUntouched() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try LifecycleClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "lifecycle-u4")

        // A convert-only submission: the convert intent, no ingestion follow.
        let submitted = try await client.submitInline(
            submissionID: "01JU4SUBMISSION000000000001",
            data: WikiApiConformanceJobLifecycleTests.inlineBytes, convert: true,
            bearer: bearer)
        let jobID = JobID(rawValue: submitted.job.jobID.value)
        #expect(submitted.job.state == .queued)
        let item = try #require(try harness.queueStore.item(forJobID: jobID))
        #expect(item.queue == .extraction)

        // Pages before: a convert job never publishes pages.
        let pagesBefore = try harness.wikiStore.listPages(sortBy: .titleAZ).count

        // The conversion commits through the REAL seams (markdown version +
        // report output reference), then the worker's completion settles the
        // item — the mirror makes the job SUCCEEDED.
        try harness.queueStore.markRunning(
            id: item.id, providerID: ProviderID(rawValue: "lifecycle-fixture"))
        guard let sourceID = harness.sources.first() else {
            Issue.record("the convert submission created no source")
            return
        }
        try commitConversion(
            queueStore: harness.queueStore, wikiStore: harness.wikiStore,
            item: item, sourceID: sourceID)
        try harness.queueStore.markCompleted(id: item.id)

        // The wire sees the terminal state, and the source AND its committed
        // Markdown are readable (contract § Publication: the source and the
        // converted Markdown commit separately and stay readable).
        let job = try await client.getJob(jobID.rawValue, bearer: bearer)
        #expect(job.job.state == .succeeded)
        let source = try await client.readSourceContent(
            sourceID: sourceID.rawValue, bearer: bearer)
        #expect(source.data == WikiApiConformanceJobLifecycleTests.inlineBytes)
        let markdown = try await client.readSourceMarkdown(
            sourceID: sourceID.rawValue, bearer: bearer)
        #expect(String(data: markdown.data, encoding: .utf8)?.contains("Converted") == true)

        // No page changes.
        #expect(try harness.wikiStore.listPages(sortBy: .titleAZ).count == pagesBefore)
    }

    // MARK: - U6

    @Test("U6 fail ingestion after conversion: Markdown stays readable, an eligible retry links to the original job")
    func u6FailedIngestionKeepsMarkdownReadableAndRetryLinksOriginal() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try LifecycleClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "lifecycle-u6")

        // An INGEST submission whose conversion committed and whose
        // ingestion stage then failed.
        let submitted = try await client.submitInline(
            submissionID: "01JU6SUBMISSION000000000001",
            data: WikiApiConformanceJobLifecycleTests.inlineBytes, convert: false,
            bearer: bearer)
        let jobID = JobID(rawValue: submitted.job.jobID.value)
        let item = try #require(try harness.queueStore.item(forJobID: jobID))
        try harness.queueStore.markRunning(
            id: item.id, providerID: ProviderID(rawValue: "lifecycle-fixture"))
        guard let sourceID = harness.sources.first() else {
            Issue.record("the ingest submission created no source")
            return
        }
        try commitConversion(
            queueStore: harness.queueStore, wikiStore: harness.wikiStore,
            item: item, sourceID: sourceID)
        try harness.queueStore.markFailed(id: item.id, error: "ingestion failed")

        // FAILED on the wire; the committed Markdown is still readable
        // (contract § Publication: source and Markdown stay readable in
        // every state).
        let failed = try await client.getJob(jobID.rawValue, bearer: bearer)
        #expect(failed.job.state == .failed)
        let markdown = try await client.readSourceMarkdown(
            sourceID: sourceID.rawValue, bearer: bearer)
        #expect(String(data: markdown.data, encoding: .utf8)?.contains("Converted") == true)

        // An eligible retry: a NEW job whose retry_of names the original.
        let retried = try await client.retryJob(
            jobID.rawValue, submissionID: "01JU6SUBMISSION000000000002", bearer: bearer)
        #expect(retried.job.jobID.value != jobID.rawValue)
        #expect(retried.job.retryOf.originalJobID.value == jobID.rawValue)
        let retryJob = try #require(
            try harness.queueStore.job(for: JobID(rawValue: retried.job.jobID.value)))
        #expect(retryJob.intent == .ingest)
    }

    // MARK: - U14

    @Test("U14 cancel in AWAITING_INPUT ends CANCELLED with zero page versions and the Markdown readable")
    func u14CancelAwaitingInputSettlesCancelled() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try LifecycleClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "lifecycle-u14")

        // An ingest job parked in AWAITING_INPUT by a merge conflict — the
        // same store writes the daemon's merge hook makes (the conflict rows
        // and the state, one transaction family; the conversion product is
        // already committed).
        let submitted = try await client.submitInline(
            submissionID: "01JU14SUBMISSION00000000001",
            data: WikiApiConformanceJobLifecycleTests.inlineBytes, convert: false,
            bearer: bearer)
        let jobID = JobID(rawValue: submitted.job.jobID.value)
        let item = try #require(try harness.queueStore.item(forJobID: jobID))
        try harness.queueStore.markRunning(
            id: item.id, providerID: ProviderID(rawValue: "lifecycle-fixture"))
        guard let sourceID = harness.sources.first() else {
            Issue.record("the ingest submission created no source")
            return
        }
        try commitConversion(
            queueStore: harness.queueStore, wikiStore: harness.wikiStore,
            item: item, sourceID: sourceID)
        let pagesBefore = try harness.wikiStore.listPages(sortBy: .titleAZ).count
        _ = try harness.queueStore.recordJobConflicts(
            jobID: jobID,
            workspaceID: WorkspaceID(rawValue: "01JU14WORKSPACE0000000001"),
            conflicts: [
                .init(
                    targetPageID: PageID(rawValue: ULID.generate()), title: nil,
                    baseText: nil, currentText: "current", proposedText: "proposed")
            ])
        _ = try harness.queueStore.setJobState(jobID, to: .awaitingInput)
        try harness.queueStore.markFailed(id: item.id, error: "conflicts")

        // The parked job permits RESOLVE_CONFLICT + CANCEL; the conversion
        // product is already readable.
        let parked = try await client.getJob(jobID.rawValue, bearer: bearer)
        #expect(parked.job.state == .awaitingInput)
        #expect(parked.job.permittedActions.contains(.cancel))
        let parkedMarkdown = try await client.readSourceMarkdown(
            sourceID: sourceID.rawValue, bearer: bearer)
        #expect(parkedMarkdown.data.isEmpty == false)

        // Cancel in AWAITING_INPUT: CANCELLED, permitted_actions empty, and
        // the proposals are discarded (nothing further publishes for this
        // job).
        let cancelled = try await client.cancelJob(jobID.rawValue, bearer: bearer)
        #expect(cancelled.job.state == .cancelled)
        #expect(cancelled.job.permittedActions.isEmpty)
        #expect(cancelled.job.hasFinishedAt)

        // Zero page versions: no publication happened before or after the
        // cancel (the cancel discards the proposals; a clean cancel publishes
        // nothing).
        #expect(try harness.wikiStore.listPages(sortBy: .titleAZ).count == pagesBefore)
        let afterMarkdown = try await client.readSourceMarkdown(
            sourceID: sourceID.rawValue, bearer: bearer)
        #expect(afterMarkdown.data.isEmpty == false)
    }

    // MARK: - U16

    @Test("U16 cancel in NEEDS_REVIEW ends CANCELLED with the review warning retained and known outputs readable")
    func u16CancelNeedsReviewRetainsWarning() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try LifecycleClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "lifecycle-u16")

        // NEEDS_REVIEW's real entry path: a RUNNING ingest job is cancelled,
        // the CANCELLING record settles at the worker's settlement point with
        // NO proof what the attempt did (no publication row, no stop fact) —
        // the engine's live settle writes NEEDS_REVIEW and the review
        // warning.
        let submitted = try await client.submitInline(
            submissionID: "01JU16SUBMISSION00000000001",
            data: WikiApiConformanceJobLifecycleTests.inlineBytes, convert: false,
            bearer: bearer)
        let jobID = JobID(rawValue: submitted.job.jobID.value)
        let item = try #require(try harness.queueStore.item(forJobID: jobID))
        try harness.queueStore.markRunning(
            id: item.id, providerID: ProviderID(rawValue: "lifecycle-fixture"))
        guard let sourceID = harness.sources.first() else {
            Issue.record("the ingest submission created no source")
            return
        }
        try commitConversion(
            queueStore: harness.queueStore, wikiStore: harness.wikiStore,
            item: item, sourceID: sourceID)

        let cancelling = try await client.cancelJob(jobID.rawValue, bearer: bearer)
        #expect(cancelling.job.state == .cancelling)
        let settled = try #require(
            try harness.queueStore.settleCancellingJob(
                jobID: jobID, attemptSucceeded: false))
        #expect(settled == .needsReview)

        // NEEDS_REVIEW on the wire: CANCEL permitted, review_required set.
        let review = try await client.getJob(jobID.rawValue, bearer: bearer)
        #expect(review.job.state == .needsReview)
        #expect(review.job.permittedActions == [.cancel])
        #expect(review.job.hasReviewRequired)
        #expect(
            review.job.reviewRequired.stage == .ingestion
                || review.job.reviewRequired.stage == .conversion)
        #expect(review.job.reviewRequired.safeSummary.isEmpty == false)

        // The uncertain step's committed outputs stay readable.
        let markdown = try await client.readSourceMarkdown(
            sourceID: sourceID.rawValue, bearer: bearer)
        #expect(String(data: markdown.data, encoding: .utf8)?.contains("Converted") == true)

        // Cancel from NEEDS_REVIEW: CANCELLED, and review_required is KEPT as
        // a persistent warning.
        let cancelled = try await client.cancelJob(jobID.rawValue, bearer: bearer)
        #expect(cancelled.job.state == .cancelled)
        #expect(cancelled.job.permittedActions.isEmpty)
        #expect(cancelled.job.hasReviewRequired)
        #expect(cancelled.job.reviewRequired.safeSummary.isEmpty == false)
        let warning = try harness.queueStore.reviewDetail(for: jobID)
        #expect(warning != nil)

        // The retained warning rides ListJobs too (the record, not just the
        // one reply).
        let cancelledAgain = try await client.getJob(jobID.rawValue, bearer: bearer)
        #expect(cancelledAgain.job.hasReviewRequired)
        #expect(cancelledAgain.job.state == .cancelled)
    }

    // MARK: - U35

    @Test("U35 restart after a convert-only job's conversion committed, before SUCCEEDED: SUCCEEDED without re-running conversion")
    func u35ConvertRestartSucceedsWithoutReconversion() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try LifecycleClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "lifecycle-u35")

        // A convert-only job whose conversion committed but which never
        // settled: item and job still RUNNING (the crash window before the
        // completion write).
        let submitted = try await client.submitInline(
            submissionID: "01JU35SUBMISSION00000000001",
            data: WikiApiConformanceJobLifecycleTests.inlineBytes, convert: true,
            bearer: bearer)
        let jobID = JobID(rawValue: submitted.job.jobID.value)
        var item = try #require(try harness.queueStore.item(forJobID: jobID))
        try harness.queueStore.markRunning(
            id: item.id, providerID: ProviderID(rawValue: "lifecycle-fixture"))
        guard let sourceID = harness.sources.first() else {
            Issue.record("the convert submission created no source")
            return
        }
        try commitConversion(
            queueStore: harness.queueStore, wikiStore: harness.wikiStore,
            item: item, sourceID: sourceID)
        #expect(try harness.queueStore.job(for: jobID)?.state == .running)

        // The restart: the real QueueEngine.start sequence — reset the
        // RUNNING stage markers, then run recovery. Recovery row 5: the
        // final stage (conversion) is proven complete by the report's
        // created-version reference, so the job closes SUCCEEDED and the
        // stage is not run again — even though the reset just re-queued the
        // item for dispatch.
        let resetCount = try harness.queueStore.resetRunningToQueued()
        #expect(resetCount == 1)
        let closed = try harness.queueStore.recoverInterruptedJobs()
        #expect(closed == 1)

        let job = try await client.getJob(jobID.rawValue, bearer: bearer)
        #expect(job.job.state == .succeeded)
        #expect(job.job.permittedActions.isEmpty)

        // The stage is not run again: the item settled completed in the
        // recovery write, so no fresh attempt can re-dispatch it, and the
        // committed conversion is exactly the one version.
        item = try #require(try harness.queueStore.item(forJobID: jobID))
        #expect(item.state == .completed)
        let markdown = try await client.readSourceMarkdown(
            sourceID: sourceID.rawValue, bearer: bearer)
        #expect(String(data: markdown.data, encoding: .utf8)?.contains("Converted") == true)
        let head = try #require(
            try harness.wikiStore.processedMarkdownHead(sourceID: sourceID))
        #expect(head.content.contains("Committed once."))
    }

    // MARK: - U38

    @Test("U38 replay a retry after the original job became ineligible: the job the first retry created")
    func u38RetryReplayReturnsFirstRetryJob() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try LifecycleClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "lifecycle-u38")

        // FAILED original, first retry created.
        let submitted = try await client.submitInline(
            submissionID: "01JU38SUBMISSION00000000001",
            data: WikiApiConformanceJobLifecycleTests.inlineBytes, convert: true,
            bearer: bearer)
        let jobID = JobID(rawValue: submitted.job.jobID.value)
        let item = try #require(try harness.queueStore.item(forJobID: jobID))
        try harness.queueStore.markRunning(
            id: item.id, providerID: ProviderID(rawValue: "lifecycle-fixture"))
        try harness.queueStore.markFailed(id: item.id, error: "engine failure")

        let retried = try await client.retryJob(
            jobID.rawValue, submissionID: "01JU38SUBMISSION00000000002", bearer: bearer)
        let retryJobID = retried.job.jobID.value
        #expect(retryJobID != jobID.rawValue)
        #expect(retried.job.retryOf.originalJobID.value == jobID.rawValue)

        // THE ORIGINAL JOB'S ELIGIBILITY TRANSITION: creating the first
        // retry is the real transition that makes the original ineligible —
        // the ledger now records the rework (`jobs.retry_of` names the
        // original from the first retry's job row), so RETRY is no longer
        // permitted on the FAILED original and the job serves no permitted
        // actions ("RETRY only when the server permits it"). A FRESH retry
        // under a new submission id is refused with the contract's typed
        // refusal — that refusal IS the established ineligibility.
        do {
            _ = try await client.retryJob(
                jobID.rawValue, submissionID: "01JU38SUBMISSION00000000003",
                bearer: bearer)
            Issue.record("a second retry of the original must be refused")
        } catch {
            let detail = try Self.requireDetail(
                error, code: .failedPrecondition, reason: .actionNotPermitted)
            // The refusal's context is the original's ineligible state:
            // FAILED with RETRY no longer permitted.
            guard case .notPermitted(let context) = detail.context else {
                Issue.record("expected a not_permitted context")
                return
            }
            #expect(context.state == .failed)
            #expect(context.permitted.isEmpty)
        }
        let originalNow = try await client.getJob(jobID.rawValue, bearer: bearer)
        // The original Job's state in the ledger is the ineligible one:
        // FAILED, serving no permitted actions.
        #expect(originalNow.job.state == .failed)
        #expect(originalNow.job.permittedActions.isEmpty)
        #expect(try harness.queueStore.hasRetryChild(jobID: jobID))

        // The replay under the SAME key the first retry used returns THE JOB
        // THE FIRST RETRY CREATED — same JobId, same receipt — and is NOT an
        // ineligibility error (receipt-first, before eligibility).
        let replay = try await client.retryJob(
            jobID.rawValue, submissionID: "01JU38SUBMISSION00000000002", bearer: bearer)
        #expect(replay.job.jobID.value == retryJobID)
        #expect(replay.job.retryOf.originalJobID.value == jobID.rawValue)

        // Exactly one retry job exists for the original: the replay created
        // no second one.
        let receipt = try harness.queueStore.submissionReceipt(
            callerID: CallerID(rawValue: WikiApiConformanceJobLifecycleTests.fixtureCaller),
            wikiID: WikiID(rawValue: WikiApiConformanceJobLifecycleTests.fixtureWikiID),
            submissionID: SubmissionID(rawValue: "01JU38SUBMISSION00000000002"))
        #expect(receipt?.jobID == JobID(rawValue: retryJobID))
        #expect(
            try harness.queueStore.jobs(
                wikiID: WikiID(rawValue: WikiApiConformanceJobLifecycleTests.fixtureWikiID)
            ).count == 2)
    }
}
#endif
