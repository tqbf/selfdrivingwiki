#if os(macOS)
import CryptoKit
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import Testing
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiAPIContract
import WikiAPIGRPC
import WikiFSCore
import WikiFSTypes
@testable import wikid

/// The `wiki.api.v1` upload-path conformance scenarios (contract
/// plans/application-protocol-v1.md § Conformance scenarios, units 2, 19,
/// 20, 21, 23, 54, 55), driven through the daemon's REAL listener, jobs
/// adapter, QueueStore, and upload sessions on a live Unix socket — the
/// same mount `WikiApiJobSocketTests` uses, with a controllable clock so
/// upload expiry is deterministic instead of slept.
@Suite("WikiApi conformance uploads", .serialized, .timeLimit(.minutes(6)))
struct WikiApiConformanceUploadTests {

    // MARK: - Fixture

    static let fixtureWikiID = "01HZY4WXQ8PJ7RKP3GV9X8QW2T"
    static let fixtureCaller = "fixture-user"

    /// A controllable clock so the expiry tests do not sleep: the upload
    /// sessions read time through this closure.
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

    // MARK: - Harness

    private struct Harness {
        let container: URL
        let listener: DaemonGRPCListener
        let store: DaemonSessionStore
        let queueStore: QueueStore
        let clock: TestClock

        static func make() async throws -> Harness {
            let suffix = String(format: "%08llx", UInt64.random(in: 0 ..< UInt64.max))
            let base = URL(fileURLWithPath: "/tmp/wg-wikiapi-conf-upload-\(suffix)", isDirectory: true)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let store = DaemonSessionStore()
            let hub = DaemonRegistryEventHub()
            let queueStore = try QueueStore(
                databaseURL: base.appendingPathComponent("queue.sqlite", isDirectory: false))
            let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
            let uploadSessions = WikiApiUploadSessions(clock: { clock.date })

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
                createSource: { _, _ in
                    // An inline/upload submission becomes a stored source.
                    SourceID(rawValue: ULID.generate())
                },
                resolveWorkspaceConflict: { _, _, _, _, _ in
                    // The fixture's resolve: the decision commits in the
                    // ledger; no real workspace stands behind this harness.
                },
                withdrawConflict: { _, _, _, _ in
                    // The fixture's KeepCurrent arm: the proposal is
                    // withdrawn.
                },
                retryMerge: { _, _, _ in
                    // The fixture's republish: no pages merge; the job still
                    // leaves AWAITING_INPUT and settles SUCCEEDED. An empty
                    // commit set is the contract's clean zero-page
                    // publication.
                    WorkspaceMergeOutcome(pageCommits: [], indexVersion: nil)
                })

            let provider = AppDaemonServiceProvider(
                store: store, hub: hub,
                handlers: .init(listWikis: { AppDaemonListWikisReply() }))
            let wikiAPI = WikiApiServiceProvider(
                authorizer: WikiApiAuthorizer(
                    store: store,
                    localLogin: { WikiApiConformanceUploadTests.fixtureCaller }),
                principal: { caller in
                    WikiApiServiceProvider.Principal(login: caller.login)
                },
                reads: .init(),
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
            return Harness(
                container: base, listener: listener, store: store,
                queueStore: queueStore, clock: clock)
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

    /// A raw WikiApi client over the socket: the upload round trip, the
    /// submission RPCs, and the conflict operations the units drive.
    private final class ConformanceClient: @unchecked Sendable {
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

        private static func authorization(_ bearerHex: String) -> GRPCCore.Metadata {
            var metadata = GRPCCore.Metadata()
            metadata.addString("Bearer \(bearerHex)", forKey: "authorization")
            return metadata
        }

        // MARK: Upload RPCs

        func begin(
            uploadRequestID: String, totalBytes: UInt64, bearer: String,
            displayName: String = "fixture.pdf", mediaType: String = "application/pdf"
        ) async throws -> WikiAPIBeginUploadReply {
            try await stub.beginUpload(
                request: ClientRequest(
                    message: WikiAPIBeginUploadRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiConformanceUploadTests.fixtureWikiID }
                        $0.uploadRequestID = uploadRequestID
                        $0.displayName = displayName
                        $0.mediaType = mediaType
                        $0.totalBytes = totalBytes
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func write(
            uploadID: String, offset: UInt64, data: Data, bearer: String
        ) async throws -> WikiAPIWriteUploadReply {
            try await stub.writeUpload(
                request: ClientRequest(
                    message: WikiAPIWriteUploadRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiConformanceUploadTests.fixtureWikiID }
                        $0.uploadID = .with { $0.value = uploadID }
                        $0.offset = offset
                        $0.data = data
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func finish(
            uploadID: String, sha256: Data, bearer: String
        ) async throws -> WikiAPIFinishUploadReply {
            try await stub.finishUpload(
                request: ClientRequest(
                    message: WikiAPIFinishUploadRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiConformanceUploadTests.fixtureWikiID }
                        $0.uploadID = .with { $0.value = uploadID }
                        $0.sha256 = sha256
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        /// Begin → write → finish in one step: a sealed upload with the
        /// bytes verified against their SHA-256, ready for submissions and
        /// resolution bodies.
        func stageSealedUpload(
            _ bytes: Data, uploadRequestID: String, bearer: String
        ) async throws -> (uploadID: String, sha256: Data) {
            let begin = try await self.begin(
                uploadRequestID: uploadRequestID, totalBytes: UInt64(bytes.count), bearer: bearer)
            _ = try await write(
                uploadID: begin.uploadID.value, offset: 0, data: bytes, bearer: bearer)
            let digest = Data(SHA256.hash(data: bytes))
            _ = try await finish(
                uploadID: begin.uploadID.value, sha256: digest, bearer: bearer)
            return (begin.uploadID.value, digest)
        }

        // MARK: Submissions

        func submitUpload(
            submissionID: String, uploadID: String, sha256: Data, bearer: String
        ) async throws -> WikiAPISubmitJobReply {
            try await stub.submitJob(
                request: ClientRequest(
                    message: WikiAPISubmitJobRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiConformanceUploadTests.fixtureWikiID }
                        $0.submissionID = .with { $0.value = submissionID }
                        $0.upload = .with {
                            $0.uploadID = .with { $0.value = uploadID }
                            $0.sha256 = sha256
                        }
                        $0.convert = .init()
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func submitInline(
            submissionID: String, data: Data, bearer: String
        ) async throws -> WikiAPISubmitJobReply {
            try await stub.submitJob(
                request: ClientRequest(
                    message: WikiAPISubmitJobRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiConformanceUploadTests.fixtureWikiID }
                        $0.submissionID = .with { $0.value = submissionID }
                        $0.inline = .with {
                            $0.displayName = "inline.md"
                            $0.mediaType = "text/markdown"
                            $0.data = data
                        }
                        $0.convert = .init()
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        // MARK: Jobs and conflicts

        func getJob(_ jobID: String, bearer: String) async throws -> WikiAPIGetJobReply {
            try await stub.getJob(
                request: ClientRequest(
                    message: WikiAPIGetJobRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiConformanceUploadTests.fixtureWikiID }
                        $0.jobID = .with { $0.value = jobID }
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
                        $0.wikiID = .with { $0.value = WikiApiConformanceUploadTests.fixtureWikiID }
                        $0.jobID = .with { $0.value = jobID }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func resolveWithUploadedBody(
            jobID: String, pageID: String, revision: Data,
            uploadID: String, sha256: Data, bearer: String
        ) async throws -> WikiAPIResolveJobConflictReply {
            try await stub.resolveJobConflict(
                request: ClientRequest(
                    message: WikiAPIResolveJobConflictRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiConformanceUploadTests.fixtureWikiID }
                        $0.jobID = .with { $0.value = jobID }
                        $0.target = .with { $0.page = .with { $0.value = pageID } }
                        $0.revision = revision
                        $0.mergedBody = .with {
                            $0.upload = .with {
                                $0.uploadID = .with { $0.value = uploadID }
                                $0.sha256 = sha256
                            }
                        }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func resolveWithInlineBody(
            jobID: String, pageID: String, revision: Data, body: String, bearer: String
        ) async throws -> WikiAPIResolveJobConflictReply {
            try await stub.resolveJobConflict(
                request: ClientRequest(
                    message: WikiAPIResolveJobConflictRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiConformanceUploadTests.fixtureWikiID }
                        $0.jobID = .with { $0.value = jobID }
                        $0.target = .with { $0.page = .with { $0.value = pageID } }
                        $0.revision = revision
                        $0.mergedBody = .with { $0.inline = Data(body.utf8) }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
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
        #expect(detail.version == 1, sourceLocation: sourceLocation)
        return detail
    }

    // MARK: - Conflict fixture

    /// Drive a submitted job into the conflict state the ingestion hook
    /// produces: conflicts recorded on the ledger for every page, the job
    /// AWAITING_INPUT, the queue item failed (the mirror must NOT downgrade
    /// the job).
    private static func driveToAwaitingInput(
        _ harness: Harness, jobID: String, pageIDs: [PageID]
    ) throws {
        let typedJobID = JobID(rawValue: jobID)
        let item = try #require(try harness.queueStore.item(forJobID: typedJobID))
        try harness.queueStore.markRunning(
            id: item.id, providerID: ProviderID(rawValue: "fixture-engine"))
        _ = try harness.queueStore.recordJobConflicts(
            jobID: typedJobID,
            workspaceID: WorkspaceID(rawValue: "01HWORKSPACE0000000000"),
            conflicts: pageIDs.map { pageID in
                .init(
                    targetPageID: pageID, title: "Fixture Page",
                    baseText: "base text", currentText: "current text",
                    proposedText: "proposed text")
            })
        _ = try harness.queueStore.setJobState(typedJobID, to: .awaitingInput)
        try harness.queueStore.markFailed(id: item.id, error: "conflicts")
    }

    /// The listed conflicts of one job keyed by page id, so each target
    /// resolves with the token the client actually reviewed.
    private static func revisionsByPage(
        _ reply: WikiAPIListJobConflictsReply
    ) throws -> [String: Data] {
        var tokens: [String: Data] = [:]
        for conflict in reply.conflicts {
            guard case .page(let page) = conflict.target.target else { continue }
            tokens[page.value] = conflict.revision
        }
        return tokens
    }

    // MARK: - U2

    @Test("U2 a differing chunk replay fails UPLOAD_OFFSET_MISMATCH and the stored bytes stay unchanged")
    func differingReplayChangesNothing() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try ConformanceClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "conformance-u2")

        let bytes = Data("0123456789abcdef".utf8)
        let beginReply = try await client.begin(
            uploadRequestID: "u2-req", totalBytes: UInt64(bytes.count), bearer: bearer)
        let uploadID = beginReply.uploadID.value
        let head = bytes.subdata(in: 0 ..< 8)
        _ = try await client.write(uploadID: uploadID, offset: 0, data: head, bearer: bearer)

        // The replay whose bytes differ from the stored bytes fails
        // UPLOAD_OFFSET_MISMATCH naming the committed offset.
        do {
            _ = try await client.write(
                uploadID: uploadID, offset: 0,
                data: Data(repeating: 0x58, count: head.count), bearer: bearer)
            Issue.record("a differing replay must fail")
        } catch {
            let detail = try Self.requireDetail(
                error, code: .failedPrecondition, reason: .uploadOffsetMismatch)
            guard case .uploadOffset(let context) = detail.context else {
                Issue.record("the detail must carry upload_offset, got \(detail.context)")
                return
            }
            #expect(context.committedOffset == UInt64(head.count))
        }

        // Nothing changes: the status read still reports the old committed
        // offset …
        let status = try await client.write(
            uploadID: uploadID, offset: 999, data: Data(), bearer: bearer)
        #expect(status.committedOffset == UInt64(head.count))

        // … and the stored bytes are the original ones: the tail write
        // completes the content and FinishUpload's digest verification — a
        // re-read of every stored byte — succeeds only over the unmutated
        // prefix. Had the differing replay overwritten bytes, this finish
        // would fail REASON_UPLOAD_DIGEST_MISMATCH.
        let tail = bytes.subdata(in: 8 ..< bytes.count)
        let written = try await client.write(
            uploadID: uploadID, offset: UInt64(head.count), data: tail, bearer: bearer)
        #expect(written.committedOffset == UInt64(bytes.count))
        let sealed = try await client.finish(
            uploadID: uploadID, sha256: Data(SHA256.hash(data: bytes)), bearer: bearer)
        #expect(sealed.totalBytes == UInt64(bytes.count))
        #expect(sealed.sha256 == Data(SHA256.hash(data: bytes)))
    }

    // MARK: - U19

    @Test("U19 replaying a submission after its upload expired returns the original job")
    func expiredUploadReplayReturnsOriginalJob() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try ConformanceClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "conformance-u19")

        let bytes = Data("Uploaded content for a submission that will be replayed late.".utf8)
        let staged = try await client.stageSealedUpload(
            bytes, uploadRequestID: "u19-req", bearer: bearer)
        let submissionID = "01JSUBMISSIONU190000000000001"
        let accepted = try await client.submitUpload(
            submissionID: submissionID, uploadID: staged.uploadID,
            sha256: staged.sha256, bearer: bearer)
        #expect(accepted.job.state == .queued)

        // The sealed upload expires while the job already owns its input.
        harness.clock.advance(by: WikiApiUploadSessions.sealedTTL + 1)

        // The identical command under the same key replays: the recorded
        // command is compared BEFORE any upload check, so the expired
        // upload does not block the replay — the original job comes back.
        let replay = try await client.submitUpload(
            submissionID: submissionID, uploadID: staged.uploadID,
            sha256: staged.sha256, bearer: bearer)
        #expect(replay.job.jobID.value == accepted.job.jobID.value)

        // No second job was created for the replay.
        #expect(try harness.queueStore.jobs(
            wikiID: WikiID(rawValue: WikiApiConformanceUploadTests.fixtureWikiID)).count == 1)
    }

    // MARK: - U20

    @Test("U20 resending the same sealed upload under a new submission ID before expiry creates a new job")
    func sameUploadUnderNewSubmissionIDCreatesNewJob() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try ConformanceClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "conformance-u20")

        let bytes = Data("One sealed upload, two submission IDs, before expiry.".utf8)
        let staged = try await client.stageSealedUpload(
            bytes, uploadRequestID: "u20-req", bearer: bearer)

        let first = try await client.submitUpload(
            submissionID: "01JSUBMISSIONU200000000000001",
            uploadID: staged.uploadID, sha256: staged.sha256, bearer: bearer)
        #expect(first.job.state == .queued)

        // A sealed upload stays usable by other submission IDs until its
        // expiry: the second submission reads the same sealed bytes and is
        // a NEW job (a new caller/wiki/submission key).
        let second = try await client.submitUpload(
            submissionID: "01JSUBMISSIONU200000000000002",
            uploadID: staged.uploadID, sha256: staged.sha256, bearer: bearer)
        #expect(second.job.state == .queued)
        #expect(second.job.jobID.value != first.job.jobID.value)

        #expect(try harness.queueStore.jobs(
            wikiID: WikiID(rawValue: WikiApiConformanceUploadTests.fixtureWikiID)).count == 2)
    }

    // MARK: - U21

    @Test("U21 resending an expired upload under a new ID fails UPLOAD_EXPIRED and under the original ID returns the original job")
    func expiredUploadUnderNewAndOriginalSubmissionID() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try ConformanceClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "conformance-u21")

        let bytes = Data("An upload that expires before the resend.".utf8)
        let staged = try await client.stageSealedUpload(
            bytes, uploadRequestID: "u21-req", bearer: bearer)
        let originalID = "01JSUBMISSIONU210000000000001"
        let accepted = try await client.submitUpload(
            submissionID: originalID, uploadID: staged.uploadID,
            sha256: staged.sha256, bearer: bearer)
        harness.clock.advance(by: WikiApiUploadSessions.sealedTTL + 1)

        // Under a NEW submission key there is no recorded receipt, so the
        // server checks the upload: expired, whatever digest the request
        // carries.
        do {
            _ = try await client.submitUpload(
                submissionID: "01JSUBMISSIONU210000000000002",
                uploadID: staged.uploadID, sha256: staged.sha256, bearer: bearer)
            Issue.record("an expired upload under a new submission ID must fail")
        } catch {
            _ = try Self.requireDetail(
                error, code: .failedPrecondition, reason: .uploadExpired)
        }

        // Under the ORIGINAL key the recorded command replays first: the
        // original job, no upload check, no second job.
        let replay = try await client.submitUpload(
            submissionID: originalID, uploadID: staged.uploadID,
            sha256: staged.sha256, bearer: bearer)
        #expect(replay.job.jobID.value == accepted.job.jobID.value)
        #expect(try harness.queueStore.jobs(
            wikiID: WikiID(rawValue: WikiApiConformanceUploadTests.fixtureWikiID)).count == 1)
    }

    // MARK: - U23

    @Test("U23 beginning an upload again with the same request ID after it expired creates a new upload")
    func beginWithSameRequestIDAfterExpiryCreatesNewUpload() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try ConformanceClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "conformance-u23")

        let first = try await client.begin(
            uploadRequestID: "u23-req", totalBytes: 10, bearer: bearer)
        harness.clock.advance(by: WikiApiUploadSessions.uploadIdleExpiry + 1)

        // The same upload_request_id and metadata after expiry does not
        // answer the expired record: it mints a NEW upload with a fresh
        // idle window from the advanced clock.
        let renewed = try await client.begin(
            uploadRequestID: "u23-req", totalBytes: 10, bearer: bearer)
        #expect(renewed.uploadID.value != first.uploadID.value)
        #expect(
            renewed.expiresAt.seconds > first.expiresAt.seconds,
            "the renewed upload's expiry must be the fresh idle window: got \(renewed.expiresAt.seconds) vs \(first.expiresAt.seconds)")

        // The new upload is usable: a write at offset 0 appends.
        let written = try await client.write(
            uploadID: renewed.uploadID.value, offset: 0,
            data: Data("x".utf8), bearer: bearer)
        #expect(written.committedOffset == 1)
    }

    // MARK: - U54

    @Test("U54 one sealed upload backs one resolution: the second target fails UPLOAD_NOT_FOUND and commits nothing")
    func oneSealedUploadBacksOneResolution() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try ConformanceClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "conformance-u54")

        let submitted = try await client.submitInline(
            submissionID: "01JSUBMISSIONU540000000000001",
            data: Data("Two-target conflict fixture.".utf8), bearer: bearer)
        let jobID = submitted.job.jobID.value
        let pageA = PageID(rawValue: ULID.generate())
        let pageB = PageID(rawValue: ULID.generate())
        try Self.driveToAwaitingInput(harness, jobID: jobID, pageIDs: [pageA, pageB])

        // The client stages ONE sealed upload and reviews both tokens.
        let body = Data("merged by the one sealed upload".utf8)
        let staged = try await client.stageSealedUpload(
            body, uploadRequestID: "u54-req", bearer: bearer)
        let tokens = try Self.revisionsByPage(
            await client.listJobConflicts(jobID, bearer: bearer))
        let revisionA = try #require(tokens[pageA.rawValue])
        let revisionB = try #require(tokens[pageB.rawValue])

        // Resolution 1 (target A, the upload, its current token) commits.
        // B is still outstanding, so the job stays AWAITING_INPUT.
        let first = try await client.resolveWithUploadedBody(
            jobID: jobID, pageID: pageA.rawValue, revision: revisionA,
            uploadID: staged.uploadID, sha256: staged.sha256, bearer: bearer)
        #expect(first.job.state == .awaitingInput)

        // Resolution 2 (target B) reuses the SAME sealed upload under its
        // still-current token. One sealed upload backs exactly one
        // resolution: the upload no longer exists, and the loser is
        // REASON_UPLOAD_NOT_FOUND.
        do {
            _ = try await client.resolveWithUploadedBody(
                jobID: jobID, pageID: pageB.rawValue, revision: revisionB,
                uploadID: staged.uploadID, sha256: staged.sha256, bearer: bearer)
            Issue.record("a consumed upload must fail the second resolution")
        } catch {
            _ = try Self.requireDetail(error, code: .notFound, reason: .uploadNotFound)
        }

        // The loser committed nothing: B is still unresolved under the same
        // token, the job is still AWAITING_INPUT, and exactly one
        // resolution receipt (target A's) exists.
        let stillOpen = try await client.listJobConflicts(jobID, bearer: bearer)
        try #require(stillOpen.conflicts.count == 1)
        #expect(stillOpen.conflicts[0].target.page.value == pageB.rawValue)
        #expect(stillOpen.conflicts[0].revision == revisionB)
        let job = try await client.getJob(jobID, bearer: bearer)
        #expect(job.job.state == .awaitingInput)
        #expect(try harness.queueStore.resolutionReceipts(jobID: JobID(rawValue: jobID)).count == 1)

        // The still-current token resolves B (inline body): proof the failed
        // resolution changed nothing, and the job completes through the
        // fixture republish.
        let done = try await client.resolveWithInlineBody(
            jobID: jobID, pageID: pageB.rawValue, revision: revisionB,
            body: "merged inline for b", bearer: bearer)
        #expect(done.job.state == .succeeded)
    }

    // MARK: - U55

    @Test("U55 an upload that expires between staging and commit fails UPLOAD_EXPIRED and commits nothing")
    func uploadExpiredBetweenStagingAndCommitCommitsNothing() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try ConformanceClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "conformance-u55")

        let submitted = try await client.submitInline(
            submissionID: "01JSUBMISSIONU550000000000001",
            data: Data("Expiry-window conflict fixture.".utf8), bearer: bearer)
        let jobID = submitted.job.jobID.value
        let pageID = PageID(rawValue: ULID.generate())
        try Self.driveToAwaitingInput(harness, jobID: jobID, pageIDs: [pageID])

        // The client stages the sealed upload, reviews the token, and only
        // then the upload expires — the job and its token are still valid.
        let body = Data("a body whose upload expires before the commit".utf8)
        let staged = try await client.stageSealedUpload(
            body, uploadRequestID: "u55-req", bearer: bearer)
        let tokens = try Self.revisionsByPage(
            await client.listJobConflicts(jobID, bearer: bearer))
        let revision = try #require(tokens[pageID.rawValue])
        harness.clock.advance(by: WikiApiUploadSessions.sealedTTL + 1)

        do {
            _ = try await client.resolveWithUploadedBody(
                jobID: jobID, pageID: pageID.rawValue, revision: revision,
                uploadID: staged.uploadID, sha256: staged.sha256, bearer: bearer)
            Issue.record("an expired upload must fail the resolution")
        } catch {
            _ = try Self.requireDetail(
                error, code: .failedPrecondition, reason: .uploadExpired)
        }

        // Nothing is committed: the conflict is still unresolved under the
        // same token, the job is still AWAITING_INPUT, and no resolution
        // receipt exists.
        let stillOpen = try await client.listJobConflicts(jobID, bearer: bearer)
        try #require(stillOpen.conflicts.count == 1)
        #expect(stillOpen.conflicts[0].revision == revision)
        let job = try await client.getJob(jobID, bearer: bearer)
        #expect(job.job.state == .awaitingInput)
        #expect(try harness.queueStore.resolutionReceipts(jobID: JobID(rawValue: jobID)).isEmpty)
        #expect(try harness.queueStore.jobConflicts(
            jobID: JobID(rawValue: jobID), status: .unresolved).count == 1)
    }
}
#endif
