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

/// The `wiki.api.v1` upload operations served on the daemon's Unix socket
/// (plans/single-application-api.md Phase 2, contract § Uploads): the
/// begin → write → finish round trip, offset writes with replay, the chunk
/// bound, the finish-time digest, and the typed failure set — every failure
/// carrying exactly one `wiki.api.v1.ErrorDetail` (D6).
@Suite("WikiApi socket uploads", .serialized, .timeLimit(.minutes(4)))
struct WikiApiUploadSocketTests {

    // MARK: - Fixture

    static let fixtureWikiID = "01HZY4WXQ8PJ7RKP3GV9X8QW2T"
    static let fixtureCaller = "fixture-user"

    /// The upload bytes and their verified digest, shared by the tests.
    static let uploadBytes = Data("Upload fixture bytes, written in two chunks.".utf8)
    static var uploadDigest: Data {
        Data(SHA256.hash(data: uploadBytes))
    }

    /// A controllable clock so the expiry tests do not sleep: the sessions
    /// store reads time through this closure.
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
        let sessions: WikiApiUploadSessions
        let clock: TestClock

        static func make() async throws -> Harness {
            let suffix = String(format: "%08llx", UInt64.random(in: 0 ..< UInt64.max))
            let base = URL(fileURLWithPath: "/tmp/wg-wikiapi-upload-\(suffix)", isDirectory: true)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let store = DaemonSessionStore()
            let hub = DaemonRegistryEventHub()
            let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
            let sessions = WikiApiUploadSessions(clock: { clock.date })
            let provider = AppDaemonServiceProvider(
                store: store, hub: hub,
                handlers: .init(listWikis: { AppDaemonListWikisReply() }))
            let wikiAPI = WikiApiServiceProvider(
                authorizer: SessionAuthorizer(store: store),
                principal: { _ in WikiApiServiceProvider.Principal(login: WikiApiUploadSocketTests.fixtureCaller) },
                reads: .init(),
                uploads: .sessions(sessions))
            let listener = try DaemonGRPCListener(
                containerDirectory: base,
                provider: provider,
                wikiAPIProvider: wikiAPI,
                onShutdown: { store.revokeAll(); hub.closeAll() })
            try listener.start()
            try await listener.waitUntilServing(timeout: .seconds(10))
            return Harness(
                container: base, listener: listener, store: store,
                sessions: sessions, clock: clock)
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

    /// A raw WikiApi client over the socket, upload operations only.
    private final class UploadClient {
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

        func capabilities(bearer: String) async throws -> WikiAPIGetCapabilitiesReply {
            try await stub.getCapabilities(
                request: ClientRequest(
                    message: WikiAPIGetCapabilitiesRequest(),
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func begin(
            uploadRequestID: String, totalBytes: UInt64,
            displayName: String = "fixture.pdf", mediaType: String = "application/pdf",
            bearer: String
        ) async throws -> WikiAPIBeginUploadReply {
            try await stub.beginUpload(
                request: ClientRequest(
                    message: WikiAPIBeginUploadRequest.with {
                        $0.wikiID = .with { $0.value = WikiApiUploadSocketTests.fixtureWikiID }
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
                        $0.wikiID = .with { $0.value = WikiApiUploadSocketTests.fixtureWikiID }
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
                        $0.wikiID = .with { $0.value = WikiApiUploadSocketTests.fixtureWikiID }
                        $0.uploadID = .with { $0.value = uploadID }
                        $0.sha256 = sha256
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

    /// Begin one upload and return its id.
    private static func beginUpload(
        _ client: UploadClient, bearer: String, totalBytes: UInt64,
        uploadRequestID: String = "req-1", sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> String {
        let reply = try await client.begin(
            uploadRequestID: uploadRequestID, totalBytes: totalBytes, bearer: bearer)
        #expect(reply.maxChunkBytes == WikiApiServiceProvider.maxChunkBytes,
                sourceLocation: sourceLocation)
        return reply.uploadID.value
    }

    // MARK: - The round trip

    @Test("Begin → write → finish seals the upload, and a repeat finish replays it")
    func uploadRoundTripSealsAndReplays() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try UploadClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "upload-rt")

        let uploadID = try await Self.beginUpload(
            client, bearer: bearer, totalBytes: UInt64(WikiApiUploadSocketTests.uploadBytes.count))
        #expect(!uploadID.isEmpty)

        // Two offset writes: the reply reports the committed prefix.
        let first = WikiApiUploadSocketTests.uploadBytes.subdata(in: 0 ..< 10)
        let second = WikiApiUploadSocketTests.uploadBytes.subdata(in: 10 ..< WikiApiUploadSocketTests.uploadBytes.count)
        let write1 = try await client.write(
            uploadID: uploadID, offset: 0, data: first, bearer: bearer)
        #expect(write1.committedOffset == UInt64(first.count))
        let write2 = try await client.write(
            uploadID: uploadID, offset: UInt64(first.count), data: second, bearer: bearer)
        #expect(write2.committedOffset == UInt64(WikiApiUploadSocketTests.uploadBytes.count))
        #expect(write2.totalBytes == UInt64(WikiApiUploadSocketTests.uploadBytes.count))

        // Finish verifies the digest and seals.
        let finish = try await client.finish(
            uploadID: uploadID, sha256: WikiApiUploadSocketTests.uploadDigest, bearer: bearer)
        #expect(finish.totalBytes == UInt64(WikiApiUploadSocketTests.uploadBytes.count))
        #expect(finish.sha256 == WikiApiUploadSocketTests.uploadDigest)
        #expect(finish.uploadID.value == uploadID)

        // A repeat finish with the same digest returns the same reply.
        let repeatFinish = try await client.finish(
            uploadID: uploadID, sha256: WikiApiUploadSocketTests.uploadDigest, bearer: bearer)
        #expect(repeatFinish.totalBytes == finish.totalBytes)
        #expect(repeatFinish.sha256 == finish.sha256)

        // After sealing, a non-empty write is REASON_INVALID_REQUEST, and
        // an empty write is still a status read.
        do {
            _ = try await client.write(
                uploadID: uploadID, offset: 0, data: Data("late".utf8), bearer: bearer)
            Issue.record("a write on a sealed upload must fail")
        } catch {
            _ = try Self.requireDetail(error, code: .invalidArgument, reason: .invalidRequest)
        }
        let status = try await client.write(
            uploadID: uploadID, offset: 999, data: Data(), bearer: bearer)
        #expect(status.committedOffset == UInt64(WikiApiUploadSocketTests.uploadBytes.count))
    }

    @Test("BeginUpload is idempotent per upload_request_id, metadata-sensitive")
    func beginUploadIdempotency() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try UploadClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "upload-idem")

        let first = try await client.begin(
            uploadRequestID: "same-request", totalBytes: 100, bearer: bearer)
        let repeatBegin = try await client.begin(
            uploadRequestID: "same-request", totalBytes: 100, bearer: bearer)
        #expect(repeatBegin.uploadID.value == first.uploadID.value)

        // Different metadata under the same id is REASON_INVALID_REQUEST.
        do {
            _ = try await client.begin(
                uploadRequestID: "same-request", totalBytes: 101, bearer: bearer)
            Issue.record("a metadata mismatch must fail")
        } catch {
            _ = try Self.requireDetail(error, code: .invalidArgument, reason: .invalidRequest)
        }

        // A different request id mints a different upload.
        let other = try await client.begin(
            uploadRequestID: "other-request", totalBytes: 100, bearer: bearer)
        #expect(other.uploadID.value != first.uploadID.value)

        // Above the declared upload bound is REASON_TOO_LARGE.
        do {
            _ = try await client.begin(
                uploadRequestID: "too-big",
                totalBytes: WikiApiServiceProvider.maxUploadBytes + 1, bearer: bearer)
            Issue.record("an oversize begin must fail")
        } catch {
            _ = try Self.requireDetail(error, code: .resourceExhausted, reason: .tooLarge)
        }
    }

    @Test("A write at the wrong offset fails UPLOAD_OFFSET_MISMATCH naming the committed offset")
    func wrongOffsetWriteFailsWithCommittedOffset() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try UploadClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "upload-offset")

        let uploadID = try await Self.beginUpload(client, bearer: bearer, totalBytes: 100)
        let chunk = Data(repeating: 0x41, count: 4)
        _ = try await client.write(uploadID: uploadID, offset: 0, data: chunk, bearer: bearer)

        // Beyond the committed prefix: FAILED_PRECONDITION with the
        // committed offset in the detail's upload_offset context.
        do {
            _ = try await client.write(
                uploadID: uploadID, offset: 10, data: chunk, bearer: bearer)
            Issue.record("a gap write must fail")
        } catch {
            let detail = try Self.requireDetail(
                error, code: .failedPrecondition, reason: .uploadOffsetMismatch)
            guard case .uploadOffset(let context) = detail.context else {
                Issue.record("the detail must carry upload_offset, got \(detail.context)")
                return
            }
            #expect(context.committedOffset == UInt64(chunk.count))
        }

        // A replay of the committed prefix succeeds and reports the current
        // committed offset.
        let replay = try await client.write(
            uploadID: uploadID, offset: 0, data: chunk, bearer: bearer)
        #expect(replay.committedOffset == UInt64(chunk.count))

        // A replay whose bytes differ from the stored bytes is a mismatch
        // naming the committed offset (unit 2's typed detail).
        do {
            _ = try await client.write(
                uploadID: uploadID, offset: 0,
                data: Data(repeating: 0x42, count: chunk.count), bearer: bearer)
            Issue.record("a differing replay must fail")
        } catch {
            let detail = try Self.requireDetail(
                error, code: .failedPrecondition, reason: .uploadOffsetMismatch)
            guard case .uploadOffset(let context) = detail.context else {
                Issue.record("the detail must carry upload_offset, got \(detail.context)")
                return
            }
            #expect(context.committedOffset == UInt64(chunk.count))
        }
    }

    @Test("A chunk above max_chunk_bytes fails RESOURCE_EXHAUSTED")
    func oversizeChunkFailsTooLarge() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try UploadClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "upload-big")

        let uploadID = try await Self.beginUpload(client, bearer: bearer, totalBytes: 100)
        let oversize = Data(count: Int(WikiApiServiceProvider.maxChunkBytes) + 1)
        do {
            _ = try await client.write(
                uploadID: uploadID, offset: 0, data: oversize, bearer: bearer)
            Issue.record("an oversize chunk must fail")
        } catch {
            _ = try Self.requireDetail(error, code: .resourceExhausted, reason: .tooLarge)
        }

        // A write that would pass total_bytes is UPLOAD_SIZE_MISMATCH.
        do {
            _ = try await client.write(
                uploadID: uploadID, offset: 0,
                data: Data(repeating: 0x41, count: 101), bearer: bearer)
            Issue.record("a write past total_bytes must fail")
        } catch {
            _ = try Self.requireDetail(
                error, code: .failedPrecondition, reason: .uploadSizeMismatch)
        }
    }

    @Test("A digest mismatch discards the upload")
    func digestMismatchDiscards() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try UploadClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "upload-digest")

        let bytes = Data("Some content that will hash differently.".utf8)
        let uploadID = try await Self.beginUpload(
            client, bearer: bearer, totalBytes: UInt64(bytes.count))
        _ = try await client.write(uploadID: uploadID, offset: 0, data: bytes, bearer: bearer)

        let wrongDigest = Data(SHA256.hash(data: Data("other".utf8)))
        do {
            _ = try await client.finish(
                uploadID: uploadID, sha256: wrongDigest, bearer: bearer)
            Issue.record("a digest mismatch must fail")
        } catch {
            _ = try Self.requireDetail(
                error, code: .failedPrecondition, reason: .uploadDigestMismatch)
        }

        // The contract: the server discards the upload on a mismatch — the
        // next write is upload not found.
        do {
            _ = try await client.write(
                uploadID: uploadID, offset: 0, data: Data("x".utf8), bearer: bearer)
            Issue.record("the discarded upload must be gone")
        } catch {
            _ = try Self.requireDetail(error, code: .notFound, reason: .uploadNotFound)
        }
    }

    @Test("An upload of another caller or wiki is not found; an expired upload is uploadExpired")
    func ownershipAndExpiryAreTyped() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try UploadClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "upload-own")

        // Unknown id: not found.
        do {
            _ = try await client.write(
                uploadID: "01JUNKNOWNUPLOAD0000000000", offset: 0,
                data: Data("x".utf8), bearer: bearer)
            Issue.record("an unknown upload must fail")
        } catch {
            _ = try Self.requireDetail(error, code: .notFound, reason: .uploadNotFound)
        }

        // Expiry: begin + write, then advance past the idle expiry.
        let uploadID = try await Self.beginUpload(client, bearer: bearer, totalBytes: 10)
        _ = try await client.write(
            uploadID: uploadID, offset: 0, data: Data("a".utf8), bearer: bearer)
        harness.clock.advance(by: WikiApiUploadSessions.uploadIdleExpiry + 1)
        do {
            _ = try await client.write(
                uploadID: uploadID, offset: 1, data: Data("b".utf8), bearer: bearer)
            Issue.record("an expired upload must fail")
        } catch {
            _ = try Self.requireDetail(error, code: .failedPrecondition, reason: .uploadExpired)
        }

        // After expiry the same upload_request_id mints a NEW upload.
        let renewed = try await client.begin(
            uploadRequestID: "req-expired-renew", totalBytes: 10, bearer: bearer)
        #expect(renewed.uploadID.value != uploadID)
    }

    @Test("GetCapabilities advertises the served upload bounds and intents")
    func capabilitiesAdvertiseUploadBounds() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try UploadClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "upload-caps")

        let reply = try await client.capabilities(bearer: bearer)
        #expect(reply.supportedIntents == WikiApiServiceProvider.supportedIntents)
        #expect(reply.maxInlineBytes == WikiApiServiceProvider.maxInlineBytes)
        #expect(reply.maxUploadBytes == WikiApiServiceProvider.maxUploadBytes)
        #expect(reply.maxChunkBytes == WikiApiServiceProvider.maxChunkBytes)
    }
}
#endif
