import Foundation
import GRPCCore
import GRPCProtobuf
import SwiftProtobuf
import WikiAPIContract
import WikiAPIGRPC
import WikiDaemonGRPC
import WikiFSCore

/// The reference gRPC-Web client (plans/application-server-grpc-web.md
/// Step 5, decision P4): a Swift client that speaks the REAL framings over
/// HTTP/1.1 with a STREAMING URLSession API — `URLSession.bytes(for:)`
/// returns when the response head arrives and yields body bytes as they
/// arrive, so a long-lived watch stream is consumed frame by frame, never
/// buffered whole.
///
/// It performs binary unary calls (`application/grpc-web+proto`), text unary
/// calls (`application/grpc-web-text`), and text server-streaming calls
/// (`WatchJobs` — streaming always uses the text framing). It decodes the
/// contract's `ErrorDetail` from a body trailer block and from a
/// trailers-only response (where the detail arrives in the response headers
/// as `grpc-status-details-bin`), and registers `WikiAPIErrorDetail` with
/// SwiftProtobuf's `Any` resolver so `unpackingAny` resolves the packed
/// detail. It carries the caller credential and sends it in the tier-facing
/// header (`x-wiki-caller-credential`, P3).
///
/// Parsing reuses the production framing codec (`GRPCWebFraming` in
/// WikiDaemonGRPC) — the client does not fork a second parser.
///
/// Every call races a watchdog so a starved read fails the call fast instead
/// of hanging the cooperative pool (the repo's #1051 rule).
final class GRPCWebReferenceClient: @unchecked Sendable {

    /// The wire framings the contract fixes for browser and phone clients.
    enum Framing: Sendable {
        /// `application/grpc-web+proto` — raw frames. Unary only.
        case binary
        /// `application/grpc-web-text` — one base64 stream over the frames.
        case text

        var contentType: String {
            switch self {
            case .binary: return "application/grpc-web+proto"
            case .text: return "application/grpc-web-text"
            }
        }
    }

    /// The watchdog fired when a response does not complete in time.
    struct DeadlineExceeded: Error {}

    /// The caller credential rides ONE header (P3); the header name mirrors
    /// the listener's configured default.
    private static let callerCredentialHeader = "x-wiki-caller-credential"

    /// The loopback port the gRPC-Web listener bound.
    private let port: UInt16
    /// The credential this client presents for admission.
    private let callerCredential: String

    /// The session configuration every call's one-shot session uses.
    private static let sessionConfiguration: URLSessionConfiguration = {
        let configuration = URLSessionConfiguration.ephemeral
        // The idle budget between body chunks; the per-call watchdog below
        // is the actual deadline.
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 120
        return configuration
    }()

    init(port: UInt16, callerCredential: String) {
        self.port = port
        self.callerCredential = callerCredential
        Self.registerDetailResolver()
    }

    /// Register the contract's ErrorDetail with SwiftProtobuf's `Any`
    /// resolver, so `unpackingAny` decodes the packed rich status' detail.
    /// Re-registering the same type is a no-op.
    static func registerDetailResolver() {
        Google_Protobuf_Any.register(messageType: WikiAPIErrorDetail.self)
    }

    // MARK: - Unary calls

    /// One unary call in the given framing: one request data frame out, the
    /// whole response consumed through the streaming API.
    func call<Request: SwiftProtobuf.Message>(
        _ method: String,
        _ request: Request,
        framing: Framing,
        watchdog: Duration = .seconds(15)
    ) async throws -> GRPCWebResponse {
        let messageBytes: [UInt8] = try request.serializedBytes()
        let framed = GRPCWebFrame.dataFrame(payload: messageBytes).encoded()
        let body: [UInt8]
        switch framing {
        case .binary:
            body = framed
        case .text:
            body = Array(Base64Codec.encodePadded(framed).utf8)
        }
        return try await post(method: method, contentType: framing.contentType, body: body, watchdog: watchdog)
    }

    /// The text-framed server stream: request one message, consume data
    /// frames as they arrive into `capture`, record the trailers frame and
    /// the body end. Returns when the body ends.
    func watchJobs(
        _ request: WikiAPIWatchJobsRequest,
        into capture: WebWatchCapture,
        watchdog: Duration = .seconds(30)
    ) async throws {
        let messageBytes: [UInt8] = try request.serializedBytes()
        let framed = GRPCWebFrame.dataFrame(payload: messageBytes).encoded()
        let body = Array(Base64Codec.encodePadded(framed).utf8)
        // The outcome's frames mirror the capture; the stream's events and
        // final status flow through it.
        _ = try await post(
            method: "WatchJobs", contentType: Framing.text.contentType, body: body,
            watchdog: watchdog,
            onHead: { headers in capture.recordResponseHeaders(headers) }) { frame in
                switch frame.kind {
                case .data:
                    let event = try WikiAPIJobEvent(serializedBytes: frame.payload)
                    capture.append(event)
                case .trailers:
                    let block = try GRPCWebTrailers.parse(
                        String(decoding: frame.payload, as: UTF8.self))
                    capture.finish(with: block)
                }
            }
        capture.recordBodyEnd()
    }

    // MARK: - The one wire method

    /// POST /wiki.api.v1.WikiApi/<Method> and consume the response through
    /// the STREAMING delegate API: the head's fields are recorded when the
    /// head arrives, body CHUNKS feed the incremental base64 (text framing)
    /// and frame decoders AS THEY ARRIVE (a long-lived watch stream is
    /// consumed frame by frame, never buffered whole), and completed frames
    /// go to `onFrame` AS THEY COMPLETE. The whole consumption races
    /// `watchdog`.
    ///
    /// The chunks flow through a `URLSessionDataDelegate` (``ChunkStream``)
    /// rather than `URLSession.AsyncBytes`: the async-bytes bridge yields
    /// BYTE BY BYTE through a serial hop that, under a loaded runner,
    /// stretches a small chunked frame's delivery past any sane deadline —
    /// the delegate's `didReceive data:` deliveries are the same streaming
    /// shape the wire gives, one hop earlier.
    private func post(
        method: String,
        contentType: String,
        body: [UInt8],
        watchdog: Duration,
        onHead: (@Sendable ([String: String]) -> Void)? = nil,
        onFrame: (@Sendable (GRPCWebFrame) throws -> Void)? = nil
    ) async throws -> GRPCWebResponse {
        guard let url = URL(string: "http://127.0.0.1:\(port)/wiki.api.v1.WikiApi/\(method)") else {
            throw WikiApiFailure(
                code: .invalidArgument, reason: .invalidRequest,
                message: "the method name does not form a URL: \(method)")
        }
        // Built as a let: the streaming consumption below runs in a
        // @Sendable closure, which cannot capture a mutable request.
        let request: URLRequest = {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue(contentType, forHTTPHeaderField: "content-type")
            request.setValue(callerCredential, forHTTPHeaderField: Self.callerCredentialHeader)
            request.httpBody = Data(body)
            return request
        }()

        return try await withWatchdog(watchdog) {
            let stream = ChunkStream()
            // One ephemeral session per call, owned by the call: the
            // delegate's callbacks fill the chunk queue, the completion
            // marks the stream finished.
            let session = URLSession(
                configuration: Self.sessionConfiguration, delegate: stream, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }
            let task = session.dataTask(with: request)
            task.resume()

            let http = await stream.waitForResponse()
            guard let http else {
                throw WikiApiFailure(
                    code: .unavailable, reason: .unavailable,
                    message: "the gRPC-Web answer was not an HTTP response")
            }
            var headers: [String: String] = [:]
            for (name, value) in http.allHeaderFields {
                guard let name = name as? String, let value = value as? String else { continue }
                headers[name.lowercased()] = value
            }
            let outcome = GRPCWebResponse(httpStatus: http.statusCode, headers: headers)
            onHead?(headers)
            var received = 0

            // The incremental response decode: the text framing runs ONE
            // base64 pass (chunk boundaries may fall inside a quantum), then
            // the frame decoder emits completed frames. The queue is drained
            // in bounded increments — a long-lived watch stream is decoded
            // frame by frame as chunks arrive, never buffered whole.
            var base64Decoder: Base64Codec.IncrementalDecoder?
            if contentType == Framing.text.contentType {
                base64Decoder = Base64Codec.IncrementalDecoder()
            }
            var frameDecoder = GRPCWebFrameDecoder(
                maxFramePayloadBytes: GRPCWebListener.Configuration.defaultMaxMessageBytes)

            consume: while true {
                for chunk in stream.drain() {
                    var decoded = chunk
                    if var decoder = base64Decoder {
                        decoded = try decoder.decode(chunk)
                        base64Decoder = decoder
                    }
                    for frame in try frameDecoder.decode(decoded) {
                        if let onFrame { try onFrame(frame) }
                        outcome.record(frame: frame)
                    }
                    received += chunk.count
                }
                if stream.isFinished { break consume }
                // A cancelled sleep only shortens the wait; the body's end
                // (or the outer watchdog) is the actual deadline.
                // swiftlint:disable:next silent_try_optional
                try? await Task.sleep(for: .milliseconds(5))
            }
            try stream.throwIfFailed()
            if var decoder = base64Decoder {
                try decoder.finish()
            }
            try frameDecoder.finish()
            outcome.recordBodyEnd(totalBytes: received)
            return outcome
        }
    }

    /// Race `body` against a watchdog: the first to settle wins and the
    /// other is cancelled. A watchdog fire throws instead of hanging.
    private func withWatchdog<T: Sendable>(
        _ timeout: Duration,
        _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await body() }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw DeadlineExceeded()
            }
            guard let first = try await group.next() else {
                throw DeadlineExceeded()
            }
            group.cancelAll()
            return first
        }
    }
}

/// The outcome of one gRPC-Web call, with BOTH wire forms visible for the
/// raw-shape assertions: the response head's fields (a trailers-only answer
/// carries `grpc-status` and the detail HERE) and the body's frames (a body
/// answer ends with the trailers FRAME).
final class GRPCWebResponse: @unchecked Sendable {

    private let lock = NSLock()
    private var _frames: [GRPCWebFrame] = []
    private var _timeline: [String] = []

    let httpStatus: Int
    /// The response head's fields, names lowercased, last value wins.
    let headers: [String: String]

    init(httpStatus: Int, headers: [String: String]) {
        self.httpStatus = httpStatus
        self.headers = headers
        lock.withLock {
            _timeline.append("head status=\(httpStatus) fields=\(headers.keys.sorted())")
        }
    }

    /// Body frames in arrival order (never the whole buffered body — the
    /// frames the streaming decode completed).
    var frames: [GRPCWebFrame] {
        lock.withLock { _frames }
    }

    /// The decode timeline (head, frames, body end) — diagnostics a failed
    /// assertion can surface verbatim.
    var timeline: [String] {
        lock.withLock { _timeline }
    }

    func record(frame: GRPCWebFrame) {
        lock.withLock {
            _frames.append(frame)
            _timeline.append("frame \(frame.kind) \(frame.payload.count)B")
        }
    }

    func recordBodyEnd(totalBytes: Int) {
        lock.withLock { _timeline.append("body end total=\(totalBytes)B") }
    }

    /// The body's trailers frame block, if one arrived.
    func trailers() throws -> GRPCWebTrailers? {
        let frames = self.frames
        guard let trailersFrame = frames.last(where: { $0.kind == .trailers }) else {
            return nil
        }
        return try GRPCWebTrailers.parse(
            String(decoding: trailersFrame.payload, as: UTF8.self))
    }

    /// The body's data-frame payloads (the encoded messages).
    var messagePayloads: [[UInt8]] {
        frames.filter { $0.kind == .data }.map { $0.payload }
    }

    /// `grpc-status` from the RESPONSE HEADERS — present only for a
    /// trailers-only answer.
    var headerGRPCStatus: Int? {
        headers["grpc-status"].flatMap(Int.init)
    }

    /// The header form's detail bytes (`grpc-status-details-bin`, base64 in
    /// both framings).
    func headerDetailBytes() throws -> [UInt8]? {
        guard let value = headers["grpc-status-details-bin"] else { return nil }
        return try Base64Codec.decodePadded(value)
    }

    /// The contract's ErrorDetail, decoded from whichever wire form carried
    /// it: the trailers frame block first (the body answer), else the
    /// response headers (the trailers-only answer).
    func errorDetail() throws -> WikiAPIErrorDetail? {
        if let block = try trailers() {
            if let bytes = block.statusDetails {
                return try Self.detail(fromStatusBytes: bytes)
            }
            return nil
        }
        if let bytes = try headerDetailBytes() {
            return try Self.detail(fromStatusBytes: bytes)
        }
        return nil
    }

    /// The packed wiki.api.v1 ErrorDetail of a rich status' bytes, decoded
    /// the way the contract's clients decode it.
    static func detail(fromStatusBytes bytes: [UInt8]) throws -> WikiAPIErrorDetail {
        let status = try GoogleRPCStatus(serializedBytes: bytes)
        guard let any = status.details.first?.any else {
            throw WikiApiFailure(
                code: .invalidArgument, reason: .invalidRequest,
                message: "the rich status carried no detail")
        }
        return try WikiAPIErrorDetail(unpackingAny: any)
    }
}

/// The observed delivery of one watch stream: events as they arrive, the
/// final trailers block, the response head, and whether the body ended. The
/// test owns the capture and may poll it while the stream is still open.
final class WebWatchCapture: @unchecked Sendable {

    private let lock = NSLock()
    private var _events: [WikiAPIJobEvent] = []
    private var _finalTrailers: GRPCWebTrailers?
    private var _responseHeaders: [String: String]?
    private var _bodyEnded = false

    /// Bounded wait until `count` events have been decoded. The loop bound
    /// rides out a loaded runner; the client's own watchdog is the harder
    /// deadline.
    func waitForEventCount(_ count: Int, budget: Int = 1000) async -> Bool {
        for _ in 0 ..< budget {
            if events.count >= count { return true }
            // A cancelled sleep only shortens the wait; the loop bound is
            // the actual deadline.
            // swiftlint:disable:next silent_try_optional
            try? await Task.sleep(for: .milliseconds(10))
        }
        return events.count >= count
    }

    var events: [WikiAPIJobEvent] {
        lock.withLock { _events }
    }

    /// The trailers frame's block (the stream's final status), or nil while
    /// none arrived.
    var finalTrailers: GRPCWebTrailers? {
        lock.withLock { _finalTrailers }
    }

    /// The response head's fields, recorded when the head arrived.
    var responseHeaders: [String: String]? {
        lock.withLock { _responseHeaders }
    }

    /// Whether the body ENDED (EOF after the head) — the server-side end's
    /// observable, as opposed to a dropped connection.
    var bodyEnded: Bool {
        lock.withLock { _bodyEnded }
    }

    func recordResponseHeaders(_ headers: [String: String]) {
        lock.withLock { _responseHeaders = headers }
    }

    func append(_ event: WikiAPIJobEvent) {
        lock.withLock { _events.append(event) }
    }

    func finish(with block: GRPCWebTrailers) {
        lock.withLock { _finalTrailers = block }
    }

    func recordBodyEnd() {
        lock.withLock { _bodyEnded = true }
    }
}

/// One call's streaming receipt: a `URLSessionDataDelegate` that stores the
/// response head and appends every `didReceive data:` chunk to a locked
/// queue AS IT ARRIVES. The caller's consume loop drains the queue in
/// bounded increments (never the whole body), so a long-lived watch stream
/// is decoded frame by frame. The completion (with or without an error)
/// marks the stream finished.
///
/// A locked queue rather than an `AsyncStream`: the delegate callbacks fire
/// on the session's own queue and the consumer polls from the test task;
/// the direct handoff skipped waking the suspended iterator under load,
/// which stalled small chunked frames' delivery past any sane deadline.
// swiftlint:disable:next unchecked_sendable
private final class ChunkStream: NSObject, URLSessionDataDelegate, @unchecked Sendable {

    private let lock = NSLock()
    private var pending: [[UInt8]] = []
    private var response: HTTPURLResponse?
    private var finished = false
    private var failure: Error?

    /// The earliest arrival of a body chunk after the head — the streaming
    /// interactivity's observable.
    private var firstChunkAt: ContinuousClock.Instant?

    /// Suspend until the response head arrived (or the stream finished —
    /// a failed connect completes the task with no head). The head may
    /// already be stored when the caller gets here: the delegate callback
    /// and the awaiting caller race, so both orders resume correctly. The
    /// bounded wait keeps a starved delegate fast-failing.
    func waitForResponse() async -> HTTPURLResponse? {
        for _ in 0 ..< 1000 {
            if let head = lock.withLock({ response }) { return head }
            if lock.withLock({ finished }) { return nil }
            // A cancelled sleep only shortens the wait; the loop bound is
            // the actual deadline.
            // swiftlint:disable:next silent_try_optional
            try? await Task.sleep(for: .milliseconds(10))
        }
        return lock.withLock { response }
    }

    /// Drain the chunks that arrived since the last drain. Empty when the
    /// wire is quiet.
    func drain() -> [[UInt8]] {
        lock.withLock {
            let chunks = pending
            pending = []
            return chunks
        }
    }

    /// Whether the response body is complete (EOF or failure).
    var isFinished: Bool {
        lock.withLock { finished }
    }

    /// The task's completion error, if it failed.
    func throwIfFailed() throws {
        if let failure { throw failure }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        lock.withLock { self.response = response as? HTTPURLResponse }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.withLock {
            if firstChunkAt == nil { firstChunkAt = ContinuousClock.now }
            pending.append([UInt8](data))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.withLock {
            failure = error
            finished = true
        }
    }
}
