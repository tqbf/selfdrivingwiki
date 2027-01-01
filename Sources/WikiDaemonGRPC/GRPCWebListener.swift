#if os(macOS)
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import GRPCProtobuf
import NIOCore
import NIOHTTP1
import NIOPosix
import SwiftProtobuf
import WikiAPIContract
import WikiAPIGRPC
import WikiFSTypes

/// The per-caller credential map of the gRPC-Web listener (decision P3,
/// plans/application-server-grpc-web.md): one login bound to one secret.
///
/// The caller presents its secret in ONE header — no login is accepted from
/// the caller — and the listener resolves the asserted login by comparing the
/// presented secret against every entry, reading every byte of the longer
/// secret with no early exit (the same timing shape
/// ``TrustedProxyAuthenticator`` uses). That resolution is why an ambiguous
/// map — one secret bound to two logins — is rejected at startup: two logins
/// could never be told apart on the wire. A missing, wrong, or duplicated
/// credential header fails with the SAME public answer, and the credential is
/// never logged, never forwarded, and never part of the asserted caller.
public struct GRPCWebCallerCredentials: Sendable {

    /// The map's configuration failures, all startup-fatal.
    public enum MapError: Error, Equatable, Sendable {
        /// One secret bound to two logins — unresolvable on the wire.
        case ambiguousSecret
        /// The same login bound twice.
        case duplicateLogin(String)
        /// An empty login or an empty secret.
        case emptyField
        /// A line without the `login:secret` separator.
        case malformedLine(Int)
    }

    private struct Entry: Sendable {
        let login: String
        let secret: String
    }

    private let entries: [Entry]

    /// Build the map. Startup-fatal on ambiguity: two logins sharing one
    /// secret, a duplicated login, or an empty field.
    public init(loginsToSecrets: [String: String]) throws {
        var entries: [Entry] = []
        var seenLogins = Set<String>()
        for (login, secret) in loginsToSecrets {
            guard !login.isEmpty, !secret.isEmpty else { throw MapError.emptyField }
            guard seenLogins.insert(login).inserted else {
                throw MapError.duplicateLogin(login)
            }
            entries.append(Entry(login: login, secret: secret))
        }
        // Ambiguity: one secret bound to two logins. Plain equality is right
        // here — this is a configuration read, not a request-time compare.
        var secrets = Set<String>()
        for entry in entries {
            guard secrets.insert(entry.secret).inserted else {
                throw MapError.ambiguousSecret
            }
        }
        self.entries = entries
    }

    /// Parse the caller-credential file format: one caller per line, bound
    /// as `login:secret`. Blank lines and `#` comments are skipped. The
    /// secret is everything after the FIRST colon (a secret may contain
    /// colons); whitespace around the login and at the line edges is
    /// trimmed, whitespace INSIDE the secret is significant.
    public static func parse(_ text: String) throws -> GRPCWebCallerCredentials {
        var map: [String: String] = [:]
        for (index, rawLine) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let colon = line.firstIndex(of: ":") else {
                throw MapError.malformedLine(index + 1)
            }
            let login = String(line[line.startIndex ..< colon]).trimmingCharacters(in: .whitespaces)
            let secret = String(line[line.index(after: colon)...])
            guard !login.isEmpty, !secret.isEmpty else { throw MapError.emptyField }
            guard map[login] == nil else { throw MapError.duplicateLogin(login) }
            map[login] = secret
        }
        return try GRPCWebCallerCredentials(loginsToSecrets: map)
    }

    /// The asserted login for a presented caller credential, or nil when the
    /// presented value matches no entry. EVERY entry is compared — the loop
    /// does not exit early — and each comparison reads every byte of the
    /// longer secret (length difference included), so neither the matching
    /// prefix length nor the secret length is observable in timing.
    public func assertedLogin(forPresented presented: String) -> String? {
        let presentedBytes = Array(presented.utf8)
        var asserted: String?
        for entry in entries {
            if Self.timingSafeEqual(presentedBytes, Array(entry.secret.utf8)) {
                asserted = entry.login
            }
        }
        return asserted
    }

    /// Timing-safe comparison: every byte contributes to the result. Mirrors
    /// ``TrustedProxyAuthenticator``'s credential comparison.
    private static func timingSafeEqual(_ left: [UInt8], _ right: [UInt8]) -> Bool {
        var difference = left.count ^ right.count
        let longest = Swift.max(left.count, right.count)
        for index in 0 ..< longest {
            let leftByte = index < left.count ? left[index] : UInt8(0)
            let rightByte = index < right.count ? right[index] : UInt8(0)
            difference |= Int(leftByte ^ rightByte)
        }
        return difference == 0
    }
}

/// The gRPC-Web listener (Phase 4, plans/application-server-grpc-web.md
/// Step 3): an HTTP/1.1 server on a loopback TCP port that translates the
/// gRPC-Web framings (`application/grpc-web+proto` binary and
/// `application/grpc-web-text` base64) onto the wiki.api.v1 service by
/// forwarding every call through the generated `WikiApi` client over the
/// real loopback application listener.
///
/// The listener IS the trusted proxy (P2): it holds the proxy credential,
/// forwards no client-supplied header at all (the strongest form of the
/// contract's identity-header strip — a browser transport has no header this
/// contract carries), and asserts the resolved caller login to the
/// application listener, whose real `TrustedProxyAuthenticator` admits the
/// call. The listener adds no authorization code and duplicates none (D10).
///
/// # The response-form rule (Step 3 item 7–9 — INVESTIGATION RECORDED)
///
/// How the application listener answers typed failures was determined during
/// implementation against grpc-swift-2 2.4.4 / grpc-swift-nio-transport
/// 2.101.3 (the resolved pins):
///
/// - `ServerRPCExecutor._processRPC` (grpc-swift-2,
///   Sources/GRPCCore/Call/Server/Internal/ServerRPCExecutor.swift) writes
///   response metadata ONLY after a handler RETURNS
///   (`outbound.write(.metadata(contents.metadata))` precedes the response
///   producer). A handler that throws goes directly to
///   `outbound.write(.status(...))`.
/// - `GRPCStreamStateMachine.serverSend` (grpc-swift-nio-transport,
///   Sources/GRPCNIOTransportCore/GRPCStreamStateMachine.swift) answers a
///   status while the server stream is idle — no response metadata committed
///   — with a TRAILERS-ONLY HTTP/2 response (`formTrailersOnly` from
///   `clientOpenServerIdle`). A status after messages were written goes out
///   as full trailers.
///
/// Therefore EVERY typed failure of a unary handler — including the
/// admission rejection, which `WikiApiServiceProvider.wire` throws before
/// any workload dispatch — arrives here as
/// `ClientResponse.accepted = .failure(RPCError)` carrying the rich status
/// (`grpc-status`, `grpc-message`, `grpc-status-details-bin`) in the error's
/// metadata, with NO upstream response headers. The body-trailer-block form
/// is naturally reachable ONLY for a server-streaming call whose producer
/// delivers at least one message before failing (the upstream committed its
/// headers first).
///
/// Since the application listener answers EVERY unary typed failure the same
/// way, one response form would be unreachable for unary calls, and the U44
/// and U46 fixtures could not both exist. The listener therefore implements
/// this explicit rule (recorded in the plan), keyed on what the failure IS:
///
/// 1. The listener commits its HTTP response headers when the upstream
///    response headers arrive (streaming) or immediately with the unary
///    reply (the unary upstream response is atomic).
/// 2. A failure known BEFORE the listener's headers are committed:
///    - a TYPED failure whose gRPC code is anything but UNAUTHENTICATED
///      (the call was admitted and answered from the service logic) answers
///      with the BODY TRAILER BLOCK: response headers without grpc-status,
///      then the trailers frame carrying the rich status (the U44 form);
///    - a TYPED UNAUTHENTICATED failure (the admission rejection — the call
///      failed before the server processed any message, the contract's
///      definition of the trailers-only case) answers TRAILERS-ONLY with
///      the detail in the response headers (the U46 form);
///    - a failure WITHOUT details (transport-synthesized: upstream connect
///      failure, deadline) answers TRAILERS-ONLY, without detail.
/// 3. A failure AFTER the listener's headers are committed (a streaming
///    call that delivered messages, then failed) answers with the body
///    trailer block.
/// 4. The listener's OWN rejections — wrong caller credential, unknown
///    method, unsupported content type, malformed framing, bound
///    violations, upstream connect failure — are transport failures: always
///    trailers-only, grpc-status + grpc-message, NEVER an ErrorDetail
///    (contract "A proxy or transport failure carries no detail").
///
/// UNAUTHENTICATED reaches this listener's upstream only from admission
/// (`WikiApiServiceProvider.wire`); no handler mints it otherwise. The U44
/// fixture triggers a typed handler failure (e.g. a page not found); the
/// U46 fixture triggers the admission rejection (e.g. by mounting the
/// application listener with a proxy credential this listener does not
/// hold). Both are real end-to-end paths through the real application
/// listener.
///
/// # Bounds
///
/// The contract's 4 MiB encoded-message bound is enforced per frame, from
/// the declared length alone, before allocation (``GRPCWebFrameDecoder``).
/// The unary HTTP body is bounded at the base64 inflation of that bound
/// (four thirds, plus the 5-byte frame header and padding slack) —
/// ``Configuration/unaryRequestBodyBound(messageBytes:)``. A long-lived
/// watch stream carries NO cumulative byte bound; its responses flow frame
/// by frame and are never accumulated.
///
/// # Lifecycle
///
/// Mirrors ``ApplicationServerListener``: `start()` once (a second start or
/// a post-stop start fails typed), ``waitUntilServing(timeout:)`` resolves
/// when the OS reports the bound address (bind failures surface
/// immediately), ``listeningPort()`` answers the OS-assigned port (the
/// ephemeral-port case included), and ``stop()`` is terminal and
/// idempotent. The daemon starts this listener only after the application
/// listener reports readiness and stops it before the application listener.
///
/// All I/O runs on this listener's own event loop group and the upstream
/// client's connection task; nothing here parks a cooperative thread.
// All mutable lifecycle state is covered by `stateLock`; the failure box
// carries its own lock; connection writes go through NIO's thread-safe
// channel API.
// swiftlint:disable:next unchecked_sendable
public final class GRPCWebListener: @unchecked Sendable {

    /// Deployment configuration. The contract fixes this listener to
    /// loopback; the TLS-terminating edge proxy stays a deployment concern.
    public struct Configuration: Sendable {

        /// The loopback interface to bind.
        public var host: String

        /// The TCP port to bind; 0 lets the OS choose an ephemeral port.
        public var port: UInt16

        /// The application listener's loopback host and port (the forward
        /// target). The daemon wires this from the application listener's
        /// DISCOVERED port after readiness, so the ephemeral-port case is
        /// included.
        public var applicationAPIHost: String
        public var applicationAPIPort: UInt16

        /// The proxy credential this listener asserts to the application
        /// listener. Secret: never logged.
        public var proxyCredential: String

        /// The per-caller credential map (P3).
        public var callerCredentials: GRPCWebCallerCredentials

        /// The metadata keys asserted upstream. Defaults mirror
        /// ``TrustedProxyAuthenticator``'s documented deployment.
        public var proxyCredentialMetadataKey: String
        public var proxyCallerMetadataKey: String

        /// The header the caller's secret arrives in.
        public var callerCredentialHeader: String

        /// The declared bound for one encoded message (the contract's
        /// 4 MiB). Configurable for tests.
        public var maxMessageBytes: UInt64

        /// The documented default deployment: loopback, caller-chosen port,
        /// the shared authenticator key names.
        public init(
            host: String = "127.0.0.1",
            port: UInt16 = 0,
            applicationAPIHost: String = "127.0.0.1",
            applicationAPIPort: UInt16,
            proxyCredential: String,
            callerCredentials: GRPCWebCallerCredentials
        ) {
            self.host = host
            self.port = port
            self.applicationAPIHost = applicationAPIHost
            self.applicationAPIPort = applicationAPIPort
            self.proxyCredential = proxyCredential
            self.callerCredentials = callerCredentials
            self.proxyCredentialMetadataKey = "x-wiki-proxy-credential"
            self.proxyCallerMetadataKey = "x-wiki-proxy-caller"
            self.callerCredentialHeader = "x-wiki-caller-credential"
            self.maxMessageBytes = Configuration.defaultMaxMessageBytes
        }

        public static let defaultMaxMessageBytes = UInt64(DaemonGRPCListener.maxMessageBytes)

        /// The unary request-body bound: the message bound inflated by the
        /// 5-byte frame header and the text framing's four-thirds base64
        /// padding, with slack for the final padded quantum.
        public var maxUnaryRequestBodyBytes: UInt64 {
            Self.unaryRequestBodyBound(messageBytes: maxMessageBytes)
        }

        /// The bound arithmetic, exposed for tests.
        public static func unaryRequestBodyBound(messageBytes: UInt64) -> UInt64 {
            // frame = 5 + message; base64 = ceil(frame / 3) * 4 ≤
            // (frame * 4) / 3 + 4.
            let frame = messageBytes + 5
            return frame * 4 / 3 + 4
        }
    }

    /// The wire framing of one call, from its content type.
    enum Framing: Sendable, Equatable {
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

        /// Parse a request content type (case-insensitive, parameters after
        /// `;` ignored). Nil = unsupported.
        static func parse(_ rawValue: String?) -> Framing? {
            guard let rawValue else { return nil }
            let base = rawValue.split(separator: ";").first
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
            switch base {
            case "application/grpc-web+proto": return .binary
            case "application/grpc-web-text": return .text
            default: return nil
            }
        }
    }

    /// The streaming method: server streaming always uses the text framing
    /// (the contract), so a binary-framed WatchJobs is rejected explicitly.
    private static let streamingMethods: Set<String> = ["WatchJobs"]

    /// The one wiki.api.v1 service path prefix the contract serves.
    private static let servicePathPrefix = "/wiki.api.v1.WikiApi/"

    private enum LifecycleState {
        case initialized
        case running
        case stopped
    }

    public let configuration: Configuration

    private let stateLock = NSLock()
    private var state: LifecycleState = .initialized
    private var eventLoopGroup: MultiThreadedEventLoopGroup?
    private var serverChannel: Channel?
    private var upstreamClient: GRPCWebUpstreamClient?
    /// The OS-assigned port, recorded at bind completion.
    private var listeningPortValue: UInt16?
    private var bindFailure: (any Error)?
    /// Open child connections, for terminal teardown.
    private var openConnections: [Channel] = []

    /// The upstream forwarding client: one loopback HTTP/2 connection to the
    /// application listener, shared by every forwarded call. Sendable
    /// because `client` and `stub` are immutable after init and
    /// `runTask` is a value.
    // swiftlint:disable:next unchecked_sendable
    private final class GRPCWebUpstreamClient: @unchecked Sendable {
        let client: GRPCClient<HTTP2ClientTransport.Posix>
        let stub: WikiAPIWikiApi.Client<HTTP2ClientTransport.Posix>
        private let runTask: Task<Void, Never>

        init(host: String, port: UInt16) throws {
            // Plaintext loopback HTTP/2: the same shape the trusted-proxy
            // contract fixes for the application listener.
            let transport = try HTTP2ClientTransport.Posix(
                target: .ipv4(address: host, port: Int(port)),
                transportSecurity: .plaintext)
            self.client = GRPCClient(transport: transport)
            self.stub = WikiAPIWikiApi.Client(wrapping: client)
            self.runTask = Task { [client] in
                do {
                    try await client.runConnections()
                } catch is CancellationError {
                    // Normal shutdown path.
                } catch {
                    // Transport death surfaces on the next forwarded call.
                    DebugLog.store("grpc-web: upstream connection loop failed: \(error)")
                }
            }
        }

        func shutdown() {
            client.beginGracefulShutdown()
            runTask.cancel()
        }

        deinit {
            client.beginGracefulShutdown()
            runTask.cancel()
        }
    }

    public init(configuration: Configuration) {
        self.configuration = configuration
    }

    deinit {
        stateLock.lock()
        let group = eventLoopGroup
        let upstream = upstreamClient
        stateLock.unlock()
        upstream?.shutdown()
        // A listener discarded without stop() still releases its threads.
        // swiftlint:disable:next silent_try_optional
        try? group?.syncShutdownGracefully()
    }

    // MARK: - Lifecycle

    /// Binds and starts serving. Once-only. Readiness is reported by
    /// ``waitUntilServing(timeout:)``.
    public func start() throws {
        try stateLock.withLock {
            switch state {
            case .running: throw DaemonGRPCSocketError.serverAlreadyStarted
            case .stopped: throw DaemonGRPCSocketError.serverStopped
            case .initialized: break
            }
            state = .running
        }
        // The upstream client opens its loopback connection lazily; the
        // application listener is already serving when this listener starts.
        let upstream = try GRPCWebUpstreamClient(
            host: configuration.applicationAPIHost,
            port: configuration.applicationAPIPort)
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
            .childChannelInitializer { [weak self] channel in
                // Hoist the listener capture OUT of the @Sendable flatMap
                // closure below (CI run 53113707031, Swift 6.3.3: a weak
                // optional may not cross into concurrently-executing code).
                // A nil listener means the listener was stopped; the bind
                // fails typed instead of half-configuring the pipeline.
                guard let listener = self else {
                    return channel.eventLoop.makeFailedFuture(
                        DaemonGRPCSocketError.serverStopped)
                }
                // Pipelining assistance is OFF: the gRPC-Web contract never
                // pipelines (one request per connection; streaming responses
                // close the connection), and the assistant's response
                // buffering held a streaming body's frames until close,
                // stalling the wire's interactivity (a watch stream's data
                // frames must reach the caller as the upstream delivers
                // them).
                return channel.pipeline.configureHTTPServerPipeline(
                    withPipeliningAssistance: false,
                    withErrorHandling: true)
                .flatMap {
                    channel.pipeline.addHandler(GRPCWebConnectionHandler(listener: listener))
                }
            }
        let bindFuture = bootstrap.bind(host: configuration.host, port: Int(configuration.port))
        bindFuture.whenComplete { [weak self] (result: Result<Channel, any Error>) in
            guard let self else { return }
            switch result {
            case .success(let channel):
                let port = channel.localAddress?.port
                self.stateLock.lock()
                self.serverChannel = channel
                self.listeningPortValue = port.map(UInt16.init)
                self.bindFailure = nil
                self.stateLock.unlock()
            case .failure(let error):
                // start() returned before bind completed; the readiness probe
                // reads this failure (e.g. EADDRINUSE) instead of waiting.
                self.stateLock.lock()
                self.bindFailure = error
                self.stateLock.unlock()
            }
        }
        stateLock.withLock {
            self.eventLoopGroup = group
            self.upstreamClient = upstream
        }
    }

    /// Wait until the OS reports the bound address (or fail with the bind
    /// error — e.g. EADDRINUSE — or a typed timeout).
    public func waitUntilServing(timeout: Duration) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            let failure: (any Error)? = stateLock.withLock { bindFailure }
            if let failure { throw failure }
            let port: UInt16? = stateLock.withLock { listeningPortValue }
            if port != nil { return }
            // A cancelled sleep only shortens the next check; the deadline
            // loop is the actual bound.
            // swiftlint:disable:next silent_try_optional
            try? await Task.sleep(for: .milliseconds(20))
        }
        throw AppDaemonFailure(
            code: .unavailable,
            message: "grpc-web endpoint did not become ready within \(timeout)")
    }

    /// The OS-assigned TCP port, or nil before the listener is known bound.
    /// Differs from the configured port only when configuration used 0.
    public func listeningPort() -> UInt16? {
        stateLock.withLock { listeningPortValue }
    }

    /// True while the listener is running AND the bind has not failed.
    public var isServing: Bool {
        stateLock.withLock { state == .running && bindFailure == nil }
    }

    /// Terminal teardown: stop accepting, close open connections, shut the
    /// upstream client and the event loop group down. Idempotent — and the
    /// gRPC-Web listener always stops BEFORE the application listener does.
    public func stop() async {
        let (channel, connections, group, upstream): (
            Channel?, [Channel], MultiThreadedEventLoopGroup?, GRPCWebUpstreamClient?
        ) = stateLock.withLock {
            guard state == .running else { return (nil, [], nil, nil) }
            state = .stopped
            let channel = serverChannel
            let connections = openConnections
            let group = eventLoopGroup
            let upstream = upstreamClient
            serverChannel = nil
            openConnections = []
            eventLoopGroup = nil
            upstreamClient = nil
            return (channel, connections, group, upstream)
        }
        // Stop accepting first, then drop the open calls.
        if let channel { await Self.closeChannel(channel) }
        for connection in connections { await Self.closeChannel(connection) }
        upstream?.shutdown()
        if let group {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                group.shutdownGracefully { _ in cont.resume() }
            }
        }
    }

    private static func closeChannel(_ channel: Channel) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            // An already-closed channel fails the close with alreadyClosed —
            // teardown is idempotent by construction, so the outcome is
            // ignored either way.
            let promise = channel.eventLoop.makePromise(of: Void.self)
            promise.futureResult.whenComplete { _ in cont.resume() }
            channel.close(promise: promise)
        }
    }

    // MARK: - Connection registry (terminal teardown)

    fileprivate func register(connection: Channel) {
        stateLock.withLock { openConnections.append(connection) }
    }

    fileprivate func unregister(connection: Channel) {
        stateLock.withLock {
            openConnections.removeAll { $0 === connection }
        }
    }

    // MARK: - Request classification (before the body is read, P3)

    /// The rejection of a call before its body is read. Transport failures:
    /// the wire answer is trailers-only with `grpc-status` and
    /// `grpc-message` and NEVER an ErrorDetail.
    struct CallRejection: Error, Equatable, Sendable {
        let statusCode: Int
        let message: String

        static func rejection(
            _ code: GRPCCore.RPCError.Code, _ message: String
        ) -> CallRejection {
            CallRejection(statusCode: Int(code.rawValue), message: message)
        }

        /// THE one public answer for every caller-credential failure shape
        /// (missing, wrong, duplicated): the same status, the same message,
        /// and no detail, so nothing an unauthenticated caller learns
        /// narrows the search (P3).
        static let callerCredential = CallRejection.rejection(
            .unauthenticated, "Missing, wrong, or duplicated caller credential")
        static let unknownServiceOrMethod = CallRejection.rejection(
            .unimplemented, "Unknown wiki.api.v1 method")
        static let unsupportedContentType = CallRejection.rejection(
            .invalidArgument, "Unsupported content type")
        static let binaryStreamingRejected = CallRejection.rejection(
            .invalidArgument, "WatchJobs requires the text framing")
        static let requestTooLarge = CallRejection.rejection(
            .resourceExhausted, "The encoded request message exceeds the message bound")
    }

    /// The classified call, ready to forward.
    struct ClassifiedCall: Sendable {
        let method: String
        let framing: Framing
        let assertedLogin: String
    }

    /// Validate the request head BEFORE any body byte is read (P3): the
    /// HTTP method, the service path, the content type, the streaming
    /// framing rule, and the caller credential. Throws ``CallRejection``.
    func classify(requestHead: HTTPRequestHead) throws -> ClassifiedCall {
        guard requestHead.method == .POST else {
            throw CallRejection.rejection(.invalidArgument, "gRPC-Web requires POST")
        }
        let path = requestHead.uri
        guard path.hasPrefix(Self.servicePathPrefix) else {
            throw CallRejection.unknownServiceOrMethod
        }
        let method = String(path.dropFirst(Self.servicePathPrefix.count))
        guard !method.isEmpty, !method.contains("/") else {
            throw CallRejection.unknownServiceOrMethod
        }
        guard let framing = Framing.parse(requestHead.headers["content-type"].first) else {
            throw CallRejection.unsupportedContentType
        }
        if Self.streamingMethods.contains(method), framing == .binary {
            // Streaming always uses the text framing; reject the binary
            // framing explicitly instead of misreading the body.
            throw CallRejection.binaryStreamingRejected
        }
        // P3: the caller's ONE credential header, resolved to the asserted
        // login before any body byte is read. Zero or multiple values fail
        // with the same public answer as a wrong value.
        let presented = requestHead.headers[configuration.callerCredentialHeader]
        guard presented.count == 1,
              let assertedLogin = configuration.callerCredentials.assertedLogin(
                forPresented: presented.first ?? "")
        else {
            throw CallRejection.callerCredential
        }
        return ClassifiedCall(
            method: method, framing: framing, assertedLogin: assertedLogin)
    }

    // MARK: - Forwarding

    /// Forward one classified call upstream and drive the response sink.
    /// Runs on a per-request task; never blocks a cooperative thread.
    fileprivate func forward(
        _ call: ClassifiedCall,
        requestMessage: [UInt8],
        sink: GRPCWebResponseSink
    ) async {
        guard let upstream = stateLock.withLock({ upstreamClient }) else {
            await sink.respondTrailersOnly(
                GRPCWebTrailers(statusCode: Int(GRPCCore.RPCError.Code.unavailable.rawValue),
                                message: "The listener is stopped"))
            return
        }
        // The asserted metadata: the proxy credential and the asserted
        // login. NOTHING the client sent is forwarded (contract :118).
        var metadata = GRPCCore.Metadata()
        metadata.addString(configuration.proxyCredential, forKey: configuration.proxyCredentialMetadataKey)
        metadata.addString(call.assertedLogin, forKey: configuration.proxyCallerMetadataKey)

        var options = GRPCCore.CallOptions.defaults
        if !Self.streamingMethods.contains(call.method) {
            // Explicit per-call deadline for unary calls (the same rule the
            // session client applies); a watch stream carries none — it
            // lives until the server ends it or the browser disconnects.
            options.timeout = .seconds(30)
        }

        do {
            if call.method == "WatchJobs" {
                try await Self.forwardWatchJobs(
                    upstream.stub, requestMessage: requestMessage,
                    metadata: metadata, options: options, sink: sink)
            } else if let route = Self.unaryRoutes[call.method] {
                try await route(upstream.stub, requestMessage, metadata, options, sink)
            } else {
                // Classified as known at the head; unreachable unless the
                // table drifted. A typed transport rejection, no detail.
                await sink.respondTrailersOnly(
                    GRPCWebTrailers(
                        statusCode: Int(GRPCCore.RPCError.Code.unimplemented.rawValue),
                        message: "Unknown wiki.api.v1 method"))
            }
        } catch let rejection as CallRejection {
            await sink.respondTrailersOnly(
                GRPCWebTrailers(statusCode: rejection.statusCode, message: rejection.message))
        } catch let error as GRPCCore.RPCError {
            // Transport-synthesized upstream failure (connect refused,
            // deadline): trailers-only, no detail (contract :116).
            DebugLog.store("grpc-web: upstream transport failure: \(error)")
            await sink.respondTrailersOnly(
                GRPCWebTrailers(
                    statusCode: Int(error.code.rawValue),
                    message: error.message.isEmpty
                        ? "The application listener is unreachable" : error.message))
        } catch is CancellationError {
            // The HTTP client disconnected: the response loop exited and the
            // upstream call was cancelled with it. Nothing to answer.
        } catch {
            DebugLog.store("grpc-web: forwarding failed: \(error)")
            await sink.respondTrailersOnlyIfPossible(
                GRPCWebTrailers(
                    statusCode: Int(GRPCCore.RPCError.Code.unavailable.rawValue),
                    message: "The call could not be forwarded"))
        }
    }

    // MARK: Response handling

    /// The response-form rule (see the listener's doc comment): how a
    /// failure answers, decided from what the failure IS.
    static func answersWithBodyTrailerBlock(
        code: GRPCCore.RPCError.Code, hasDetails: Bool, headersCommitted: Bool
    ) -> Bool {
        if headersCommitted { return true }
        // Typed failures from a processed call answer with the body trailer
        // block; the admission rejection (UNAUTHENTICATED — fails before the
        // server processed any message) and every detail-less transport
        // failure answer trailers-only.
        return hasDetails && code != .unauthenticated
    }

    /// The rich status of one upstream failure, decoded from its metadata.
    /// `grpc-status-details-bin` arrives base64-decoded through the binary
    /// metadata API; exactly one value is meaningful.
    static func trailers(forError error: GRPCCore.RPCError) -> GRPCWebTrailers {
        // Iterate explicitly: BinaryValues is a sequence of byte arrays and
        // exactly one value is meaningful here.
        var detailBytes: [UInt8]?
        for value in error.metadata[binaryValues: "grpc-status-details-bin"] {
            if !value.isEmpty {
                detailBytes = value
                break
            }
        }
        return GRPCWebTrailers(
            statusCode: Int(error.code.rawValue),
            message: error.message,
            statusDetails: detailBytes)
    }

    /// Handle one unary upstream response: success writes one data frame
    /// and one trailers frame; a failure applies the response-form rule.
    private static func handleUnaryResponse<Reply: SwiftProtobuf.Message>(
        _ response: GRPCCore.ClientResponse<Reply>,
        sink: GRPCWebResponseSink
    ) async throws {
        switch response.accepted {
        case .success(let contents):
            // The unary contents' message is a Result: a success always
            // unwraps here (the failure arm is the `.failure` case below).
            let messageBytes: [UInt8] = try contents.message.get().serializedBytes()
            let trailers = GRPCWebTrailers(statusCode: 0)
            try await sink.respondUnary(
                messageBytes: messageBytes, trailers: trailers)
        case .failure(let error):
            let trailers = Self.trailers(forError: error)
            if Self.answersWithBodyTrailerBlock(
                code: error.code,
                hasDetails: trailers.statusDetails != nil,
                headersCommitted: sink.headCommitted) {
                try await sink.respondFailureWithTrailerBlock(trailers)
            } else {
                await sink.respondTrailersOnly(trailers)
            }
        }
    }

    // MARK: The unary route table

    private typealias UnaryForward = @Sendable (
        WikiAPIWikiApi.Client<HTTP2ClientTransport.Posix>,
        [UInt8], GRPCCore.Metadata, GRPCCore.CallOptions, GRPCWebResponseSink
    ) async throws -> Void

    /// One route per unary method: deserialize the request, call the
    /// generated client through its RESPONSE HANDLER (never the unary
    /// default, so the endpoint status and metadata ride the rich status
    /// bytes), and drive the sink inside the handler.
    private static func unaryRoute<Request: SwiftProtobuf.Message, Reply: SwiftProtobuf.Message>(
        _ method: @escaping @Sendable (
            WikiAPIWikiApi.Client<HTTP2ClientTransport.Posix>,
            GRPCCore.ClientRequest<Request>,
            GRPCProtobuf.ProtobufSerializer<Request>,
            GRPCProtobuf.ProtobufDeserializer<Reply>,
            GRPCCore.CallOptions,
            @Sendable @escaping (GRPCCore.ClientResponse<Reply>) async throws -> Void
        ) async throws -> Void
    ) -> UnaryForward {
        { stub, requestBytes, metadata, options, sink in
            let request = try Request(serializedBytes: requestBytes)
            try await method(
                stub,
                GRPCCore.ClientRequest(message: request, metadata: metadata),
                GRPCProtobuf.ProtobufSerializer<Request>(),
                GRPCProtobuf.ProtobufDeserializer<Reply>(),
                options
            ) { response in
                try await Self.handleUnaryResponse(response, sink: sink)
            }
        }
    }

    /// The streamed watch: response handler, data frames as they arrive,
    /// the trailers frame last — and the upstream call cancelled when the
    /// HTTP client disconnects (returning from the handler cancels the
    /// RPC).
    private static func forwardWatchJobs(
        _ stub: WikiAPIWikiApi.Client<HTTP2ClientTransport.Posix>,
        requestMessage: [UInt8],
        metadata: GRPCCore.Metadata,
        options: GRPCCore.CallOptions,
        sink: GRPCWebResponseSink
    ) async throws {
        let request = try WikiAPIWatchJobsRequest(serializedBytes: requestMessage)
        try await stub.watchJobs(
            request: GRPCCore.ClientRequest(message: request, metadata: metadata),
            serializer: GRPCProtobuf.ProtobufSerializer<WikiAPIWatchJobsRequest>(),
            deserializer: GRPCProtobuf.ProtobufDeserializer<WikiAPIJobEvent>(),
            options: options
        ) { response in
            switch response.accepted {
            case .failure(let error):
                // Rejected before any part: the response-form rule decides
                // (an admission rejection answers trailers-only with its
                // detail; anything else answers with the trailer block).
                let trailers = Self.trailers(forError: error)
                if Self.answersWithBodyTrailerBlock(
                    code: error.code,
                    hasDetails: trailers.statusDetails != nil,
                    headersCommitted: sink.headCommitted) {
                    try await sink.respondFailureWithTrailerBlock(trailers)
                } else {
                    await sink.respondTrailersOnly(trailers)
                }
            case .success(let contents):
                // The upstream committed its response headers: commit ours
                // now (no grpc-status), then stream data frames as they
                // arrive.
                try await sink.commitStreamingHead()
                var trailingMetadata: GRPCCore.Metadata?
                do {
                    for try await part in contents.bodyParts {
                        switch part {
                        case .message(let event):
                            let bytes: [UInt8] = try event.serializedBytes()
                            try await sink.writeStreamingDataFrame(bytes)
                        case .trailingMetadata(let metadata):
                            trailingMetadata = metadata
                        }
                    }
                    try await sink.finishStreamingBody(
                        trailers: GRPCWebTrailers(statusCode: 0))
                } catch let error as GRPCCore.RPCError {
                    // A failure after the upstream committed headers ends
                    // the body with the trailer block (the U43-follow-up
                    // form).
                    try await sink.finishStreamingBody(
                        trailers: Self.trailers(forError: error))
                    _ = trailingMetadata
                }
            }
        }
    }

    /// The unary route table: method name → forwarder.
    private static let unaryRoutes: [String: UnaryForward] = [
        "GetCapabilities": unaryRoute { stub, request, serializer, deserializer, options, onResponse in
            try await stub.getCapabilities(
                request: request, serializer: serializer, deserializer: deserializer,
                options: options, onResponse: onResponse)
        },
        "ListWikis": unaryRoute { stub, request, serializer, deserializer, options, onResponse in
            try await stub.listWikis(
                request: request, serializer: serializer, deserializer: deserializer,
                options: options, onResponse: onResponse)
        },
        "BeginUpload": unaryRoute { stub, request, serializer, deserializer, options, onResponse in
            try await stub.beginUpload(
                request: request, serializer: serializer, deserializer: deserializer,
                options: options, onResponse: onResponse)
        },
        "WriteUpload": unaryRoute { stub, request, serializer, deserializer, options, onResponse in
            try await stub.writeUpload(
                request: request, serializer: serializer, deserializer: deserializer,
                options: options, onResponse: onResponse)
        },
        "FinishUpload": unaryRoute { stub, request, serializer, deserializer, options, onResponse in
            try await stub.finishUpload(
                request: request, serializer: serializer, deserializer: deserializer,
                options: options, onResponse: onResponse)
        },
        "SubmitJob": unaryRoute { stub, request, serializer, deserializer, options, onResponse in
            try await stub.submitJob(
                request: request, serializer: serializer, deserializer: deserializer,
                options: options, onResponse: onResponse)
        },
        "FindSubmission": unaryRoute { stub, request, serializer, deserializer, options, onResponse in
            try await stub.findSubmission(
                request: request, serializer: serializer, deserializer: deserializer,
                options: options, onResponse: onResponse)
        },
        "ListJobs": unaryRoute { stub, request, serializer, deserializer, options, onResponse in
            try await stub.listJobs(
                request: request, serializer: serializer, deserializer: deserializer,
                options: options, onResponse: onResponse)
        },
        "GetJob": unaryRoute { stub, request, serializer, deserializer, options, onResponse in
            try await stub.getJob(
                request: request, serializer: serializer, deserializer: deserializer,
                options: options, onResponse: onResponse)
        },
        "CancelJob": unaryRoute { stub, request, serializer, deserializer, options, onResponse in
            try await stub.cancelJob(
                request: request, serializer: serializer, deserializer: deserializer,
                options: options, onResponse: onResponse)
        },
        "RetryJob": unaryRoute { stub, request, serializer, deserializer, options, onResponse in
            try await stub.retryJob(
                request: request, serializer: serializer, deserializer: deserializer,
                options: options, onResponse: onResponse)
        },
        "ListJobChanges": unaryRoute { stub, request, serializer, deserializer, options, onResponse in
            try await stub.listJobChanges(
                request: request, serializer: serializer, deserializer: deserializer,
                options: options, onResponse: onResponse)
        },
        "ListJobConflicts": unaryRoute { stub, request, serializer, deserializer, options, onResponse in
            try await stub.listJobConflicts(
                request: request, serializer: serializer, deserializer: deserializer,
                options: options, onResponse: onResponse)
        },
        "ResolveJobConflict": unaryRoute { stub, request, serializer, deserializer, options, onResponse in
            try await stub.resolveJobConflict(
                request: request, serializer: serializer, deserializer: deserializer,
                options: options, onResponse: onResponse)
        },
        "GetSource": unaryRoute { stub, request, serializer, deserializer, options, onResponse in
            try await stub.getSource(
                request: request, serializer: serializer, deserializer: deserializer,
                options: options, onResponse: onResponse)
        },
        "GetPage": unaryRoute { stub, request, serializer, deserializer, options, onResponse in
            try await stub.getPage(
                request: request, serializer: serializer, deserializer: deserializer,
                options: options, onResponse: onResponse)
        },
        "ListPages": unaryRoute { stub, request, serializer, deserializer, options, onResponse in
            try await stub.listPages(
                request: request, serializer: serializer, deserializer: deserializer,
                options: options, onResponse: onResponse)
        },
        "ReadContent": unaryRoute { stub, request, serializer, deserializer, options, onResponse in
            try await stub.readContent(
                request: request, serializer: serializer, deserializer: deserializer,
                options: options, onResponse: onResponse)
        },
    ]
}

// MARK: - The response sink

/// Writer backpressure between the NIO event loop and the forwarding task:
/// the task waits until the channel is writable before each write, and a
/// client disconnect wakes every waiter with `false` so the upstream call is
/// cancelled promptly.
// swiftlint:disable:next unchecked_sendable
final class GRPCWebWriteGate: @unchecked Sendable {

    struct ClientDisconnected: Error {}

    private let lock = NSLock()
    private var writable = true
    private var disconnected = false
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    /// Called from the event loop when writability changes.
    func setWritable(_ value: Bool) {
        lock.lock()
        writable = value
        let woken = value ? waiters : []
        waiters = []
        lock.unlock()
        for waiter in woken { waiter.resume(returning: true) }
    }

    /// Called from the event loop when the connection dies.
    func disconnect() {
        lock.lock()
        disconnected = true
        let woken = waiters
        waiters = []
        lock.unlock()
        for waiter in woken { waiter.resume(returning: false) }
    }

    /// Suspends until the channel is writable. Returns false when the client
    /// disconnected — the caller stops writing and cancels the upstream call.
    func waitUntilWritable() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            lock.lock()
            if disconnected {
                lock.unlock()
                continuation.resume(returning: false)
                return
            }
            if writable {
                lock.unlock()
                continuation.resume(returning: true)
                return
            }
            waiters.append(continuation)
            lock.unlock()
        }
    }
}

/// One HTTP response in flight: the head commitment, the frame writes, and
/// the writer backpressure. All mutable state is confined to the request's
/// ONE forwarding task (a single writer); the channel write API is
/// thread-safe by itself.
// swiftlint:disable:next unchecked_sendable
final class GRPCWebResponseSink: @unchecked Sendable {

    /// Whether the HTTP response head was written. The response-form rule
    /// reads this to decide between the trailers-only and the body trailer
    /// block forms.
    private(set) var headCommitted = false

    private let channel: Channel
    private let gate: GRPCWebWriteGate
    private let framing: GRPCWebListener.Framing
    /// Used only when the framing is text: one incremental pass over the
    /// response's whole byte stream.
    private var base64Encoder = Base64Codec.IncrementalEncoder()

    init(channel: Channel, gate: GRPCWebWriteGate, framing: GRPCWebListener.Framing) {
        self.channel = channel
        self.gate = gate
        self.framing = framing
    }

    // MARK: Unary responses (atomic: head + body in known sizes)

    /// A unary reply: one data frame, one trailers frame — the framing
    /// matches the request's. Commits the head with the exact content
    /// length the moment the upstream response (and with it the reply) is
    /// known.
    func respondUnary(messageBytes: [UInt8], trailers: GRPCWebTrailers) async throws {
        var body = GRPCWebFrame.dataFrame(payload: messageBytes).encoded()
        body.append(contentsOf: GRPCWebFrame.trailersFrame(block: trailers).encoded())
        if framing == .text {
            // The text framing's ONE base64 pass over the whole body.
            body = Array(Base64Codec.encodePadded(body).utf8)
        }
        try await writeHead(
            contentType: framing.contentType,
            contentLength: body.count,
            connectionClose: false,
            grpcFields: [])
        try await writeBody(body)
        try await endBody()
    }

    /// A typed failure that answers with the body trailer block (the U44
    /// form): response headers WITHOUT grpc-status, then the trailers frame.
    func respondFailureWithTrailerBlock(_ trailers: GRPCWebTrailers) async throws {
        var body = GRPCWebFrame.trailersFrame(block: trailers).encoded()
        if framing == .text {
            body = Array(Base64Codec.encodePadded(body).utf8)
        }
        try await writeHead(
            contentType: framing.contentType,
            contentLength: body.count,
            connectionClose: false,
            grpcFields: [])
        try await writeBody(body)
        try await endBody()
    }

    /// A trailers-only answer (the U46 form and every transport failure):
    /// the trailer fields ride the response HEADERS, no body follows.
    func respondTrailersOnly(_ trailers: GRPCWebTrailers) async {
        guard !headCommitted else {
            // Defensive: the head is out, so the block must go in the body.
            do { try await respondFailureWithTrailerBlock(trailers) } catch {
                DebugLog.store("grpc-web: trailers-only fallback failed: \(error)")
            }
            return
        }
        do {
            try await writeHead(
                contentType: framing.contentType,
                contentLength: 0,
                connectionClose: false,
                grpcFields: trailers.trailersOnlyHeaderFields())
            try await endBody()
        } catch {
            DebugLog.store("grpc-web: trailers-only response failed: \(error)")
        }
    }

    /// Like ``respondTrailersOnly``, but when the head is already committed
    /// (a streaming reply in flight) the failure ends the body instead.
    func respondTrailersOnlyIfPossible(_ trailers: GRPCWebTrailers) async {
        if headCommitted {
            do { try await finishStreamingBody(trailers: trailers) } catch {
                DebugLog.store("grpc-web: late failure response failed: \(error)")
            }
        } else {
            await respondTrailersOnly(trailers)
        }
    }

    // MARK: Streaming responses (chunked body, frames as they arrive)

    /// Commit the streaming head: no grpc-status, no content length — data
    /// frames follow as the upstream delivers them, the body ends with the
    /// trailers frame. The framing is ALWAYS text for streaming (the
    /// contract); the sink still honors the framing it was built with.
    func commitStreamingHead() async throws {
        try await writeHead(
            contentType: framing.contentType,
            contentLength: nil,
            connectionClose: true,
            grpcFields: [])
    }

    /// One data frame as it arrives.
    func writeStreamingDataFrame(_ messageBytes: [UInt8]) async throws {
        try await writeFrame(.dataFrame(payload: messageBytes))
    }

    /// The last body write: the trailers frame (and the text framing's
    /// final padded quantum), then the body ends — and the connection
    /// closes, because a streaming body's end is only observable at EOF
    /// (the head carries no length and the pipeline handler does not act
    /// on the response's `connection: close` alone).
    func finishStreamingBody(trailers: GRPCWebTrailers) async throws {
        try await writeFrame(.trailersFrame(block: trailers))
        if framing == .text {
            let tail = base64Encoder.finish()
            if !tail.isEmpty { try await writeBody(tail) }
        }
        try await endBody()
        await closeChannel()
    }

    private func closeChannel() async {
        guard await gate.waitUntilWritable() else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let promise = channel.eventLoop.makePromise(of: Void.self)
            promise.futureResult.whenComplete { _ in continuation.resume() }
            channel.close(promise: promise)
        }
    }

    // MARK: Internals

    private func writeFrame(_ frame: GRPCWebFrame) async throws {
        let bytes = frame.encoded()
        switch framing {
        case .binary:
            try await writeBody(bytes)
        case .text:
            // Incremental, complete 4-char groups only — the continuous
            // base64 stream over the whole body, exactly one pass.
            let text = base64Encoder.encode(bytes)
            if !text.isEmpty { try await writeBody(text) }
        }
    }

    private func writeHead(
        contentType: String,
        contentLength: Int?,
        connectionClose: Bool,
        grpcFields: [GRPCWebTrailerField]
    ) async throws {
        var headers = HTTPHeaders()
        headers.add(name: "content-type", value: contentType)
        for field in grpcFields { headers.add(name: field.name, value: field.value) }
        if let contentLength {
            headers.add(name: "content-length", value: String(contentLength))
        }
        if connectionClose {
            headers.add(name: "connection", value: "close")
        }
        let head = HTTPResponseHead(version: .http1_1, status: .ok, headers: headers)
        headCommitted = true
        try await write(.head(head))
    }

    private func writeBody(_ bytes: [UInt8]) async throws {
        guard await gate.waitUntilWritable() else {
            throw GRPCWebWriteGate.ClientDisconnected()
        }
        var buffer = ByteBufferAllocator().buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        try await write(.body(IOData.byteBuffer(buffer)))
    }

    private func endBody() async throws {
        guard await gate.waitUntilWritable() else {
            throw GRPCWebWriteGate.ClientDisconnected()
        }
        try await write(.end(nil))
    }

    private func write(_ part: HTTPServerResponsePart) async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            channel.writeAndFlush(part).whenComplete { result in
                switch result {
                case .success: continuation.resume()
                case .failure(let error): continuation.resume(throwing: error)
                }
            }
        }
    }
}

// MARK: - The connection handler

/// The per-connection HTTP/1.1 handler: classifies the request head BEFORE
/// any body byte (P3), decodes the body incrementally through the framing
/// codec, and forwards the call on its own task. A client disconnect cancels
/// the upstream call; the writer gate propagates NIO's writability as
/// backpressure into the upstream consumption.
///
/// Sendable because NIO touches a channel handler only on its channel's
/// event loop, and every mutable field here (`active`, `rejected`,
/// `forwardingTask`) is confined to that loop; `listener` and `gate` are
/// let-bound references to types that are Sendable themselves.
// swiftlint:disable:next unchecked_sendable
private final class GRPCWebConnectionHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    /// The per-request decode state (pipelining assistance serializes
    /// requests, so one is active at a time).
    private final class ActiveRequest {
        let call: GRPCWebListener.ClassifiedCall
        let framing: GRPCWebListener.Framing
        var frameDecoder: GRPCWebFrameDecoder
        /// Present only for the text framing.
        var base64Decoder: Base64Codec.IncrementalDecoder?
        var requestMessage: [UInt8]?
        var bodyBytes = 0

        init(call: GRPCWebListener.ClassifiedCall, maxMessageBytes: UInt64) {
            self.call = call
            self.framing = call.framing
            self.frameDecoder = GRPCWebFrameDecoder(maxFramePayloadBytes: maxMessageBytes)
            self.base64Decoder = call.framing == .text ? Base64Codec.IncrementalDecoder() : nil
        }
    }

    private let listener: GRPCWebListener?
    private let gate = GRPCWebWriteGate()
    private var forwardingTask: Task<Void, Never>?
    private var active: ActiveRequest?
    private var rejected = false

    init(listener: GRPCWebListener?) {
        self.listener = listener
    }

    func handlerAdded(context: ChannelHandlerContext) {
        listener?.register(connection: context.channel)
    }

    func channelInactive(context: ChannelHandlerContext) {
        listener?.unregister(connection: context.channel)
        // The HTTP client is gone: wake every writer (they must stop) and
        // cancel the upstream call.
        gate.disconnect()
        forwardingTask?.cancel()
        forwardingTask = nil
        context.fireChannelInactive()
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        gate.setWritable(context.channel.isWritable)
        context.fireChannelWritabilityChanged()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        DebugLog.store("grpc-web: connection error: \(error)")
        gate.disconnect()
        forwardingTask?.cancel()
        forwardingTask = nil
        context.close(promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            // One request at a time (pipelining assistance enforces this);
            // start a fresh classification.
            active = nil
            rejected = false
            guard let listener else {
                reject(
                    context: context,
                    GRPCWebListener.CallRejection.rejection(
                        .unavailable, "The listener is stopped"),
                    contentType: nil)
                rejected = true
                return
            }
            do {
                let call = try listener.classify(requestHead: head)
                active = ActiveRequest(call: call, maxMessageBytes: listener.configuration.maxMessageBytes)
            } catch let rejection as GRPCWebListener.CallRejection {
                DebugLog.store(
                    "grpc-web: rejected \(head.method) \(head.uri): \(rejection.message)")
                reject(context: context, rejection, contentType: nil)
                rejected = true
            } catch {
                DebugLog.store("grpc-web: classification failed: \(error)")
                reject(
                    context: context,
                    GRPCWebListener.CallRejection.rejection(
                        .internalError, "The request could not be classified"),
                    contentType: nil)
                rejected = true
            }

        case .body(let buffer):
            guard !rejected, let request = active else { return }
            // HTTPServerRequestPart's body part carries a ByteBuffer.
            decodeBodyChunk([UInt8](buffer.readableBytesView), request: request, context: context)

        case .end:
            guard !rejected else {
                // The rejection answered while the body was still arriving:
                // drop the rest and reset for the next request.
                active = nil
                return
            }
            guard let request = active else { return }
            finishAndForward(request: request, context: context)
        }
    }

    // MARK: Body decode (incremental; the body is never buffered whole)

    private func decodeBodyChunk(
        _ chunk: [UInt8], request: ActiveRequest, context: ChannelHandlerContext
    ) {
        request.bodyBytes += chunk.count
        if request.bodyBytes > Int(listener?.configuration.maxUnaryRequestBodyBytes ?? 0) {
            // The text framing inflates the body four thirds; the bound
            // accounts for it (Step 3 item 10).
            reject(context: context, .requestTooLarge, contentType: request.framing.contentType)
            rejected = true
            active = nil
            return
        }
        do {
            var bytes = chunk
            if request.base64Decoder != nil {
                var decoder = request.base64Decoder ?? Base64Codec.IncrementalDecoder()
                bytes = try decoder.decode(chunk)
                request.base64Decoder = decoder
            }
            var decoder = request.frameDecoder
            for frame in try decoder.decode(bytes) {
                switch frame.kind {
                case .data:
                    // Unary AND watch requests carry exactly one message.
                    guard request.requestMessage == nil else {
                        throw GRPCWebListener.CallRejection.rejection(
                            .invalidArgument, "A request carries exactly one message")
                    }
                    request.requestMessage = frame.payload
                case .trailers:
                    throw GRPCWebListener.CallRejection.rejection(
                        .invalidArgument, "A request carries no trailers")
                }
            }
            request.frameDecoder = decoder
        } catch let rejection as GRPCWebListener.CallRejection {
            reject(context: context, rejection, contentType: request.framing.contentType)
            rejected = true
            active = nil
        } catch let framingError as GRPCWebFramingError {
            reject(
                context: context,
                Self.rejection(for: framingError),
                contentType: request.framing.contentType)
            rejected = true
            active = nil
        } catch {
            DebugLog.store("grpc-web: request decode failed: \(error)")
            reject(
                context: context,
                GRPCWebListener.CallRejection.rejection(
                    .invalidArgument, "Malformed gRPC-Web request framing"),
                contentType: request.framing.contentType)
            rejected = true
            active = nil
        }
    }

    private static func rejection(for error: GRPCWebFramingError) -> GRPCWebListener.CallRejection {
        switch error {
        case .frameTooLarge:
            return .requestTooLarge
        default:
            return GRPCWebListener.CallRejection.rejection(
                .invalidArgument, "Malformed gRPC-Web request framing")
        }
    }

    private func finishAndForward(request: ActiveRequest, context: ChannelHandlerContext) {
        // The text framing's stream must be complete (padded final quantum).
        if let base64 = request.base64Decoder, !base64.isComplete {
            reject(
                context: context,
                GRPCWebListener.CallRejection.rejection(
                    .invalidArgument, "Malformed gRPC-Web request framing"),
                contentType: request.framing.contentType)
            active = nil
            return
        }
        guard let message = request.requestMessage else {
            reject(
                context: context,
                GRPCWebListener.CallRejection.rejection(
                    .invalidArgument, "A request carries exactly one message"),
                contentType: request.framing.contentType)
            active = nil
            return
        }
        let call = request.call
        let sink = GRPCWebResponseSink(
            channel: context.channel, gate: gate, framing: call.framing)
        let listener = self.listener
        active = nil
        forwardingTask = Task { [gate] in
            await listener?.forward(call, requestMessage: message, sink: sink)
            // Returning ends the response; the next request may proceed.
            _ = gate
        }
    }

    // MARK: Rejections (transport failures: trailers-only, never a detail)

    private func reject(
        context: ChannelHandlerContext,
        _ rejection: GRPCWebListener.CallRejection,
        contentType: String?
    ) {
        let trailers = GRPCWebTrailers(
            statusCode: rejection.statusCode, message: rejection.message)
        var headers = HTTPHeaders()
        headers.add(name: "content-type", value: contentType ?? "application/grpc-web+proto")
        for field in trailers.trailersOnlyHeaderFields() {
            headers.add(name: field.name, value: field.value)
        }
        headers.add(name: "content-length", value: "0")
        let head = HTTPResponseHead(version: .http1_1, status: .ok, headers: headers)
        context.writeAndFlush(wrapOutboundOut(.head(head)), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }
}
#endif
