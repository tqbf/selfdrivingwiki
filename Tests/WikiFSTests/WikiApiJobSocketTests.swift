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

    /// The conflict-seam invocations the fixture engine saw, so a test can
    /// prove WHICH seam a resolution arm drove: KeepCurrent withdraws, the
    /// other arms resolve with a body.
    final class ConflictSeamLog: @unchecked Sendable {
        struct Invocation: Equatable {
            var withdrew: Bool
            var workspaceID: String
            var pageID: String?
            var body: String?
        }

        private let lock = NSLock()
        private var invocations: [Invocation] = []

        func record(_ invocation: Invocation) {
            lock.withLock { invocations.append(invocation) }
        }

        var all: [Invocation] {
            lock.withLock { invocations }
        }
    }

    // MARK: - Harness

    private struct Harness {
        let container: URL
        let listener: DaemonGRPCListener
        let store: DaemonSessionStore
        let queueStore: QueueStore
        let jobEventHub: WikiApiJobEventHub
        let sources: SourceBox
        let caller: CallerBox
        let conflictSeams: ConflictSeamLog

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
            let conflictSeams = ConflictSeamLog()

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
                    // An inline/upload submission becomes a stored source;
                    // the stash lets ReadContent serve the bytes back.
                    let id = sources.create()
                    sources.setBytes(command.bytes, for: id)
                    return id
                },
                resolveWorkspaceConflict: { _, _, workspaceID, pageID, body in
                    // The fixture's resolve: the decision commits in the
                    // ledger; no real workspace stands behind this harness.
                    conflictSeams.record(.init(
                        withdrew: false, workspaceID: workspaceID.rawValue,
                        pageID: pageID?.rawValue, body: body))
                },
                withdrawConflict: { _, _, workspaceID, pageID in
                    // The fixture's KeepCurrent arm: the proposal is
                    // withdrawn — no body is staged for it.
                    conflictSeams.record(.init(
                        withdrew: true, workspaceID: workspaceID.rawValue,
                        pageID: pageID?.rawValue, body: nil))
                },
                retryMerge: { _, _, _ in
                    // The fixture's republish: no pages merge; the job still
                    // leaves AWAITING_INPUT and settles SUCCEEDED. An empty
                    // commit set is the contract's clean zero-page
                    // publication.
                    WorkspaceMergeOutcome(pageCommits: [], indexVersion: nil)
                })

            // The watch hub: the same in-memory log the production mount
            // serves, fed by the store's post-commit job-change observer.
            let jobEventHub = WikiApiJobEventHub()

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
                queueStore: queueStore, jobEventHub: jobEventHub,
                sources: sources, caller: callerBox, conflictSeams: conflictSeams)
        }

        /// Bounded wait until `count` watch streams have registered on the
        /// hub — so a test's state writes cannot race its subscriptions
        /// (registration happens server-side, after the client call lands).
        func awaitRegistrations(count: Int, wikiID: String) async throws {
            for _ in 0 ..< 200 {
                if jobEventHub.streamCount(wikiID: wikiID) >= count { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            Issue.record("\(count) watch streams did not register in time")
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

        /// The full-request submit helper the option-carriage tests use.
        func submit(_ message: WikiAPISubmitJobRequest, bearer: String)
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

        func listJobChanges(
            _ jobID: String, pageSize: UInt32 = 0, cursor: String? = nil, bearer: String
        ) async throws -> WikiAPIListJobChangesReply {
            try await stub.listJobChanges(
                request: ClientRequest(
                    message: WikiAPIListJobChangesRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiJobSocketTests.fixtureWikiID }
                        $0.jobID = .with { $0.value = jobID }
                        $0.pageSize = pageSize
                        if let cursor { $0.pageCursor = cursor }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func listJobConflicts(
            _ jobID: String, bearer: String
        ) async throws -> WikiAPIListJobConflictsReply {
            try await stub.listJobConflicts(
                request: ClientRequest(
                    message: WikiAPIListJobConflictsRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiJobSocketTests.fixtureWikiID }
                        $0.jobID = .with { $0.value = jobID }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func resolveJobConflict(
            jobID: String, pageID: String, revision: Data, keepCurrent: Bool, bearer: String
        ) async throws -> WikiAPIResolveJobConflictReply {
            try await stub.resolveJobConflict(
                request: ClientRequest(
                    message: WikiAPIResolveJobConflictRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiJobSocketTests.fixtureWikiID }
                        $0.jobID = .with { $0.value = jobID }
                        $0.target = .with { $0.page = .with { $0.value = pageID } }
                        $0.revision = revision
                        if keepCurrent {
                            $0.keepCurrent = .init()
                        } else {
                            $0.acceptProposed = .init()
                        }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func readConflictText(
            jobID: String, pageID: String, revision: Data, bearer: String
        ) async throws -> WikiAPIReadContentReply {
            try await stub.readContent(
                request: ClientRequest(
                    message: WikiAPIReadContentRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiJobSocketTests.fixtureWikiID }
                        $0.reference = .with {
                            $0.conflictText = .with {
                                $0.jobID = .with { $0.value = jobID }
                                $0.target = .with { $0.page = .with { $0.value = pageID } }
                                $0.role = .proposed
                                $0.revision = revision
                            }
                        }
                        $0.offset = 0
                        $0.limit = 1024 * 1024
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        /// Collect `count` JobEvents from a watch stream. The stream stays
        /// open until `count` events arrive or it fails; run the state
        /// changes on another task while this is awaiting (bounded by the
        /// suite's `.timeLimit`, never a pool block). The events are built
        /// INSIDE the stream closure, so nothing mutable crosses the
        /// `@Sendable` boundary.
        func watchEvents(
            resumeCursor: WikiAPIJobEventCursor?, count: Int, bearer: String
        ) async throws -> [WikiAPIJobEvent] {
            try await stub.watchJobs(
                request: ClientRequest(
                    message: WikiAPIWatchJobsRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiJobSocketTests.fixtureWikiID }
                        if let resumeCursor { $0.resumeCursor = resumeCursor }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions()
            ) { response in
                var collected: [WikiAPIJobEvent] = []
                for try await event in response.messages {
                    collected.append(event)
                    if collected.count >= count { break }
                }
                return collected
            }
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
            kind: "submission",
            caller: .init(login: WikiApiJobSocketTests.fixtureCaller, connectionID: "job-dupe"),
            wikiID: WikiApiJobSocketTests.fixtureWikiID, submissionID: submissionID)
        #expect(try harness.queueStore.item(forDedupeKey: dedupeKey) != nil)
    }

    @Test("ImportOptions carry every conversion payload field to the queue item")
    func convertImportOptionsCarryEveryPayloadField() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-options-convert")

        // The extraction-surface payload: routing overrides, the
        // on-device-speech transcription intent, the import-conversion
        // workload intent, and recorded display names.
        let sourceID = "01" + String(repeating: "A", count: 24)
        let reply = try await client.submit(.with {
            $0.wikiID = .with { $0.value = Self.fixtureWikiID }
            $0.submissionID = .with { $0.value = "01JSUBMISSION00000000000011" }
            $0.input = .source(.with {
                $0.sourceID = .with { $0.value = sourceID }
            })
            $0.convert = .init()
            $0.importOptions = .with {
                $0.stageRouting = ["backend": "applePDF", "htmlBackend": "webkit"]
                $0.transcriptionIntent = .onDeviceSpeech
                $0.workloadIntent = .importConversion
                $0.recordedNames = [sourceID: "Recorded source name"]
            }
        }, bearer: bearer)

        let item = try #require(try harness.queueStore.item(
            forJobID: JobID(rawValue: reply.job.jobID.value)))
        #expect(item.queue == .extraction)
        #expect(item.payload.sourceIDs == [SourceID(rawValue: sourceID)])
        #expect(item.payload.stageRouting == ["backend": "applePDF", "htmlBackend": "webkit"])
        #expect(item.payload.transcriptionIntent == .onDeviceSpeech)
        #expect(item.payload.workloadIntent == .importConversion)
        #expect(item.payload.recordedNames == [sourceID: "Recorded source name"])
    }

    @Test("ImportOptions extra_sources carry a multi-source ingest payload")
    func ingestExtraSourcesCarryMultiSourcePayload() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-options-extras")

        // The ingestion surface's multi-source payload: the `source` input
        // arm names the first source, `extra_sources` appends the rest.
        let first = "01" + String(repeating: "B", count: 24)
        let second = "01" + String(repeating: "C", count: 24)
        let third = "01" + String(repeating: "D", count: 24)
        let reply = try await client.submit(.with {
            $0.wikiID = .with { $0.value = Self.fixtureWikiID }
            $0.submissionID = .with { $0.value = "01JSUBMISSION00000000000012" }
            $0.input = .source(.with {
                $0.sourceID = .with { $0.value = first }
            })
            $0.ingest = .init()
            $0.importOptions = .with {
                $0.extraSources = [
                    .with { $0.sourceID = .with { $0.value = second } },
                    .with { $0.sourceID = .with { $0.value = third } },
                ]
                $0.recordedNames = [first: "First", second: "Second", third: "Third"]
            }
        }, bearer: bearer)

        let item = try #require(try harness.queueStore.item(
            forJobID: JobID(rawValue: reply.job.jobID.value)))
        #expect(item.queue == .ingestion)
        #expect(item.payload.sourceIDs == [
            SourceID(rawValue: first), SourceID(rawValue: second), SourceID(rawValue: third),
        ])
        #expect(item.payload.recordedNames == [
            first: "First", second: "Second", third: "Third",
        ])
    }

    @Test("A lint selection submission carries no input arm and names the targets")
    func lintSelectionSubmissionCarriesTheSelection() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-options-lint")

        // Page-level lint: `lint` present with page ids, no input arm.
        let pageA = "01" + String(repeating: "E", count: 24)
        let pageB = "01" + String(repeating: "F", count: 24)
        let paged = try await client.submit(.with {
            $0.wikiID = .with { $0.value = Self.fixtureWikiID }
            $0.submissionID = .with { $0.value = "01JSUBMISSION00000000000013" }
            $0.ingest = .init()
            $0.importOptions = .with {
                $0.lint = .with {
                    $0.pageIds = [
                        .with { $0.value = pageA }, .with { $0.value = pageB },
                    ]
                }
                $0.recordedNames = [pageA: "Page A", pageB: "Page B"]
            }
        }, bearer: bearer)
        let pagedItem = try #require(try harness.queueStore.item(
            forJobID: JobID(rawValue: paged.job.jobID.value)))
        #expect(pagedItem.payload.sourceIDs == [])
        #expect(pagedItem.payload.lintPageIDs == [PageID(rawValue: pageA), PageID(rawValue: pageB)])
        #expect(pagedItem.payload.recordedNames == [pageA: "Page A", pageB: "Page B"])

        // Whole-wiki lint: `lint` present with an EMPTY page id list.
        let wholeWiki = try await client.submit(.with {
            $0.wikiID = .with { $0.value = Self.fixtureWikiID }
            $0.submissionID = .with { $0.value = "01JSUBMISSION00000000000014" }
            $0.ingest = .init()
            $0.importOptions = .with {
                $0.lint = .with { $0.pageIds = [] }
            }
        }, bearer: bearer)
        let wholeWikiItem = try #require(try harness.queueStore.item(
            forJobID: JobID(rawValue: wholeWiki.job.jobID.value)))
        #expect(wholeWikiItem.payload.lintPageIDs == [])
    }

    @Test("Unserved import-option combinations are rejected, never dropped")
    func unservedImportOptionCombinationsFail() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-options-invalid")
        let sourceID = "01" + String(repeating: "0", count: 24)

        // extra_sources with a non-source input arm.
        do {
            _ = try await client.submit(.with {
                $0.wikiID = .with { $0.value = Self.fixtureWikiID }
                $0.submissionID = .with { $0.value = "01JSUBMISSION00000000000015" }
                $0.inline = .with {
                    $0.displayName = "inline.md"
                    $0.data = Self.inlineBytes
                }
                $0.convert = .init()
                $0.importOptions = .with {
                    $0.extraSources = [
                        .with { $0.sourceID = .with { $0.value = sourceID } }
                    ]
                }
            }, bearer: bearer)
            Issue.record("extra_sources with an inline input arm must fail")
        } catch {
            _ = try Self.requireDetail(
                error, code: .invalidArgument, reason: .invalidRequest)
        }

        // A lint selection with an input arm.
        do {
            _ = try await client.submit(.with {
                $0.wikiID = .with { $0.value = Self.fixtureWikiID }
                $0.submissionID = .with { $0.value = "01JSUBMISSION00000000000016" }
                $0.input = .source(.with {
                    $0.sourceID = .with { $0.value = sourceID }
                })
                $0.ingest = .init()
                $0.importOptions = .with {
                    $0.lint = .with { $0.pageIds = [] }
                }
            }, bearer: bearer)
            Issue.record("a lint selection with an input arm must fail")
        } catch {
            _ = try Self.requireDetail(
                error, code: .invalidArgument, reason: .invalidRequest)
        }

        // An execution intent that names another arm's stage.
        do {
            _ = try await client.submit(.with {
                $0.wikiID = .with { $0.value = Self.fixtureWikiID }
                $0.submissionID = .with { $0.value = "01JSUBMISSION00000000000017" }
                $0.input = .source(.with {
                    $0.sourceID = .with { $0.value = sourceID }
                })
                $0.ingest = .init()
                $0.importOptions = .with {
                    $0.workloadIntent = .importConversion
                }
            }, bearer: bearer)
            Issue.record("a workload intent on the ingest arm must fail")
        } catch {
            _ = try Self.requireDetail(
                error, code: .invalidArgument, reason: .invalidRequest)
        }

        // A stage-routing key the server does not serve.
        do {
            _ = try await client.submit(.with {
                $0.wikiID = .with { $0.value = Self.fixtureWikiID }
                $0.submissionID = .with { $0.value = "01JSUBMISSION00000000000018" }
                $0.input = .source(.with {
                    $0.sourceID = .with { $0.value = sourceID }
                })
                $0.convert = .init()
                $0.importOptions = .with {
                    $0.stageRouting = ["unknown-key": "value"]
                }
            }, bearer: bearer)
            Issue.record("an unserved stage-routing key must fail")
        } catch {
            _ = try Self.requireDetail(
                error, code: .invalidArgument, reason: .invalidRequest)
        }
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

    @Test("CancelJob on a RUNNING job records CANCELLING, refuses a second cancel, then settles")
    func cancelRunningRecordsCancellingRefusesSecondCancelThenSettles() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-cancel-running")

        let submitted = try await client.submitInline(
            submissionID: "01JSUBMISSION00000000000014",
            data: Self.inlineBytes, bearer: bearer)
        let jobID = submitted.job.jobID.value
        let jobIDTyped = JobID(rawValue: jobID)

        // The fixture engine claims the item (the job mirrors RUNNING), then
        // the cancel arrives while the attempt's worker is in flight.
        let item = try #require(try harness.queueStore.item(forJobID: jobIDTyped))
        try harness.queueStore.markRunning(
            id: item.id, providerID: ProviderID(rawValue: "fixture-engine"))

        // The cancel write records CANCELLING — never CANCELLED while the
        // worker may still commit — and CANCELLING permits no actions.
        let cancelling = try await client.cancelJob(jobID, bearer: bearer)
        #expect(cancelling.job.state == .cancelling)
        #expect(cancelling.job.permittedActions.isEmpty)
        #expect(try harness.queueStore.job(for: jobIDTyped)?.state == .cancelling)
        #expect(try harness.queueStore.getItem(item.id)?.state == .cancelled)

        // A second cancel on a CANCELLING job is the contract's typed
        // refusal: FAILED_PRECONDITION / ACTION_NOT_PERMITTED naming the
        // state and its (empty) permitted actions. The ledger is untouched.
        do {
            _ = try await client.cancelJob(jobID, bearer: bearer)
            Issue.record("a second cancel of a CANCELLING job must fail")
        } catch {
            let detail = try Self.requireDetail(
                error, code: .failedPrecondition, reason: .actionNotPermitted)
            guard case .notPermitted(let context) = detail.context else {
                Issue.record("the detail must carry not_permitted, got \(detail.context)")
                return
            }
            #expect(context.state == .cancelling)
            #expect(context.permitted.isEmpty)
        }
        #expect(try harness.queueStore.job(for: jobIDTyped)?.state == .cancelling)

        // The worker settles without a publication: the attempt is provably
        // stopped (the settlement close runs at the worker's return) and no
        // publication row exists → the job ends CANCELLED.
        let closed = try #require(
            try harness.queueStore.settleCancellingJob(
                jobID: jobIDTyped, attemptSucceeded: false))
        #expect(closed == .cancelled)
        let settled = try await client.getJob(jobID, bearer: bearer)
        #expect(settled.job.state == .cancelled)
        #expect(settled.job.hasFinishedAt)
        // The lifecycle is visible in the change log through the same store.
        let changes = try harness.queueStore.jobChanges(jobID: jobIDTyped)
        #expect(changes.map(\.state) == [.queued, .running, .cancelling, .cancelled])
    }

    @Test("CancelJob during a resolve republish returns the job instead of throwing on the un-cancellable item")
    func cancelDuringRepublishReturnsJobInsteadOfThrowing() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-cancel-republish")

        let submitted = try await client.submitInline(
            submissionID: "01JSUBMISSION00000000000016",
            data: Self.inlineBytes, bearer: bearer)
        let jobID = submitted.job.jobID.value
        let jobIDTyped = JobID(rawValue: jobID)

        // Build the resolve-republish window: the item FAILED under the
        // conflict hook with the job AWAITING_INPUT, and the resolve path
        // forces the JOB back through QUEUED to RUNNING for its inline
        // republish while the item stays FAILED — no cancellable worker
        // stands behind the job.
        let item = try #require(try harness.queueStore.item(forJobID: jobIDTyped))
        try harness.queueStore.markRunning(
            id: item.id, providerID: ProviderID(rawValue: "fixture-engine"))
        _ = try harness.queueStore.recordJobConflicts(
            jobID: jobIDTyped,
            workspaceID: WorkspaceID(rawValue: "01HWORKSPACE0000000000"),
            conflicts: [.init(
                targetPageID: PageID(rawValue: ULID.generate()), title: nil,
                baseText: nil, currentText: "c", proposedText: "p")])
        _ = try harness.queueStore.setJobState(jobIDTyped, to: .awaitingInput)
        try harness.queueStore.markFailed(id: item.id, error: "conflicts")
        _ = try harness.queueStore.setJobState(jobIDTyped, to: .queued)
        _ = try harness.queueStore.setJobState(jobIDTyped, to: .running)
        #expect(try harness.queueStore.job(for: jobIDTyped)?.state == .running)
        #expect(try harness.queueStore.item(forJobID: jobIDTyped)?.state == .failed)

        // CancelJob is always safe to call. The item cannot take a cancel,
        // so the handler must NOT drive the seam (its compare-and-set would
        // throw) — it returns the job as it is, records no CANCELLING (no
        // settle driver would close it), and lets the republish that forced
        // RUNNING settle the job itself.
        let cancelled = try await client.cancelJob(jobID, bearer: bearer)
        #expect(cancelled.job.state == .running)
        #expect(try harness.queueStore.job(for: jobIDTyped)?.state == .running)
        #expect(try harness.queueStore.item(forJobID: jobIDTyped)?.state == .failed)
    }

    @Test("A CANCELLING job whose publication committed settles SUCCEEDED with the committed versions in ListJobChanges")
    func cancellingJobWithCommittedPublicationSettlesSucceededWithVersions() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-cancel-published")

        let submitted = try await client.submitInline(
            submissionID: "01JSUBMISSION00000000000015",
            data: Self.inlineBytes, bearer: bearer)
        let jobID = submitted.job.jobID.value
        let jobIDTyped = JobID(rawValue: jobID)
        let item = try #require(try harness.queueStore.item(forJobID: jobIDTyped))
        try harness.queueStore.markRunning(
            id: item.id, providerID: ProviderID(rawValue: "fixture-engine"))

        let cancelling = try await client.cancelJob(jobID, bearer: bearer)
        #expect(cancelling.job.state == .cancelling)

        // The attempt raced the cancel and the publication committed after
        // it: the worker's publication row is the ledger's commit record,
        // carrying the page versions the merge committed (the same write the
        // daemon's ingestion provider makes right after its merge).
        let pageID = PageID(rawValue: ULID.generate())
        let committedVersion = PageID(rawValue: ULID.generate())
        try harness.queueStore.recordJobPublication(jobID: jobIDTyped, changes: [
            .page(pageID: pageID, versionID: committedVersion),
            .index(version: 41),
        ])

        // The settlement close reads the proof: publication committed →
        // SUCCEEDED (a cancel cannot unwrite committed pages).
        let closed = try #require(
            try harness.queueStore.settleCancellingJob(
                jobID: jobIDTyped, attemptSucceeded: false))
        #expect(closed == .succeeded)
        let settled = try await client.getJob(jobID, bearer: bearer)
        #expect(settled.job.state == .succeeded)

        // ListJobChanges returns the committed versions: the page target
        // names the version the publication committed, the index target the
        // version it wrote.
        let changes = try await client.listJobChanges(jobID, bearer: bearer)
        #expect(changes.changes.count == 2)
        let pageChange = try #require(changes.changes.first {
            if case .page = $0.target { return true } else { return false }
        })
        if case .page(let pageRef) = pageChange.target {
            #expect(pageRef.value == pageID.rawValue)
        }
        #expect(pageChange.hasPageVersion)
        #expect(pageChange.pageVersion.value == committedVersion.rawValue)
        let indexChange = try #require(changes.changes.first {
            if case .wikiIndex = $0.target { return true } else { return false }
        })
        #expect(!indexChange.hasPageVersion)
        #expect(indexChange.hasIndexContent)
        #expect(indexChange.indexContent.wikiIndexVersion.version == 41)
    }

    @Test("RetryJob creates a NEW retry_of job from FAILED; other states refuse")
    func retryCreatesNewJobAndRefusesOtherStates() async throws {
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
        // (the mirror writes FAILED). The retry creates a NEW job whose
        // retry_of names the failed one; the failed job stays FAILED.
        let item = try #require(try harness.queueStore.item(forJobID: JobID(rawValue: jobID)))
        try harness.queueStore.markRunning(
            id: item.id, providerID: ProviderID(rawValue: "fixture-engine"))
        try harness.queueStore.markFailed(id: item.id, error: "engine failure")
        let failed = try await client.getJob(jobID, bearer: bearer)
        #expect(failed.job.state == .failed)
        #expect(failed.job.permittedActions == [.retry])

        let retried = try await client.retryJob(
            jobID, submissionID: "01JSUBMISSION00000000000010", bearer: bearer)
        #expect(retried.job.jobID.value != jobID)
        #expect(retried.job.state == .queued)
        #expect(retried.job.permittedActions == [.cancel])
        #expect(retried.job.retryOf.originalJobID.value == jobID)
        let original = try await client.getJob(jobID, bearer: bearer)
        #expect(original.job.state == .failed)
        let originalItem = try #require(
            try harness.queueStore.item(forJobID: JobID(rawValue: jobID)))
        #expect(originalItem.state == .failed)
        let retryJob = try #require(
            try harness.queueStore.job(for: JobID(rawValue: retried.job.jobID.value)))
        #expect(retryJob.retryOf == JobID(rawValue: jobID))

        // A replay under the SAME retry submission id returns the SAME new
        // job (the retry's own idempotency key), still without touching the
        // failed original.
        let replay = try await client.retryJob(
            jobID, submissionID: "01JSUBMISSION00000000000010", bearer: bearer)
        #expect(replay.job.jobID.value == retried.job.jobID.value)
        #expect(replay.job.state == .queued)
        let jobs = try harness.queueStore.jobs(
            wikiID: WikiID(rawValue: WikiApiJobSocketTests.fixtureWikiID))
        #expect(jobs.count == 2)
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

    // MARK: - WatchJobs (gap-free hints)

    @Test("WatchJobs delivers ordered live hints and a resume cursor replays")
    func watchDeliversOrderedEventsAndResumes() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-watch")

        // One job exists BEFORE the subscribe; an absent cursor starts at
        // the end of the log, so the subscribe then sees only LIVE writes.
        let submitted = try await client.submitInline(
            submissionID: "01JSUBMISSION00000000000020",
            data: Self.inlineBytes, bearer: bearer)
        let jobID = JobID(rawValue: submitted.job.jobID.value)
        let item = try #require(try harness.queueStore.item(forJobID: jobID))

        let collector = Task {
            try await client.watchEvents(resumeCursor: nil, count: 2, bearer: bearer)
        }
        // The state writes must not race the server-side registration.
        try await harness.awaitRegistrations(count: 1, wikiID: WikiApiJobSocketTests.fixtureWikiID)

        // Two committed transitions → two ordered hints (RUNNING then
        // FAILED; the revision rides the write's millisecond stamp).
        try harness.queueStore.markRunning(
            id: item.id, providerID: ProviderID(rawValue: "fixture-engine"))
        try harness.queueStore.markFailed(id: item.id, error: "engine failure")

        let events = try await collector.value
        #expect(events.count == 2)
        #expect(events[0].cursor.sequence < events[1].cursor.sequence)
        #expect(events[0].jobID.value == jobID.rawValue)
        #expect(events[1].jobID.value == jobID.rawValue)
        #expect(events[0].revision <= events[1].revision)

        // Resume from the FIRST event's cursor: the replay delivers the
        // events after it, once, in order (no live event needed).
        let replayed = try await client.watchEvents(
            resumeCursor: events[0].cursor, count: 1, bearer: bearer)
        #expect(replayed.first?.cursor.sequence == events[1].cursor.sequence)
    }

    @Test("A stale watch cursor beyond retention fails REASON_RESYNC_REQUIRED")
    func staleWatchCursorFailsResync() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-watch-stale")

        // Nothing was ever appended on this wiki, so ANY sequence is beyond
        // retention; an unknown EPOCH fails the same typed check first.
        do {
            _ = try await client.watchEvents(
                resumeCursor: .with { $0.epoch = 1; $0.sequence = 99 },
                count: 1, bearer: bearer)
            Issue.record("a stale cursor must fail")
        } catch {
            _ = try Self.requireDetail(
                error, code: .failedPrecondition, reason: .resyncRequired)
        }
    }

    @Test("Two callers' watch streams both receive the same event")
    func watchStreamsDoNotCrossCallers() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let firstBearer = try harness.validBearer(connectionID: "watch-caller-a")
        let submitted = try await client.submitInline(
            submissionID: "01JSUBMISSION00000000000021",
            data: Self.inlineBytes, bearer: firstBearer)
        let jobID = JobID(rawValue: submitted.job.jobID.value)
        let item = try #require(try harness.queueStore.item(forJobID: jobID))

        // Caller A subscribes, then caller B subscribes. The registrations
        // are keyed by unique per-stream ids scoped to each caller — never
        // by the session credential — so B's stream must not replace A's.
        let collectorA = Task {
            try await client.watchEvents(resumeCursor: nil, count: 1, bearer: firstBearer)
        }
        harness.caller.switchTo(WikiApiJobSocketTests.secondCaller)
        let secondBearer = try harness.validBearer(connectionID: "watch-caller-b")
        let collectorB = Task {
            try await client.watchEvents(resumeCursor: nil, count: 1, bearer: secondBearer)
        }
        try await harness.awaitRegistrations(count: 2, wikiID: WikiApiJobSocketTests.fixtureWikiID)

        try harness.queueStore.markRunning(
            id: item.id, providerID: ProviderID(rawValue: "fixture-engine"))

        let eventsA = try await collectorA.value
        let eventsB = try await collectorB.value
        #expect(eventsA.first?.jobID.value == jobID.rawValue)
        #expect(eventsB.first?.jobID.value == jobID.rawValue)
        #expect(eventsA.first?.cursor.sequence == eventsB.first?.cursor.sequence)
    }

    // MARK: - Submission replay digest

    @Test("A replay with the same key but a different command fails REASON_SUBMISSION_CONFLICT")
    func changedCommandReplayFailsSubmissionConflict() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-replay")
        let submissionID = "01JSUBMISSION00000000000022"

        let first = try await client.submitInline(
            submissionID: submissionID, data: Self.inlineBytes, bearer: bearer)
        // An IDENTICAL replay returns the original job.
        let identical = try await client.submitInline(
            submissionID: submissionID, data: Self.inlineBytes, bearer: bearer)
        #expect(identical.job.jobID.value == first.job.jobID.value)

        // A DIFFERENT command under the same key (different input bytes →
        // different input identity) fails typed, naming the existing job.
        do {
            _ = try await client.submitInline(
                submissionID: submissionID,
                data: Data("Different content, same submission id.".utf8),
                bearer: bearer)
            Issue.record("a changed-command replay must fail")
        } catch {
            let detail = try Self.requireDetail(
                error, code: .failedPrecondition, reason: .submissionConflict)
            guard case .submissionConflict(let context) = detail.context else {
                Issue.record("the detail must carry submission_conflict")
                return
            }
            #expect(context.existingJobID.value == first.job.jobID.value)
        }
        let jobs = try harness.queueStore.jobs(
            wikiID: WikiID(rawValue: WikiApiJobSocketTests.fixtureWikiID))
        #expect(jobs.count == 1)
    }

    // MARK: - Conflicts: AWAITING_INPUT, list, resolve

    /// Drive a submitted job into the conflict state the ingestion hook
    /// produces: conflicts recorded on the ledger, the job AWAITING_INPUT,
    /// the queue item failed (the mirror must NOT downgrade the job).
    private static func driveToAwaitingInput(
        _ harness: Harness, jobID: String, pageID: PageID
    ) throws -> JobConflictRecord {
        let typedJobID = JobID(rawValue: jobID)
        let item = try #require(try harness.queueStore.item(forJobID: typedJobID))
        try harness.queueStore.markRunning(
            id: item.id, providerID: ProviderID(rawValue: "fixture-engine"))
        let conflict = try harness.queueStore.recordJobConflicts(
            jobID: typedJobID, workspaceID: WorkspaceID(rawValue: "01HWORKSPACE0000000000"),
            conflicts: [.init(
                targetPageID: pageID, title: "Fixture Page",
                baseText: "base text", currentText: "current text",
                proposedText: "proposed text")])
        _ = try harness.queueStore.setJobState(typedJobID, to: .awaitingInput)
        // The queue item keeps today's failure state (the queue UI's
        // behavior is unchanged); the mirror cannot downgrade the job.
        try harness.queueStore.markFailed(id: item.id, error: "conflicts")
        return try #require(conflict.first)
    }

    @Test("An AWAITING_INPUT job lists conflicts; the wrong token fails; the right token resolves")
    func conflictsListAndResolve() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-conflicts")

        let submitted = try await client.submitInline(
            submissionID: "01JSUBMISSION00000000000030",
            data: Self.inlineBytes, bearer: bearer)
        let jobID = submitted.job.jobID.value
        let pageID = PageID(rawValue: ULID.generate())
        let conflict = try Self.driveToAwaitingInput(
            harness, jobID: jobID, pageID: pageID)

        // The job is AWAITING_INPUT despite the failed ITEM (the transition
        // table guard), with RESOLVE_CONFLICT + CANCEL permitted.
        let job = try await client.getJob(jobID, bearer: bearer)
        #expect(job.job.state == .awaitingInput)
        #expect(job.job.permittedActions == [.resolveConflict, .cancel])
        let item = try #require(
            try harness.queueStore.item(forJobID: JobID(rawValue: jobID)))
        #expect(item.state == .failed)

        // ListJobConflicts carries the target, the token, and the sizes.
        let listed = try await client.listJobConflicts(jobID, bearer: bearer)
        #expect(listed.conflicts.count == 1)
        let listedConflict = listed.conflicts[0]
        #expect(listedConflict.target.page.value == pageID.rawValue)
        #expect(listedConflict.proposedBytes == UInt64(Data("proposed text".utf8).count))
        #expect(listedConflict.hasCurrent)
        let revision = listedConflict.revision
        // The wire token is the ledger token's hex decoded to bytes; the
        // resolve path re-hexes the echo, so the round trip agrees.
        #expect(WikiApiJobOperations.hexStringDigest(revision) == conflict.revision)

        // Reading the proposed text through ReadContent with the token works.
        let text = try await client.readConflictText(
            jobID: jobID, pageID: pageID.rawValue, revision: revision, bearer: bearer)
        #expect(String(decoding: text.data, as: UTF8.self) == "proposed text")

        // The WRONG token fails REASON_CONFLICT_CHANGED and changes nothing.
        do {
            _ = try await client.resolveJobConflict(
                jobID: jobID, pageID: pageID.rawValue, revision: Data("stale".utf8),
                keepCurrent: true, bearer: bearer)
            Issue.record("a stale token must fail")
        } catch {
            _ = try Self.requireDetail(
                error, code: .failedPrecondition, reason: .conflictChanged)
        }
        let unchanged = try await client.getJob(jobID, bearer: bearer)
        #expect(unchanged.job.state == .awaitingInput)

        // The RIGHT token resolves: the job leaves AWAITING_INPUT, the
        // receipt is durable, and an identical replay returns the current
        // job (SUCCEEDED) without an error.
        let resolved = try await client.resolveJobConflict(
            jobID: jobID, pageID: pageID.rawValue, revision: revision,
            keepCurrent: true, bearer: bearer)
        #expect(resolved.job.state == .succeeded)
        #expect(resolved.job.permittedActions.isEmpty)
        let receipts = try harness.queueStore.resolutionReceipts(
            jobID: JobID(rawValue: jobID))
        #expect(receipts.count == 1)
        let replay = try await client.resolveJobConflict(
            jobID: jobID, pageID: pageID.rawValue, revision: revision,
            keepCurrent: true, bearer: bearer)
        #expect(replay.job.state == .succeeded)

        // The KeepCurrent arm drove the WITHDRAW seam — the proposal is
        // dropped, so the republish never touches that target and commits
        // no version for it — and nothing drove the body-writing resolve.
        let seams = harness.conflictSeams.all
        #expect(seams.count == 1)
        #expect(seams[0].withdrew)
        #expect(seams[0].pageID == pageID.rawValue)
        #expect(seams[0].body == nil)

        // The same revision with a DIFFERENT choice is REASON_INVALID_REQUEST.
        do {
            _ = try await client.resolveJobConflict(
                jobID: jobID, pageID: pageID.rawValue, revision: revision,
                keepCurrent: false, bearer: bearer)
            Issue.record("a different choice under the same revision must fail")
        } catch {
            _ = try Self.requireDetail(error, code: .invalidArgument, reason: .invalidRequest)
        }
    }

    @Test("ResolveJobConflict outside AWAITING_INPUT is REASON_ACTION_NOT_PERMITTED")
    func resolveOutsideAwaitingInputRefused() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-resolve-state")

        let submitted = try await client.submitInline(
            submissionID: "01JSUBMISSION00000000000031",
            data: Self.inlineBytes, bearer: bearer)
        let jobID = submitted.job.jobID.value

        do {
            _ = try await client.resolveJobConflict(
                jobID: jobID, pageID: ULID.generate(), revision: Data("any".utf8),
                keepCurrent: true, bearer: bearer)
            Issue.record("resolving a queued job must fail")
        } catch {
            let detail = try Self.requireDetail(
                error, code: .failedPrecondition, reason: .actionNotPermitted)
            guard case .notPermitted(let context) = detail.context else {
                Issue.record("the detail must carry not_permitted")
                return
            }
            #expect(context.state == .queued)
        }
    }

    // MARK: - ListJobChanges

    @Test("ListJobChanges serves the recorded publication commits")
    func listJobChangesServesPublication() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-changes")

        let submitted = try await client.submitInline(
            submissionID: "01JSUBMISSION00000000000032",
            data: Self.inlineBytes, bearer: bearer)
        let jobID = JobID(rawValue: submitted.job.jobID.value)
        let pageA = PageID(rawValue: ULID.generate())
        let pageB = PageID(rawValue: ULID.generate())

        // A job with NO publication row: an empty list, no cursor.
        let empty = try await client.listJobChanges(jobID.rawValue, bearer: bearer)
        #expect(empty.changes.isEmpty)
        #expect(!empty.hasNextPageCursor)

        // Record a publication: pages by PageId ascending, then the index.
        try harness.queueStore.recordJobPublication(
            jobID: jobID, changes: [
                .index(version: 7),
                .page(pageID: pageB, versionID: nil),
                .page(pageID: pageA, versionID: nil),
            ])
        let page = try await client.listJobChanges(jobID.rawValue, bearer: bearer)
        #expect(page.changes.count == 3)
        for (row, expected) in [(0, pageA), (1, pageB)] {
            guard case .page(let committed) = page.changes[row].target else {
                Issue.record("row \(row) must name a page target")
                continue
            }
            #expect(committed.value == expected.rawValue)
        }
        #expect(page.changes[2].indexContent.wikiIndexVersion.version == 7)

        // Paging: one publication ROW per page (a row is one publication's
        // whole committed set), then the final short page.
        try harness.queueStore.recordJobPublication(
            jobID: jobID, changes: [.page(pageID: pageB, versionID: nil)])
        let firstPage = try await client.listJobChanges(
            jobID.rawValue, pageSize: 1, bearer: bearer)
        #expect(firstPage.changes.count == 3)
        #expect(firstPage.hasNextPageCursor)
        let secondPage = try await client.listJobChanges(
            jobID.rawValue, pageSize: 1, cursor: firstPage.nextPageCursor, bearer: bearer)
        #expect(secondPage.changes.count == 1)
        #expect(!secondPage.hasNextPageCursor)

        // A garbage cursor fails REASON_INVALID_REQUEST (same rule as
        // ListJobs).
        do {
            _ = try await client.listJobChanges(
                jobID.rawValue, cursor: "garbage", bearer: bearer)
            Issue.record("a garbage changes cursor must fail")
        } catch {
            _ = try Self.requireDetail(error, code: .invalidArgument, reason: .invalidRequest)
        }
    }

    // MARK: - Review fixes: post-open window, concurrent resolve, retry intent

    @Test("An event published inside the provider's post-open window reaches a no-cursor subscriber")
    func eventInPostOpenWindowIsDelivered() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-watch-window")

        let submitted = try await client.submitInline(
            submissionID: "01JSUBMISSION00000000000023",
            data: Self.inlineBytes, bearer: bearer)
        let jobID = JobID(rawValue: submitted.job.jobID.value)

        // Publish INSIDE the provider's post-open window: the hook fires
        // after the stream registered but before the reader seeded its
        // cursor — the exact interleaving a second position read would drop
        // (the gap-free violation the review called out).
        harness.jobEventHub.setPostRegistrationHook { [hub = harness.jobEventHub] in
            hub.append(
                wikiID: WikiApiJobSocketTests.fixtureWikiID,
                jobID: jobID.rawValue, revision: 42)
        }
        defer { harness.jobEventHub.setPostRegistrationHook(nil) }

        let events = try await client.watchEvents(
            resumeCursor: nil, count: 1, bearer: bearer)
        #expect(events.first?.jobID.value == jobID.rawValue)
        #expect(events.first?.revision == 42)
    }

    @Test("Two concurrent resolutions of one conflict: one commits, one is refused")
    func concurrentResolutionsSerializeThroughDecisionGate() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-resolve-race")

        let submitted = try await client.submitInline(
            submissionID: "01JSUBMISSION00000000000033",
            data: Self.inlineBytes, bearer: bearer)
        let jobID = submitted.job.jobID.value
        let pageID = PageID(rawValue: ULID.generate())
        let conflict = try Self.driveToAwaitingInput(
            harness, jobID: jobID, pageID: pageID)
        // The wire token: the ledger token's hex decoded to bytes, exactly
        // what ListJobConflicts serves.
        let revision = WikiApiServiceProvider.revisionBytes(conflict.revision)

        // Two DIFFERENT arms under the SAME revision, racing: the decision
        // gate serializes them, so exactly one commits; the loser finds the
        // winner's receipt with a different choice digest and is refused
        // (REASON_INVALID_REQUEST) without committing anything.
        let outcomes = await withTaskGroup(of: String.self) { group -> [String] in
            group.addTask {
                do {
                    _ = try await client.resolveJobConflict(
                        jobID: jobID, pageID: pageID.rawValue, revision: revision,
                        keepCurrent: true, bearer: bearer)
                    return "committed"
                } catch {
                    return "refused(\(error))"
                }
            }
            group.addTask {
                do {
                    _ = try await client.resolveJobConflict(
                        jobID: jobID, pageID: pageID.rawValue, revision: revision,
                        keepCurrent: false, bearer: bearer)
                    return "committed"
                } catch {
                    return "refused(\(error))"
                }
            }
            var collected: [String] = []
            for await outcome in group { collected.append(outcome) }
            return collected
        }
        #expect(outcomes.filter { $0 == "committed" }.count == 1,
                "outcomes: \(outcomes)")
        #expect(outcomes.filter { $0.hasPrefix("refused") }.count == 1,
                "outcomes: \(outcomes)")

        // Exactly ONE receipt, the conflict resolved once, and the job
        // settled past AWAITING_INPUT.
        let receipts = try harness.queueStore.resolutionReceipts(
            jobID: JobID(rawValue: jobID))
        #expect(receipts.count == 1)
        #expect(try harness.queueStore.unresolvedJobConflict(
            jobID: JobID(rawValue: jobID), targetPageID: pageID) == nil)
        let job = try await client.getJob(jobID, bearer: bearer)
        #expect(job.job.state == .succeeded)
    }

    @Test("RetryJob preserves a convert intent and replays idempotently")
    func retryConvertIntentJob() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try JobClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "job-retry-convert")

        // submitInline is a CONVERT submission; drive it to FAILED and
        // retry. The retry receipt's digest derives from the ORIGINAL
        // job's recorded intent (convert), not a hardcoded ingest.
        let submitted = try await client.submitInline(
            submissionID: "01JSUBMISSION00000000000034",
            data: Self.inlineBytes, bearer: bearer)
        let jobID = submitted.job.jobID.value
        #expect(submitted.job.state == .queued)
        let item = try #require(try harness.queueStore.item(forJobID: JobID(rawValue: jobID)))
        try harness.queueStore.markRunning(
            id: item.id, providerID: ProviderID(rawValue: "fixture-engine"))
        try harness.queueStore.markFailed(id: item.id, error: "engine failure")

        let retried = try await client.retryJob(
            jobID, submissionID: "01JSUBMISSION00000000000035", bearer: bearer)
        #expect(retried.job.jobID.value != jobID)
        #expect(retried.job.retryOf.originalJobID.value == jobID)
        let retryJob = try #require(
            try harness.queueStore.job(for: JobID(rawValue: retried.job.jobID.value)))
        #expect(retryJob.intent == .convert)
        let replay = try await client.retryJob(
            jobID, submissionID: "01JSUBMISSION00000000000035", bearer: bearer)
        #expect(replay.job.jobID.value == retried.job.jobID.value)
    }
}
#endif
