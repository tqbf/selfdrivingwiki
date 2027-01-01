#if os(macOS)
import Foundation
import GRPCCore
import GRPCProtobuf
import Network
import NIOHTTP1
import SwiftProtobuf
import Testing
import WikiAPIContract
import WikiDaemonGRPCContract
@testable import WikiDaemonGRPC

/// A test-client helper: fires the body at most once, from any state-handler
/// callback, so a continuation is never resumed twice.
// swiftlint:disable:next unchecked_sendable
private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func fire(_ body: () -> Void) {
        lock.lock()
        let shouldFire = !fired
        fired = true
        lock.unlock()
        if shouldFire { body() }
    }
}

/// A minimal raw HTTP/1.1 client for the gRPC-Web listener's tests: it speaks
/// the literal wire (hand-written request head, raw response head + body) so
/// the tests can assert the RAW response shapes — headers with or without
/// `grpc-status`, body trailer frames — exactly as the contract's U44/U46
/// raw-shape assertions require. NWConnection keeps every await non-blocking;
/// each receive races a timeout so a starved read fails fast instead of
/// hanging the cooperative pool.
// swiftlint:disable:next unchecked_sendable
private final class RawHTTPClient: @unchecked Sendable {

    struct Response: Sendable {
        let statusCode: Int
        /// Lowercased header names, last value wins.
        let headers: [String: String]
        let body: Data

        func header(_ name: String) -> String? {
            headers[name.lowercased()]
        }
    }

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "grpc-web-test-client")

    init(port: UInt16) {
        // Fixture ports always fit UInt16; the fallback never fires.
        let endpointPort = NWEndpoint.Port(rawValue: port) ?? NWEndpoint.Port(1)
        connection = NWConnection(
            host: NWEndpoint.Host("127.0.0.1"),
            port: endpointPort,
            using: .tcp)
    }

    func connect(timeout: Duration = .seconds(10)) async throws {
        try await withTimeout(timeout) {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                // The state handler fires for EVERY transition (and again
                // when the connection is later cancelled): resume at most
                // once.
                let once = OnceFlag()
                self.connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        once.fire { continuation.resume() }
                    case .failed(let error):
                        once.fire { continuation.resume(throwing: error) }
                    case .cancelled:
                        once.fire { continuation.resume(throwing: URLError(.cancelled)) }
                    default:
                        break
                    }
                }
                self.connection.start(queue: self.queue)
            }
        }
    }

    func close() {
        connection.cancel()
    }

    /// One gRPC-Web POST: hand-written head, then the body.
    func post(
        method: String,
        contentType: String,
        body: [UInt8],
        headers: [(String, String)] = [],
        timeout: Duration = .seconds(15)
    ) async throws -> Response {
        var head = "POST /wiki.api.v1.WikiApi/\(method) HTTP/1.1\r\n"
        head += "host: 127.0.0.1\r\n"
        head += "content-type: \(contentType)\r\n"
        head += "content-length: \(body.count)\r\n"
        for (name, value) in headers {
            head += "\(name): \(value)\r\n"
        }
        head += "\r\n"
        var request = Data(head.utf8)
        request.append(contentsOf: body)
        try await send(request, timeout: timeout)
        // Headers, then the framed body. Every live answer in this suite
        // declares content-length (unary and trailers-only), chunked
        // transfer-encoding (streaming — NIO auto-chunks a length-less
        // response), or closes the connection; de-chunk when the head says
        // so, read to content-length, else to EOF.
        let raw = try await readUntilHeadersEnd(timeout: timeout)
        let (headText, initialBody) = Self.splitHead(raw)
        let parsed = Self.parseHead(headText)
        let declaredLength = parsed.headers["content-length"].flatMap(Int.init)
        var responseBody = initialBody
        if parsed.headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            responseBody = try await self.readChunkedBody(
                initialBody: initialBody, timeout: timeout)
        } else if let declaredLength {
            let remaining = declaredLength - responseBody.count
            if remaining > 0 {
                responseBody.append(
                    contentsOf: try await receive(exactly: remaining, timeout: timeout))
            }
        }
        return Response(
            statusCode: parsed.statusCode, headers: parsed.headers, body: responseBody)
    }

    /// De-chunk an HTTP/1.1 chunked body: `size\r\n data\r\n` repeated until
    /// the terminating 0-size chunk. The chunk FRAMES are transparent to
    /// the gRPC-Web payload — the concatenated chunk data IS the body.
    private func readChunkedBody(initialBody: Data, timeout: Duration) async throws -> Data {
        var pending = initialBody
        var body = Data()
        while true {
            // A complete size line?
            guard let lineEnd = pending.range(of: Data("\r\n".utf8)) else {
                pending.append(try await receiveChunkBounded(timeout))
                continue
            }
            let sizeText = String(decoding: pending[pending.startIndex ..< lineEnd.lowerBound], as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
            // Chunk extensions after ';' are not produced here; parse hex.
            guard let size = Int(sizeText.split(separator: ";").first ?? "", radix: 16) else {
                throw URLError(.cannotParseResponse)
            }
            pending.removeSubrange(pending.startIndex ..< lineEnd.upperBound)
            if size == 0 {
                // The terminating chunk; optional trailers then the final
                // CRLF — consume to the connection end (the streaming
                // response closes).
                while true {
                    if pending.contains(Data("\r\n".utf8)) { break }
                    pending.append(try await receiveChunkBounded(timeout))
                }
                return body
            }
            while pending.count < size {
                pending.append(try await receiveChunkBounded(timeout))
            }
            body.append(pending[pending.startIndex ..< pending.startIndex + size])
            pending.removeSubrange(
                pending.startIndex ..< pending.startIndex + size)
            // The CRLF after each chunk's data.
            while pending.prefix(2) != Data("\r\n".utf8) {
                pending.append(try await receiveChunkBounded(timeout))
            }
            pending.removeSubrange(pending.startIndex ..< pending.startIndex + 2)
        }
    }

    private func receiveChunkBounded(_ timeout: Duration) async throws -> Data {
        let chunk = try await receiveChunk()
        if chunk.isEmpty {
            // EOF before the terminating chunk.
            throw URLError(.networkConnectionLost)
        }
        return chunk
    }

    /// Read the response head AND any body already buffered, in one shot:
    /// returns everything received until the header terminator arrived.
    private func readUntilHeadersEnd(timeout: Duration) async throws -> Data {
        try await withTimeout(timeout) {
            var received = Data()
            while !received.contains(Data("\r\n\r\n".utf8)) {
                let chunk = try await self.receiveChunk()
                received.append(chunk)
            }
            return received
        }
    }


    private func send(_ data: Data, timeout: Duration) async throws {
        try await withTimeout(timeout) {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                self.connection.send(
                    content: data,
                    completion: .contentProcessed { error in
                        if let error {
                            continuation.resume(throwing: error)
                        } else {
                            continuation.resume()
                        }
                    })
            }
        }
    }

    private func receive(exactly count: Int, timeout: Duration) async throws -> Data {
        var received = Data()
        while received.count < count {
            let chunk = try await withTimeout(timeout) { try await self.receiveChunk() }
            received.append(chunk)
        }
        return received.prefix(count)
    }

    private func receiveChunk() async throws -> Data {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Data, Error>) in
            self.connection.receive(
                minimumIncompleteLength: 1,
                maximumLength: 1 << 16
            ) { content, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let content {
                    continuation.resume(returning: content)
                } else if isComplete {
                    continuation.resume(returning: Data())
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }


    private func withTimeout<T: Sendable>(
        _ timeout: Duration, _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await body() }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw URLError(.timedOut)
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
    }

    private static func splitHead(_ raw: Data) -> (String, Data) {
        let separator = Data("\r\n\r\n".utf8)
        guard let range = raw.range(of: separator) else { return (String(decoding: raw, as: UTF8.self), Data()) }
        let head = String(decoding: raw[raw.startIndex ..< range.lowerBound], as: UTF8.self)
        return (head, Data(raw[range.upperBound...]))
    }

    private static func parseHead(_ head: String) -> (statusCode: Int, headers: [String: String]) {
        var lines = head.split(separator: "\r\n", omittingEmptySubsequences: false).map(String.init)
        var statusCode = 0
        if let statusLine = lines.first {
            // "HTTP/1.1 200 OK"
            let parts = statusLine.split(separator: " ")
            if parts.count >= 2, let parsed = Int(parts[1]) { statusCode = parsed }
            lines.removeFirst()
        }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[line.startIndex ..< colon]).trimmingCharacters(in: .whitespaces)
                .lowercased()
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        return (statusCode, headers)
    }
}

/// The gRPC-Web listener's live tests (plans/application-server-grpc-web.md
/// Step 3): unary and streaming forwarding through the REAL application
/// listener mounted in-process (the WikiApiAuthorizationTests shape), the
/// response-form rule's both forms on real typed failures, the P3 caller
/// credential's identical public rejections, the transport-failure
/// classification, the message bound, and identity-header stripping.
@Suite("GRPC-Web listener", .serialized, .timeLimit(.minutes(8)))
struct GRPCWebListenerTests {

    // MARK: Fixture values

    /// The credential the gRPC-Web listener asserts upstream (its own proxy
    /// credential).
    private static let proxyCredential = "grpc-web-fixture-proxy-secret"
    /// The credential the APPLICATION listener expects — different only in
    /// the U46 fixture, where the forwarded call fails admission upstream.
    private static let applicationCredential = "grpc-web-fixture-proxy-secret"
    private static let wikiID = "web-fixture-wiki"
    private static let callerMapText = "browser:browser-secret\nphone:phone-secret\n"

    // MARK: Fixture

    private struct Harness {
        let applicationListener: ApplicationServerListener
        let webListener: GRPCWebListener
        let webPort: UInt16
        let hub: WikiApiJobEventHub

        /// The U46 fixture: the application listener expects a DIFFERENT
        /// proxy credential, so every forwarded call fails admission there.
        static func mismatchedCredential() async throws -> Harness {
            try await make(applicationCredential: "a-credential-the-listener-does-not-hold")
        }

        static func make(
            applicationCredential: String = GRPCWebListenerTests.proxyCredential,
            maxMessageBytes: UInt64 = GRPCWebListener.Configuration.defaultMaxMessageBytes
        ) async throws -> Harness {
            let proxy = TrustedProxyAuthenticator(
                configuration: .init(sharedCredential: applicationCredential))
            let hub = WikiApiJobEventHub()
            let wikiAPI = WikiApiServiceProvider(
                authorizer: WikiApiAuthorizer(authenticatingWith: proxy),
                principal: { caller in .init(login: caller.login) },
                reads: Self.reads(),
                serverInstanceID: "grpc-web-fixture",
                jobs: Self.jobs(eventHub: hub))
            let applicationListener = ApplicationServerListener(
                configuration: .init(port: 0), // ephemeral; port discovered at readiness
                wikiAPIProvider: wikiAPI)
            try applicationListener.start()
            try await applicationListener.waitUntilServing(timeout: .seconds(10))
            guard let applicationPort = applicationListener.listeningPort() else {
                Issue.record("application listener reported no bound port")
                await applicationListener.stop()
                throw WikiApiFailure(
                    code: .unavailable, reason: .unavailable, message: "no bound port")
            }
            // The gRPC-Web listener starts only after the application
            // listener reports readiness — the wiring's order, ephemeral
            // port included.
            var configuration = GRPCWebListener.Configuration(
                port: 0,
                applicationAPIPort: applicationPort,
                proxyCredential: GRPCWebListenerTests.proxyCredential,
                callerCredentials: try GRPCWebCallerCredentials.parse(
                    GRPCWebListenerTests.callerMapText))
            configuration.maxMessageBytes = maxMessageBytes
            let webListener = GRPCWebListener(configuration: configuration)
            try webListener.start()
            try await webListener.waitUntilServing(timeout: .seconds(10))
            guard let webPort = webListener.listeningPort() else {
                Issue.record("grpc-web listener reported no bound port")
                await webListener.stop()
                await applicationListener.stop()
                throw WikiApiFailure(
                    code: .unavailable, reason: .unavailable, message: "no bound port")
            }
            return Harness(
                applicationListener: applicationListener,
                webListener: webListener,
                webPort: webPort,
                hub: hub)
        }

        func stop() async {
            // The gRPC-Web listener stops BEFORE the application listener.
            await webListener.stop()
            await applicationListener.stop()
        }

        static func reads() -> WikiApiServiceProvider.Reads {
            var reads = WikiApiServiceProvider.Reads()
            // The registry echo: one wiki whose display name is the
            // ASSERTED LOGIN — the identity-stripping proof.
            reads.listWikis = { caller in
                AppDaemonListWikisReply.with {
                    $0.wikis = [AppDaemonWikiDescriptor.with {
                        $0.id = AppDaemonWikiId.with { $0.value = GRPCWebListenerTests.wikiID }
                        $0.displayName = caller.login
                    }]
                }
            }
            // The U44 typed failure: one page read that fails with the
            // contract's pageNotFound reason and its ErrorDetail.
            reads.getPage = { _, request in
                throw WikiApiFailure(
                    code: .notFound, reason: .pageNotFound,
                    message: "no such page \(request.pageID.value)")
            }
            return reads
        }

        private static func jobs(
            eventHub: WikiApiJobEventHub
        ) -> WikiApiServiceProvider.Jobs {
            // Only the event hub is wired; every operation throws typed so
            // an unexpected call fails honestly.
            @Sendable func unwired(_ operation: String) -> WikiApiFailure {
                WikiApiFailure(code: .unimplemented, reason: .notImplemented, message: operation)
            }
            return WikiApiServiceProvider.Jobs(
                submit: { _, _ in throw unwired("SubmitJob") },
                find: { _, _ in throw unwired("FindSubmission") },
                list: { _, _ in throw unwired("ListJobs") },
                get: { _, _ in throw unwired("GetJob") },
                cancel: { _, _ in throw unwired("CancelJob") },
                retry: { _, _ in throw unwired("RetryJob") },
                listChanges: { _, _ in throw unwired("ListJobChanges") },
                listConflicts: { _, _ in throw unwired("ListJobConflicts") },
                resolve: { _, _ in throw unwired("ResolveJobConflict") },
                conflictText: { _, _ in throw unwired("ConflictText") },
                eventHub: eventHub)
        }
    }

    // MARK: Request helpers

    /// One unary request's framed body in the given framing.
    private func unaryRequestBody<Request: SwiftProtobuf.Message>(
        _ message: Request, framing: GRPCWebListener.Framing
    ) throws -> [UInt8] {
        let bytes: [UInt8] = try message.serializedBytes()
        let framed = GRPCWebFrame.dataFrame(payload: bytes).encoded()
        switch framing {
        case .binary: return framed
        case .text: return Array(Base64Codec.encodePadded(framed).utf8)
        }
    }

    /// Decode a response body's frames (binary or text) and parse the final
    /// trailers frame's block.
    private func decodeResponseBody(
        _ body: Data, framing: GRPCWebListener.Framing
    ) throws -> (frames: [GRPCWebFrame], trailers: GRPCWebTrailers?) {
        var bytes = [UInt8](body)
        if framing == .text {
            var decoder = Base64Codec.IncrementalDecoder()
            bytes = try decoder.decode(bytes)
            try decoder.finish()
        }
        var frameDecoder = GRPCWebFrameDecoder(
            maxFramePayloadBytes: GRPCWebListener.Configuration.defaultMaxMessageBytes)
        let frames = try frameDecoder.decode(bytes)
        try frameDecoder.finish()
        let trailersFrame = frames.last { $0.kind == .trailers }
        let trailers = try trailersFrame.map {
            try GRPCWebTrailers.parse(String(decoding: $0.payload, as: UTF8.self))
        }
        return (frames, trailers)
    }

    /// The packed wiki.api.v1 ErrorDetail of a rich status' bytes, decoded
    /// the way the contract's clients decode it.
    private func errorDetail(fromDetailsBytes bytes: [UInt8]) throws -> WikiAPIErrorDetail {
        let status = try GoogleRPCStatus(serializedBytes: bytes)
        guard let any = status.details.first?.any else {
            throw WikiApiFailure(
                code: .invalidArgument, reason: .invalidRequest,
                message: "the rich status carried no detail")
        }
        return try WikiAPIErrorDetail(unpackingAny: any)
    }

    private func detailsBytes(from response: RawHTTPClient.Response) throws -> [UInt8] {
        // The detail rides base64 in the response HEADERS (trailers-only)
        // and in the trailers FRAME's block (body form); both carry base64
        // in both framings.
        if let headerValue = response.header("grpc-status-details-bin") {
            return try Base64Codec.decodePadded(headerValue)
        }
        return []
    }

    // MARK: Unary forwarding (both framings)

    @Test("A binary-framed ListWikis forwards through the real application listener")
    func unaryBinaryForwarding() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = RawHTTPClient(port: harness.webPort)
        try await client.connect()

        let response = try await client.post(
            method: "ListWikis",
            contentType: "application/grpc-web+proto",
            body: try unaryRequestBody(WikiAPIListWikisRequest(), framing: .binary),
            headers: [("x-wiki-caller-credential", "browser-secret")])
        client.close()

        #expect(response.statusCode == 200)
        // A success commits response headers WITHOUT grpc-status; the final
        // status rides the trailers frame.
        #expect(response.header("grpc-status") == nil)
        #expect(response.header("content-type") == "application/grpc-web+proto")
        let (frames, trailers) = try decodeResponseBody(response.body, framing: .binary)
        #expect(frames.count == 2)
        #expect(frames[0].kind == .data)
        #expect(frames[1].kind == .trailers)
        #expect(trailers?.statusCode == 0)
        // The asserted caller is the MAPPED login, echoed by the fixture.
        let reply = try WikiAPIListWikisReply(serializedBytes: frames[0].payload)
        #expect(reply.wikis.count == 1)
        #expect(reply.wikis[0].displayName == "browser")
    }

    @Test("A text-framed ListWikis forwards with exactly one base64 pass")
    func unaryTextForwarding() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = RawHTTPClient(port: harness.webPort)
        try await client.connect()

        let response = try await client.post(
            method: "ListWikis",
            contentType: "application/grpc-web-text",
            body: try unaryRequestBody(WikiAPIListWikisRequest(), framing: .text),
            headers: [("x-wiki-caller-credential", "phone-secret")])
        client.close()

        #expect(response.statusCode == 200)
        #expect(response.header("content-type") == "application/grpc-web-text")
        #expect(response.header("grpc-status") == nil)
        let (frames, trailers) = try decodeResponseBody(response.body, framing: .text)
        #expect(frames.count == 2)
        #expect(trailers?.statusCode == 0)
        let reply = try WikiAPIListWikisReply(serializedBytes: frames[0].payload)
        #expect(reply.wikis[0].displayName == "phone")
    }

    // MARK: U44 — a typed unary failure answers with the body trailer block

    @Test("U44: a typed unary failure answers with the body trailer block in BOTH framings")
    func typedUnaryFailureTrailerBlockBothFramings() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }

        var detailPerFraming: [WikiAPIErrorDetail] = []
        for framing in [GRPCWebListener.Framing.binary, .text] {
            let client = RawHTTPClient(port: harness.webPort)
            try await client.connect()
            let request = WikiAPIGetPageRequest.with {
                $0.wikiID = .with { $0.value = Self.wikiID }
                $0.pageID = .with { $0.value = "missing-page" }
            }
            let response = try await client.post(
                method: "GetPage",
                contentType: framing.contentType,
                body: try unaryRequestBody(request, framing: framing),
                headers: [("x-wiki-caller-credential", "browser-secret")])
            client.close()

            // The RAW shape: response headers WITHOUT grpc-status, then the
            // body's trailers frame.
            #expect(response.statusCode == 200)
            #expect(response.header("grpc-status") == nil)
            #expect(response.header("grpc-status-details-bin") == nil)
            let (frames, trailers) = try decodeResponseBody(response.body, framing: framing)
            #expect(frames.count == 1)
            #expect(frames[0].kind == .trailers)
            let block = try #require(trailers)
            #expect(block.statusCode == 5) // notFound
            #expect(block.message == "no such page missing-page")
            let details = try #require(block.statusDetails)
            detailPerFraming.append(try errorDetail(fromDetailsBytes: details))
        }
        // The SAME ErrorDetail decodes from both trailer blocks.
        #expect(detailPerFraming.count == 2)
        #expect(detailPerFraming[0] == detailPerFraming[1])
        #expect(detailPerFraming[0].reason == .pageNotFound)
    }

    // MARK: U46 — the admission failure answers trailers-only

    @Test("U46: a typed UNAUTHENTICATED failure answers trailers-only with the detail")
    func admissionFailureTrailersOnly() async throws {
        let harness = try await Harness.mismatchedCredential()
        defer { Task { await harness.stop() } }
        let client = RawHTTPClient(port: harness.webPort)
        try await client.connect()

        let response = try await client.post(
            method: "ListWikis",
            contentType: "application/grpc-web+proto",
            body: try unaryRequestBody(WikiAPIListWikisRequest(), framing: .binary),
            headers: [("x-wiki-caller-credential", "browser-secret")])
        client.close()

        // The RAW shape: the trailer fields ride the response HEADERS, no
        // body follows.
        #expect(response.statusCode == 200)
        #expect(response.header("grpc-status") == "16") // UNAUTHENTICATED
        #expect(response.header("grpc-message") != nil)
        let detailsHeader = try #require(response.header("grpc-status-details-bin"))
        let details = try Base64Codec.decodePadded(detailsHeader)
        let detail = try errorDetail(fromDetailsBytes: details)
        #expect(detail.reason == .unauthenticated)
        #expect(response.body.isEmpty)
    }

    // MARK: P3 — the caller credential's identical public rejections

    @Test("Every caller-credential rejection answers the SAME public status and message, with no detail")
    func callerCredentialRejectionsAreIdentical() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }

        let bodies = try unaryRequestBody(WikiAPIListWikisRequest(), framing: .binary)
        let variants: [(String, String?)] = [
            ("missing", nil),
            ("wrong", "not-the-browser-secret"),
        ]
        var observed: [(status: String?, message: String?, details: String?)] = []
        for (_, credential) in variants {
            let client = RawHTTPClient(port: harness.webPort)
            try await client.connect()
            var headers: [(String, String)] = []
            if let credential {
                headers.append(("x-wiki-caller-credential", credential))
            }
            let response = try await client.post(
                method: "ListWikis",
                contentType: "application/grpc-web+proto",
                body: bodies,
                headers: headers)
            client.close()
            #expect(response.statusCode == 200)
            #expect(response.header("grpc-status") == "16")
            #expect(response.body.isEmpty)
            observed.append((
                response.header("grpc-status"),
                response.header("grpc-message"),
                response.header("grpc-status-details-bin")
            ))
        }
        // The SAME public answer for every rejection shape — and never a
        // detail (the listener's own rejections are transport failures).
        #expect(observed.count == 2)
        #expect(observed[0].status == observed[1].status)
        #expect(observed[0].message == observed[1].message)
        #expect(observed[0].details == nil)
        #expect(observed[1].details == nil)

        // The duplicated-credential shape (two header values) fails with
        // the SAME typed rejection at the classifier — the level the P3
        // decision names, without needing a raw socket to send it.
        func headWithCredentials(_ credentials: [String]) -> HTTPRequestHead {
            var headers = HTTPHeaders()
            headers.add(name: "content-type", value: "application/grpc-web+proto")
            for credential in credentials {
                headers.add(name: "x-wiki-caller-credential", value: credential)
            }
            return HTTPRequestHead(
                version: .http1_1, method: .POST,
                uri: "/wiki.api.v1.WikiApi/ListWikis", headers: headers)
        }
        let listener = harness.webListener
        let valid = try listener.classify(requestHead: headWithCredentials(["browser-secret"]))
        #expect(valid.assertedLogin == "browser") // the valid single case
        let duplicated: [String] = ["browser-secret", "browser-secret"]
        #expect(throws: GRPCWebListener.CallRejection.callerCredential) {
            _ = try listener.classify(requestHead: headWithCredentials(duplicated))
        }
        let wrong: [String] = ["not-the-browser-secret"]
        #expect(throws: GRPCWebListener.CallRejection.callerCredential) {
            _ = try listener.classify(requestHead: headWithCredentials(wrong))
        }
        let empty: [String] = [""]
        #expect(throws: GRPCWebListener.CallRejection.callerCredential) {
            _ = try listener.classify(requestHead: headWithCredentials(empty))
        }
    }

    // MARK: Transport-failure rejections (no detail)

    @Test("Unknown method, unsupported content type, and binary WatchJobs reject without a detail")
    func transportRejectionsCarryNoDetail() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = RawHTTPClient(port: harness.webPort)
        try await client.connect()

        let bodies = try unaryRequestBody(WikiAPIListWikisRequest(), framing: .binary)

        let unknownMethod = try await client.post(
            method: "Bogus",
            contentType: "application/grpc-web+proto",
            body: bodies,
            headers: [("x-wiki-caller-credential", "browser-secret")])
        #expect(unknownMethod.header("grpc-status") == "12") // UNIMPLEMENTED
        #expect(unknownMethod.header("grpc-status-details-bin") == nil)
        #expect(unknownMethod.body.isEmpty)

        let badContentType = try await client.post(
            method: "ListWikis",
            contentType: "application/json",
            body: bodies,
            headers: [("x-wiki-caller-credential", "browser-secret")])
        #expect(badContentType.header("grpc-status") == "3") // INVALID_ARGUMENT
        #expect(badContentType.header("grpc-status-details-bin") == nil)

        let binaryWatch = try await client.post(
            method: "WatchJobs",
            contentType: "application/grpc-web+proto",
            body: bodies,
            headers: [("x-wiki-caller-credential", "browser-secret")])
        #expect(binaryWatch.header("grpc-status") == "3")
        // The wire message is percent-encoded (gRPC message encoding).
        let wireMessage = try GRPCWebTrailers.percentDecode(
            binaryWatch.header("grpc-message") ?? "")
        #expect(wireMessage.contains("text framing"))
        #expect(binaryWatch.header("grpc-status-details-bin") == nil)
        client.close()
    }

    // MARK: The message bound

    @Test("An oversized unary body and an oversized frame are rejected at the bound")
    func messageBoundRejections() async throws {
        let harness = try await Harness.make(maxMessageBytes: 64)
        defer { Task { await harness.stop() } }
        let client = RawHTTPClient(port: harness.webPort)
        try await client.connect()

        // The unary body bound: (64 + 5) * 4/3 + 4 = 96 bytes. A body one
        // byte over is refused before any frame is decoded.
        let bigBody = [UInt8](repeating: 0x41, count: 97)
        let oversizedBody = try await client.post(
            method: "ListWikis",
            contentType: "application/grpc-web+proto",
            body: bigBody,
            headers: [("x-wiki-caller-credential", "browser-secret")])
        #expect(oversizedBody.header("grpc-status") == "8") // RESOURCE_EXHAUSTED
        #expect(oversizedBody.header("grpc-status-details-bin") == nil)

        // A frame whose declared payload exceeds the 64-byte message bound:
        // rejected from the length prefix alone.
        let frame = GRPCWebFrame.dataFrame(payload: [UInt8](repeating: 0x42, count: 65)).encoded()
        let oversizedFrame = try await client.post(
            method: "ListWikis",
            contentType: "application/grpc-web+proto",
            body: frame,
            headers: [("x-wiki-caller-credential", "browser-secret")])
        #expect(oversizedFrame.header("grpc-status") == "8")
        #expect(oversizedFrame.header("grpc-status-details-bin") == nil)

        // A message exactly at the bound still forwards.
        let message = WikiAPIListWikisRequest()
        let messageBytes: [UInt8] = try message.serializedBytes()
        #expect(messageBytes.count <= 64)
        let atBound = try await client.post(
            method: "ListWikis",
            contentType: "application/grpc-web+proto",
            body: GRPCWebFrame.dataFrame(payload: messageBytes).encoded(),
            headers: [("x-wiki-caller-credential", "browser-secret")])
        #expect(atBound.header("grpc-status") == nil)
        let (_, trailers) = try decodeResponseBody(atBound.body, framing: .binary)
        #expect(trailers?.statusCode == 0)
        client.close()
    }

    // MARK: Identity-header stripping (contract :118)

    @Test("Client-supplied identity headers never reach the upstream")
    func identityHeadersAreStripped() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = RawHTTPClient(port: harness.webPort)
        try await client.connect()

        // The caller tries to spoof the proxy's own identity headers. The
        // listener forwards NOTHING the client sent: the upstream admits
        // the call through the listener's own credential and the login
        // resolved from the credential MAP — the echo proves it.
        let response = try await client.post(
            method: "ListWikis",
            contentType: "application/grpc-web+proto",
            body: try unaryRequestBody(WikiAPIListWikisRequest(), framing: .binary),
            headers: [
                ("x-wiki-caller-credential", "browser-secret"),
                ("x-wiki-proxy-credential", "attacker-credential"),
                ("x-wiki-proxy-caller", "attacker"),
            ])
        client.close()

        let (frames, trailers) = try decodeResponseBody(response.body, framing: .binary)
        #expect(trailers?.statusCode == 0)
        let reply = try WikiAPIListWikisReply(serializedBytes: frames[0].payload)
        #expect(reply.wikis[0].displayName == "browser")
    }

    // MARK: Streaming forwarding (text framing, real watch stream)

    @Test("WatchJobs streams data frames as they arrive, then the trailers frame")
    func streamingForwarding() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = RawHTTPClient(port: harness.webPort)
        try await client.connect()

        let request = WikiAPIWatchJobsRequest.with {
            $0.wikiID = .with { $0.value = Self.wikiID }
        }
        let responseTask = Task {
            try await client.post(
                method: "WatchJobs",
                contentType: "application/grpc-web-text",
                body: try unaryRequestBody(request, framing: .text),
                headers: [("x-wiki-caller-credential", "browser-secret")])
        }

        // Wait for the stream's registration (the P5 ownership key: the
        // asserted login).
        let registered = await poll(timeout: .seconds(10)) {
            let counted = harness.hub.streamCount(callerLogin: "browser", wikiID: Self.wikiID)
            return counted == 1
        }
        #expect(registered)

        // Deliver job events until the stream ends: each append delivers a
        // message AND ticks the producer's next read. After a few
        // deliveries the armed seam makes the read after a delivered batch
        // report the retention gap, which the provider answers with the
        // typed RESYNC_REQUIRED failure — the deterministic
        // message-then-fail shape through the REAL watch path.
        let heartbeat = Task {
            var revision: UInt64 = 1
            while !Task.isCancelled {
                harness.hub.append(wikiID: Self.wikiID, jobID: "job-1", revision: revision)
                if revision == 3 {
                    harness.hub.armStreamFailureAfterNextDelivery(wikiID: Self.wikiID)
                }
                revision += 1
                // swiftlint:disable:next silent_try_optional
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
        defer { heartbeat.cancel() }

        // Watchdog: a response that never completes must fail the test, not
        // hang it — closing the connection resumes the client's pending
        // receive, so the group below can always finish.
        let response = try await withThrowingTaskGroup(
            of: RawHTTPClient.Response.self
        ) { group in
            group.addTask { try await responseTask.value }
            group.addTask {
                try await Task.sleep(for: .seconds(20))
                client.close()
                throw URLError(.timedOut)
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
        heartbeat.cancel()
        client.close()

        // The streaming head carried NO grpc-status (it was committed when
        // the upstream response headers arrived, before any event).
        #expect(response.statusCode == 200)
        #expect(response.header("grpc-status") == nil)
        #expect(response.header("content-type") == "application/grpc-web-text")

        let (frames, trailers) = try decodeResponseBody(response.body, framing: .text)
        // Data frames as they arrived (at least the first delivery), then
        // the trailers frame carrying the typed failure — the after-commit
        // form.
        let dataFrames = frames.filter { $0.kind == .data }
        #expect(dataFrames.count >= 1)
        let first = try WikiAPIJobEvent(serializedBytes: dataFrames[0].payload)
        #expect(first.jobID.value == "job-1")
        #expect(first.revision == 1)
        let block = try #require(trailers)
        #expect(block.statusCode != 0)
        #expect(block.statusDetails != nil)
        let detail = try errorDetail(fromDetailsBytes: block.statusDetails!)
        #expect(detail.reason == .resyncRequired)
    }

    @Test("A text-framed WatchJobs request is rejected when the job surface is unwired")
    func streamingTypedFailureBeforeHeaders() async throws {
        // The jobs seam's event hub absent → WatchJobs fails typed
        // UNIMPLEMENTED before the stream opens. Through the listener the
        // typed failure carries its detail (the trailer block form — a
        // processed, admitted call).
        let proxy = TrustedProxyAuthenticator(
            configuration: .init(sharedCredential: Self.proxyCredential))
        let wikiAPI = WikiApiServiceProvider(
            authorizer: WikiApiAuthorizer(authenticatingWith: proxy),
            principal: { caller in .init(login: caller.login) },
            reads: Harness.reads())
        let applicationListener = ApplicationServerListener(
            configuration: .init(port: 0), wikiAPIProvider: wikiAPI)
        try applicationListener.start()
        try await applicationListener.waitUntilServing(timeout: .seconds(10))
        defer { Task { await applicationListener.stop() } }
        let configuration = GRPCWebListener.Configuration(
            port: 0,
            applicationAPIPort: applicationListener.listeningPort()!,
            proxyCredential: Self.proxyCredential,
            callerCredentials: try GRPCWebCallerCredentials.parse(Self.callerMapText))
        let webListener = GRPCWebListener(configuration: configuration)
        try webListener.start()
        try await webListener.waitUntilServing(timeout: .seconds(10))
        defer { Task { await webListener.stop() } }

        let client = RawHTTPClient(port: webListener.listeningPort()!)
        try await client.connect()
        let request = WikiAPIWatchJobsRequest.with {
            $0.wikiID = .with { $0.value = Self.wikiID }
        }
        let response = try await client.post(
            method: "WatchJobs",
            contentType: "application/grpc-web-text",
            body: try unaryRequestBody(request, framing: .text),
            headers: [("x-wiki-caller-credential", "browser-secret")])
        client.close()

        // Typed failure from a processed call: the body trailer block.
        #expect(response.header("grpc-status") == nil)
        let (frames, trailers) = try decodeResponseBody(response.body, framing: .text)
        #expect(frames.map { $0.kind } == [.trailers])
        let block = try #require(trailers)
        #expect(block.statusCode == 12) // UNIMPLEMENTED
        #expect(block.statusDetails != nil)
    }

    // MARK: Lifecycle

    @Test("The listener's lifecycle mirrors the application listener's")
    func lifecycle() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        // A second start fails typed; isServing reflects the running state.
        #expect(harness.webListener.isServing)
        #expect(throws: DaemonGRPCSocketError.serverAlreadyStarted) {
            try harness.webListener.start()
        }
        // An idempotent stop, then a start after stop fails typed.
        await harness.webListener.stop()
        #expect(!harness.webListener.isServing)
        await harness.webListener.stop()
        #expect(throws: DaemonGRPCSocketError.serverStopped) {
            try harness.webListener.start()
        }
    }

    // MARK: Helpers

    private func poll(
        timeout: Duration, _ condition: @Sendable @escaping () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            // swiftlint:disable:next silent_try_optional
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }
}
#endif
