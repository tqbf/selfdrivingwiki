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
import WikiFSTypes

/// The `wiki.api.v1` core job operations served on the daemon's Unix socket
/// (plans/single-application-api.md Phase 2, contract § Submissions and §
/// The job lifecycle): SubmitJob creates the job and the queue item linked
/// by its `JobId` through the Phase 1 enqueue path, replays under the same
/// (caller, wiki, submission) key return the original job with exactly one
/// receipt, CancelJob/RetryJob mirror the queue item's state onto the job,
/// and unknown jobs fail typed NOT_FOUND.
///
/// The harness mounts the REAL QueueStore-backed adapter
/// (`WikiApiJobOperations.jobs`) behind the provider, with the engine's
/// store-level seams (enqueue/cancel/retry) driving the same QueueStore the
/// production engine drives — the daemon-process handlers themselves are
/// not part of this slice's surface.
@Suite("WikiApi socket jobs", .serialized, .timeLimit(.minutes(4)))
struct WikiApiJobSocketTests {

    // MARK: - Fixture

    static let fixtureWikiID = "01HZY4WXQ8PJ7RKP3GV9X8QW2T"
    static let fixtureCaller = "fixture-user"
    static let secondCaller = "other-user"
    static let inlineBytes = Data("Inline submission content, stored as a source.".utf8)

    /// The transport-resolved principal, switchable per call — the test's
    /// control knob for caller isolation (production resolves the caller
    /// from the session once per request; this box lets one harness speak
    /// as two callers against the same ledger).
    private final class CallerBox: @unchecked Sendable {
        private let lock = NSLock()
        private var login: String

        init(_ login: String) { self.login = login }

        func switchTo(_ newLogin: String) {
            lock.withLock { login = newLogin }
        }

        var current: String {
            lock.withLock { login }
        }
    }

    /// The created sources and their bytes, shared between the engine's
    /// createSource seam and the readContent fixture — the same seam shape
    /// the production daemon wires to its store.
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
    }

    // MARK: - Harness

    private struct Harness {
        let container: URL
        let listener: DaemonGRPCListener
        let store: DaemonSessionStore
        let queueStore: QueueStore
        let sources: SourceBox
        let caller: CallerBox

        static func make() async throws -> Harness {
            let suffix = String(format: "%08llx", UInt64.random(in: 0 ..< UInt64.max))
            let base = URL(fileURLWithPath: "/tmp/wg-wikiapi-jobs-\(suffix)", isDirectory: true)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let store = DaemonSessionStore()
            let hub = DaemonRegistryEventHub()
            let queueStore = try QueueStore(
                databaseURL: base.appendingPathComponent("queue.sqlite", isDirectory: false))
            let sources = SourceBox()
            let uploadSessions = WikiApiUploadSessions()

            let engine = WikiApiJobEngine(
                enqueue: { _, request, dedupeKey in
                    // The Phase 1 enqueue path: the store creates the QUEUED
                    // job row and links queue_items.job_id in one call.
                    try queueStore.enqueue(QueueItemRequest(
                        queue: request.queue, wikiID: request.wikiID,
                        payload: request.payload, dedupeKey: dedupeKey)).id
                },
                cancel: { _, itemID in
                    try queueStore.markCancelled(id: itemID)
                },
                retry: { _, itemID in
                    try queueStore.retryItem(id: itemID)
                },
                createSource: { _, command in
                    // An inline/upload submission becomes a stored source;
                    // the stash lets ReadContent serve the bytes back.
                    let id = sources.create()
                    sources.setBytes(command.bytes, for: id)
                    return id
                })

            let provider = AppDaemonServiceProvider(
                store: store, hub: hub,
                handlers: .init(listWikis: { AppDaemonListWikisReply() }))
            var reads = WikiApiServiceProvider.Reads()
            reads.readContent = { _, wikiID, target in
                guard case .sourceContent(let sourceID, nil) = target,
                      wikiID == WikiApiJobSocketTests.fixtureWikiID,
                      let bytes = sources.bytes(for: sourceID) else { return nil }
                return .init(data: bytes, totalSize: UInt64(bytes.count))
            }
            let callerBox = CallerBox(WikiApiJobSocketTests.fixtureCaller)
            let wikiAPI = WikiApiServiceProvider(
                authorizer: SessionAuthorizer(store: store),
                principal: { _ in
                    WikiApiServiceProvider.Principal(login: callerBox.current)
                },
                reads: reads,
                uploads: .sessions(uploadSessions),
                jobs: WikiApiJobOperations.jobs(
                    queueStore: queueStore, uploadSessions: uploadSessions,
                    engine: engine))
            let listener = try DaemonGRPCListener(
                containerDirectory: base,
                provider: provider,
                wikiAPIProvider: wikiAPI,
                onShutdown: { store.revokeAll(); hub.closeAll() })
            try listener.start()
            try await listener.waitUntilServing(timeout: .seconds(10))
            return Harness(
                container: base, listener: listener, store: store,
                queueStore: queueStore, sources: sources, caller: callerBox)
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
            // Best-effort test-container cleanup (same pattern as the read
            // suite); a leftover temp dir cannot fail an assertion.
            // swiftlint:disable:next silent_try_optional
            try? FileManager.default.removeItem(at: container)
        }
    }

    /// A raw WikiApi client over the socket, upload + job operations.
    /// `@unchecked Sendable`: the underlying gRPC client supports
    /// concurrent unary calls (its own state is isolated), so a test task
    /// group may share one client.
    private final class JobClient: @unchecked Sendable {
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

        private func submit(_ message: WikiAPISubmitJobRequest, bearer: String)
            async throws -> WikiAPISubmitJobReply {
            try await stub.submitJob(
                request: ClientRequest(
                    message: message, metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func submitInline(
            submissionID: String, data: Data, bearer: String
        ) async throws -> WikiAPISubmitJobReply {
            try await submit(.with {
                $0.wikiID = .with { $0.value = WikiApiJobSocketTests.fixtureWikiID }
                $0.submissionID = .with { $0.value = submissionID }
                $0.inline = .with {
                    $0.displayName = "inline.md"
                    $0.mediaType = "text/markdown"
                    $0.data = data
                }
                $0.convert = .init()
            }, bearer: bearer)
        }

        func submitUpload(
            submissionID: String, uploadID: String, sha256: Data, bearer: String
        ) async throws -> WikiAPISubmitJobReply {
            try await submit(.with {
                $0.wikiID = .with { $0.value = WikiApiJobSocketTests.fixtureWikiID }
                $0.submissionID = .with { $0.value = submissionID }
                $0.upload = .with {
                    $0.uploadID = .with { $0.value = uploadID }
                    $0.sha256 = sha256
                }
                $0.convert = .init()
            }, bearer: bearer)
        }

        func findSubmission(
            submissionID: String, bearer: String
        ) async throws -> WikiAPIFindSubmissionReply {
            try await stub.findSubmission(
                request: ClientRequest(
                    message: WikiAPIFindSubmissionRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiJobSocketTests.fixtureWikiID }
                        $0.submissionID = .with { $0.value = submissionID }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func listJobs(
            states: [WikiAPIJobState] = [], cursor: String? = nil, bearer: String
        ) async throws -> WikiAPIListJobsReply {
            try await stub.listJobs(
                request: ClientRequest(
                    message: WikiAPIListJobsRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiJobSocketTests.fixtureWikiID }
                        $0.states = states
                        if let cursor { $0.pageCursor = cursor }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func getJob(_ jobID: String, bearer: String) async throws -> WikiAPIGetJobReply {
            try await stub.getJob(
                request: ClientRequest(
                    message: WikiAPIGetJobRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiJobSocketTests.fixtureWikiID }
                        $0.jobID = .with { $0.value = jobID }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func cancelJob(_ jobID: String, bearer: String) async throws -> WikiAPICancelJobReply {
            try await stub.cancelJob(
                request: ClientRequest(
                    message: WikiAPICancelJobRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiJobSocketTests.fixtureWikiID }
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
                        $0.wikiID = .with { $0.value = WikiApiJobSocketTests.fixtureWikiID }
                        $0.jobID = .with { $0.value = jobID }
                        $0.submissionID = .with { $0.value = submissionID }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func readContent(sourceID: String, bearer: String)
            async throws -> WikiAPIReadContentReply {
            try await stub.readContent(
                request: ClientRequest(
                    message: WikiAPIReadContentRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiJobSocketTests.fixtureWikiID }
                        $0.reference = .with {
                            $0.sourceContent = .with {
                                $0.sourceID = .with { $0.value = sourceID }
                            }
                        }
                        $0.offset = 0
                        // More than any fixture the stash can hold.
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
                        $0.wikiID = .with { $0.value = WikiApiJobSocketTests.fixtureWikiID }
                        $0.uploadRequestID = uploadRequestID
                        $0.displayName = "upload.pdf"
                        $0.mediaType = "application/pdf"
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
                        $0.wikiID = .with { $0.value = WikiApiJobSocketTests.fixtureWikiID }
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
                        $0.wikiID = .with { $0.value = WikiApiJobSocketTests.fixtureWikiID }
                        $0.uploadID = .with { $0.value = uploadID }
                        $0.sha256 = sha256
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        /// Stage complete bytes as one sealed upload (begin → write →
        /// finish) and return (uploadID, digest).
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
        #expect(details.count == 1, "expected exactly one typed detail, got \(details.count)",
                sourceLocation: sourceLocation)
        guard let detail = details.first else {
            throw WikiApiFailure(code: .internalError, reason: .unspecified, message: "no detail")
        }
        #expect(detail.reason == reason, "reason \(detail.reason), wanted \(reason)",
                sourceLocation: sourceLocation)
        return detail
    }

    // MARK: - SubmitJob: creation, linkage, idempotency

    @Test("SubmitJob creates a QUEUED job and a queue item linked by the JobId")
    func submitCreatesLinkedJobAndItem() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-submit")

        let reply = try await client.submitInline(
            submissionID: "01JSUBMISSION00000000000001",
            data: Self.inlineBytes, bearer: bearer)
        let job = reply.job
        #expect(!job.jobID.value.isEmpty)
        #expect(job.submissionID.value == "01JSUBMISSION00000000000001")
        #expect(job.state == .queued)
        #expect(job.permittedActions == [.cancel])
        #expect(job.hasAcceptedAt)
        #expect(!job.hasFinishedAt)
        #expect(job.revision > 0)

        // The queue item is execution detail under the job: the ledger and
        // the item agree through queue_items.job_id.
        let jobID = JobID(rawValue: job.jobID.value)
        let item = try #require(
            try harness.queueStore.item(forJobID: jobID), "the submit must enqueue an item")
        #expect(item.jobID == jobID)
        let ledgerJob = try #require(try harness.queueStore.job(forQueueItemID: item.id))
        #expect(ledgerJob.id == jobID)
        #expect(ledgerJob.state == .queued)
        #expect(ledgerJob.intent == .convert)

        // The inline bytes became a stored source, readable through
        // ReadContent — the fixture store holds what createSource received.
        let sourceID = try #require(harness.sources.first())
        let content = try await client.readContent(sourceID: sourceID.rawValue, bearer: bearer)
        #expect(content.data == Self.inlineBytes)
    }

    @Test("A duplicate SubmitJob returns the same job with exactly one receipt")
    func duplicateSubmitReturnsSameJobOneReceipt() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-dupe")
        let submissionID = "01JSUBMISSION00000000000002"

        let first = try await client.submitInline(
            submissionID: submissionID, data: Self.inlineBytes, bearer: bearer)
        let replay = try await client.submitInline(
            submissionID: submissionID, data: Self.inlineBytes, bearer: bearer)

        // The same key returns the ORIGINAL job.
        #expect(replay.job.jobID.value == first.job.jobID.value)
        #expect(replay.job.state == first.job.state)

        // Exactly one job, one queue item, one receipt.
        let wiki = WikiID(rawValue: WikiApiJobSocketTests.fixtureWikiID)
        let jobs = try harness.queueStore.jobs(wikiID: wiki)
        #expect(jobs.count == 1)
        let caller = CallerID(rawValue: WikiApiJobSocketTests.fixtureCaller)
        let receipt = try #require(try harness.queueStore.submissionReceipt(
            callerID: caller, wikiID: wiki,
            submissionID: SubmissionID(rawValue: submissionID)))
        #expect(receipt.jobID == JobID(rawValue: first.job.jobID.value))
        let dedupeKey = try WikiApiJobOperations.submissionDedupeKey(
            caller: .init(login: WikiApiJobSocketTests.fixtureCaller, connectionID: "job-dupe"),
            wikiID: WikiApiJobSocketTests.fixtureWikiID, submissionID: submissionID)
        #expect(try harness.queueStore.item(forDedupeKey: dedupeKey) != nil)
    }

    @Test("A sealed-upload submission verifies the digest and stores the bytes")
    func uploadSubmissionVerifiesDigest() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-upload")

        // Stage a sealed upload through the upload RPCs.
        let bytes = Data("Uploaded source content for a job.".utf8)
        let staged = try await client.stageSealedUpload(bytes, bearer: bearer)

        // SubmitJob with a WRONG digest fails without creating a job.
        let wrongDigest = Data(SHA256.hash(data: Data("nope".utf8)))
        do {
            _ = try await client.submitUpload(
                submissionID: "01JSUBMISSION00000000000003",
                uploadID: staged.uploadID, sha256: wrongDigest, bearer: bearer)
            Issue.record("a digest mismatch must fail")
        } catch {
            _ = try Self.requireDetail(
                error, code: .failedPrecondition, reason: .uploadDigestMismatch)
        }
        #expect(try harness.queueStore.jobs(
            wikiID: WikiID(rawValue: WikiApiJobSocketTests.fixtureWikiID)).count == 0)

        // The correct digest accepts: the sealed bytes become the source.
        let reply = try await client.submitUpload(
            submissionID: "01JSUBMISSION00000000000004",
            uploadID: staged.uploadID, sha256: staged.sha256, bearer: bearer)
        #expect(reply.job.state == .queued)
        let sourceID = try #require(harness.sources.first())
        let content = try await client.readContent(sourceID: sourceID.rawValue, bearer: bearer)
        #expect(content.data == bytes)
    }

    // MARK: - FindSubmission / GetJob / ListJobs

    @Test("FindSubmission finds the job; an unknown submission returns no job")
    func findSubmissionFindsJob() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-find")

        let submitted = try await client.submitInline(
            submissionID: "01JSUBMISSION00000000000005",
            data: Self.inlineBytes, bearer: bearer)
        let found = try await client.findSubmission(
            submissionID: "01JSUBMISSION00000000000005", bearer: bearer)
        #expect(found.hasJob)
        #expect(found.job.jobID.value == submitted.job.jobID.value)

        let missing = try await client.findSubmission(
            submissionID: "01JSUBMISSION00000000000099", bearer: bearer)
        #expect(!missing.hasJob, "a missing record is data, not an error")
    }

    @Test("GetJob and ListJobs reflect the state and filter it")
    func getAndListReflectState() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-getlist")

        let submitted = try await client.submitInline(
            submissionID: "01JSUBMISSION00000000000006",
            data: Self.inlineBytes, bearer: bearer)
        let jobID = submitted.job.jobID.value

        let fetched = try await client.getJob(jobID, bearer: bearer)
        #expect(fetched.job.jobID.value == jobID)
        #expect(fetched.job.state == .queued)
        #expect(fetched.job.permittedActions == [.cancel])

        let queued = try await client.listJobs(states: [.queued], bearer: bearer)
        #expect(queued.jobs.count == 1)
        #expect(queued.jobs[0].jobID.value == jobID)
        #expect(!queued.hasNextPageCursor)

        let cancelled = try await client.listJobs(states: [.cancelled], bearer: bearer)
        #expect(cancelled.jobs.isEmpty)
    }

    // MARK: - CancelJob / RetryJob

    @Test("CancelJob cancels a queued job, mirrors CANCELLED, and is idempotent")
    func cancelMirrorsAndIsIdempotent() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-cancel")

        let submitted = try await client.submitInline(
            submissionID: "01JSUBMISSION00000000000007",
            data: Self.inlineBytes, bearer: bearer)
        let jobID = submitted.job.jobID.value

        let cancelled = try await client.cancelJob(jobID, bearer: bearer)
        #expect(cancelled.job.state == .cancelled)
        #expect(cancelled.job.permittedActions.isEmpty)
        #expect(cancelled.job.hasFinishedAt)

        // The queue item is cancelled too (the mirror's source).
        let jobIDTyped = JobID(rawValue: jobID)
        let item = try #require(try harness.queueStore.item(forJobID: jobIDTyped))
        #expect(item.state == .cancelled)

        // A cancel on a finished job returns that finished job, no error.
        let again = try await client.cancelJob(jobID, bearer: bearer)
        #expect(again.job.state == .cancelled)
    }

    @Test("RetryJob returns a FAILED job to QUEUED; queued and cancelled refuse retry")
    func retryTransitionsAndRefuses() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-retry")

        let submitted = try await client.submitInline(
            submissionID: "01JSUBMISSION00000000000008",
            data: Self.inlineBytes, bearer: bearer)
        let jobID = submitted.job.jobID.value

        // Retry on a QUEUED job is REASON_ACTION_NOT_PERMITTED with the
        // not_permitted context.
        do {
            _ = try await client.retryJob(
                jobID, submissionID: "01JSUBMISSION00000000000009", bearer: bearer)
            Issue.record("retrying a queued job must fail")
        } catch {
            let detail = try Self.requireDetail(
                error, code: .failedPrecondition, reason: .actionNotPermitted)
            guard case .notPermitted(let context) = detail.context else {
                Issue.record("the detail must carry not_permitted, got \(detail.context)")
                return
            }
            #expect(context.state == .queued)
            #expect(context.permitted == [.cancel])
        }

        // A FAILED job is retriable: the engine runs then fails the item
        // (the mirror writes FAILED); retry returns the job to QUEUED and
        // is idempotent under its own submission id.
        let item = try #require(try harness.queueStore.item(forJobID: JobID(rawValue: jobID)))
        try harness.queueStore.markRunning(
            id: item.id, providerID: ProviderID(rawValue: "fixture-engine"))
        try harness.queueStore.markFailed(id: item.id, error: "engine failure")
        let failed = try await client.getJob(jobID, bearer: bearer)
        #expect(failed.job.state == .failed)
        #expect(failed.job.permittedActions == [.retry])

        let retried = try await client.retryJob(
            jobID, submissionID: "01JSUBMISSION00000000000010", bearer: bearer)
        #expect(retried.job.state == .queued)
        #expect(retried.job.permittedActions == [.cancel])
        #expect(!retried.job.hasFinishedAt)

        let replay = try await client.retryJob(
            jobID, submissionID: "01JSUBMISSION00000000000010", bearer: bearer)
        #expect(replay.job.jobID.value == jobID)
        #expect(replay.job.state == .queued)

        // Cancel, then retry: CANCELLED has no permitted actions, so the
        // same typed failure refuses it (the contract permits a retry only
        // from FAILED) — permitted_actions and the retry gate agree.
        _ = try await client.cancelJob(jobID, bearer: bearer)
        do {
            _ = try await client.retryJob(
                jobID, submissionID: "01JSUBMISSION00000000000011", bearer: bearer)
            Issue.record("retrying a cancelled job must fail")
        } catch {
            let detail = try Self.requireDetail(
                error, code: .failedPrecondition, reason: .actionNotPermitted)
            guard case .notPermitted(let context) = detail.context else {
                Issue.record("the detail must carry not_permitted, got \(detail.context)")
                return
            }
            #expect(context.state == .cancelled)
            #expect(context.permitted.isEmpty)
        }
    }

    // MARK: - Caller isolation

    @Test("A job submitted by caller A is not found for caller B on the same wiki")
    func callerIsolationNotFoundForOtherCaller() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-isolation")

        // Caller A submits and can read its own job.
        let submitted = try await client.submitInline(
            submissionID: "01JSUBMISSION00000000000012",
            data: Self.inlineBytes, bearer: bearer)
        let jobID = submitted.job.jobID.value
        let own = try await client.getJob(jobID, bearer: bearer)
        #expect(own.job.jobID.value == jobID)

        // Caller B (same wiki): the job is not found — GetJob, CancelJob,
        // and RetryJob each answer NOT_FOUND, and FindSubmission carries no
        // job. The probing rule: B cannot even tell the job exists.
        harness.caller.switchTo(WikiApiJobSocketTests.secondCaller)

        do {
            _ = try await client.getJob(jobID, bearer: bearer)
            Issue.record("another caller's job must not be readable")
        } catch {
            _ = try Self.requireDetail(error, code: .notFound, reason: .jobNotFound)
        }
        do {
            _ = try await client.cancelJob(jobID, bearer: bearer)
            Issue.record("another caller's job must not be cancellable")
        } catch {
            _ = try Self.requireDetail(error, code: .notFound, reason: .jobNotFound)
        }
        do {
            _ = try await client.retryJob(
                jobID, submissionID: "01JSUBMISSION00000000000013", bearer: bearer)
            Issue.record("another caller's job must not be retriable")
        } catch {
            _ = try Self.requireDetail(error, code: .notFound, reason: .jobNotFound)
        }
        let found = try await client.findSubmission(
            submissionID: "01JSUBMISSION00000000000012", bearer: bearer)
        #expect(!found.hasJob)

        // Caller A still sees the job unchanged.
        harness.caller.switchTo(WikiApiJobSocketTests.fixtureCaller)
        let again = try await client.getJob(jobID, bearer: bearer)
        #expect(again.job.state == .queued)
    }

    // MARK: - Concurrent duplicate submissions

    @Test("Two concurrent SubmitJob calls with the same key converge on one job")
    func concurrentDuplicateSubmitConverges() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-concurrent")
        let submissionID = "01JSUBMISSION00000000000014"

        // Both calls run concurrently over the live socket: both miss the
        // receipt, both enqueue under the same dedupe key (the store's
        // idempotent insert converges on ONE item), and both record the
        // receipt first-wins.
        let replies = try await withThrowingTaskGroup(
            of: WikiAPISubmitJobReply.self
        ) { group -> [WikiAPISubmitJobReply] in
            for _ in 0 ..< 2 {
                group.addTask {
                    try await client.submitInline(
                        submissionID: submissionID,
                        data: Self.inlineBytes, bearer: bearer)
                }
            }
            var collected: [WikiAPISubmitJobReply] = []
            for try await reply in group { collected.append(reply) }
            return collected
        }

        #expect(replies.count == 2)
        let jobIDs = Set(replies.map { $0.job.jobID.value })
        #expect(jobIDs.count == 1, "both calls must return the SAME job, got \(jobIDs)")

        // Exactly one job, one queue item, one receipt in the ledger.
        let wiki = WikiID(rawValue: WikiApiJobSocketTests.fixtureWikiID)
        let jobs = try harness.queueStore.jobs(wikiID: wiki)
        #expect(jobs.count == 1)
        let items = try harness.queueStore.loadItems(wikiID: wiki)
        #expect(items.count == 1)
        let caller = CallerID(rawValue: WikiApiJobSocketTests.fixtureCaller)
        let receipt = try #require(try harness.queueStore.submissionReceipt(
            callerID: caller, wikiID: wiki,
            submissionID: SubmissionID(rawValue: submissionID)))
        #expect(receipt.jobID == JobID(rawValue: jobIDs.first ?? ""))
    }

    // MARK: - Invalid cursor

    @Test("An invalid ListJobs cursor fails with REASON_INVALID_REQUEST")
    func invalidCursorFailsInvalidRequest() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-cursor")

        // One job exists so the listing is non-empty; a garbage cursor must
        // fail, not silently restart the listing.
        _ = try await client.submitInline(
            submissionID: "01JSUBMISSION00000000000015",
            data: Self.inlineBytes, bearer: bearer)

        for garbage in ["not-a-cursor", "v2:1:x", "v1:not-a-number:abc", "v1"] {
            do {
                _ = try await client.listJobs(cursor: garbage, bearer: bearer)
                Issue.record("cursor \(garbage) must fail")
            } catch {
                let detail = try Self.requireDetail(
                    error, code: .invalidArgument, reason: .invalidRequest)
                #expect(!detail.message.isEmpty)
            }
        }

        // A well-formed cursor the server issued is accepted.
        let page = try await client.listJobs(bearer: bearer)
        #expect(page.jobs.count == 1)
        #expect(!page.hasNextPageCursor)
    }

    // MARK: - Not found

    @Test("An unknown job fails NOT_FOUND with jobNotFound")
    func unknownJobFailsNotFound() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-missing")
        let unknown = "01JUNKNOWNJOB0000000000000000"

        do {
            _ = try await client.getJob(unknown, bearer: bearer)
            Issue.record("an unknown job must fail")
        } catch {
            _ = try Self.requireDetail(error, code: .notFound, reason: .jobNotFound)
        }

        do {
            _ = try await client.cancelJob(unknown, bearer: bearer)
            Issue.record("cancelling an unknown job must fail")
        } catch {
            _ = try Self.requireDetail(error, code: .notFound, reason: .jobNotFound)
        }

        do {
            _ = try await client.retryJob(
                unknown, submissionID: "01JSUBMISSION00000000000011", bearer: bearer)
            Issue.record("retrying an unknown job must fail")
        } catch {
            _ = try Self.requireDetail(error, code: .notFound, reason: .jobNotFound)
        }
    }
}
#endif
