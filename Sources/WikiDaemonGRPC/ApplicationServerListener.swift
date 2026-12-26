#if os(macOS)
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import WikiFSTypes

/// The application-server listener (Phase 4, plans/single-application-api.md):
/// a TCP server bound to loopback that mounts ONLY the `wiki.api.v1` read
/// service — never the app–daemon service. TLS ends at the trusted proxy in
/// front of this listener (a deployment concern, not part of this task), so
/// the transport here is plaintext HTTP/2 and every request is admitted by
/// the ``TrustedProxyAuthenticator`` the mounted provider carries.
///
/// The same `WikiApiServiceProvider` instance shape serves both listeners
/// (D10): transport-specific authentication — the Unix socket's session
/// bearer vs the proxy credential + identity assertion — resolves in front
/// of one shared authorization path.
///
/// Lifecycle mirrors ``DaemonGRPCListener``: `start()` binds and serves once
/// (a second start fails typed), ``waitUntilServing(timeout:)`` resolves when
/// the OS reports the bound address (bind failures surface immediately), and
/// ``stop()`` is the terminal teardown. Port exclusivity comes from the bind
/// itself: an address already in use fails the serve loop and surfaces
/// through the readiness probe — no guard file is taken.
///
/// All I/O runs on the transport's event loop group; nothing here parks a
/// cooperative thread.
// All mutable state (lifecycle phase, serving task, discovered port) is
// covered by `stateLock`; the failure box carries its own lock.
// swiftlint:disable:next unchecked_sendable
public final class ApplicationServerListener: @unchecked Sendable {

    /// Deployment configuration. The contract fixes the listener to loopback:
    /// the proxy in front terminates TLS and forwards to this address.
    public struct Configuration: Sendable {

        /// The loopback interface the listener binds (IPv4 127.0.0.1 by
        /// default). The contract says the server listens on loopback.
        public var host: String

        /// The TCP port to bind; 0 lets the OS choose an ephemeral port
        /// (used by tests; the bound port is discoverable through
        /// ``ApplicationServerListener/listeningPort()``).
        public var port: UInt16

        /// The declared transport bound for one encoded message (the
        /// contract's 4 MiB limit, shared with the socket listener).
        public static let defaultMaxMessageBytes = UInt64(DaemonGRPCListener.maxMessageBytes)

        /// The documented default deployment: loopback, caller-chosen port.
        public init(host: String = "127.0.0.1", port: UInt16 = 0) {
            self.host = host
            self.port = port
        }
    }

    private enum LifecycleState {
        case initialized
        case running
        case stopped
    }

    public let configuration: Configuration

    private let wikiAPIProvider: WikiApiServiceProvider
    /// Set in `start()`; read by ``listeningPort()`` and the readiness probe.
    private var transport: HTTP2ServerTransport.Posix?
    private let servingProbeInterval: Duration

    private let stateLock = NSLock()
    private var state: LifecycleState = .initialized
    private var serverTask: Task<Void, Never>?
    /// The OS-assigned port, recorded once the readiness probe resolves the
    /// bound address (differs from the configured port when it was 0).
    private var listeningPortValue: UInt16?
    /// The serving task's failure (e.g. bind error), stored by the task and
    /// read by the readiness probe.
    private let serverFailure = FailureBox()

    /// Lock-backed one-slot error carrier between the serving task and the
    /// readiness probe (first failure wins). Same shape as the socket
    /// listener's box; kept private so the two listeners stay independent.
    // The single failure slot is covered by `lock`.
    // swiftlint:disable:next unchecked_sendable
    private final class FailureBox: @unchecked Sendable {
        private let lock = NSLock()
        private var failure: (any Error)?

        func set(_ error: any Error) {
            lock.lock()
            if failure == nil { failure = error }
            lock.unlock()
        }

        func get() -> (any Error)? {
            lock.lock()
            defer { lock.unlock() }
            return failure
        }
    }

    /// A clean serve-loop exit, recorded in the failure box so isServing
    /// reflects ANY exit path, not just throws.
    private struct ServeExit: Error {}

    public init(
        configuration: Configuration,
        wikiAPIProvider: WikiApiServiceProvider
    ) {
        self.configuration = configuration
        self.wikiAPIProvider = wikiAPIProvider
        self.servingProbeInterval = .milliseconds(20)
    }

    deinit {
        serverTask?.cancel()
    }

    /// Binds and starts serving. Once-only. The serve loop runs on the
    /// transport's event loop; readiness is reported by
    /// ``waitUntilServing(timeout:)``.
    public func start() throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        switch state {
        case .running:
            throw DaemonGRPCSocketError.serverAlreadyStarted
        case .stopped:
            throw DaemonGRPCSocketError.serverStopped
        case .initialized:
            break
        }

        // Plaintext loopback HTTP/2: TLS ends at the trusted proxy in front
        // (contract "Transport → Trusted proxy"). The transport default
        // enforces the declared 4 MiB message bound.
        let transport = HTTP2ServerTransport.Posix(
            address: .ipv4(host: configuration.host, port: Int(configuration.port)),
            transportSecurity: .plaintext)
        // ONLY the wiki.api.v1 service: the app–daemon service never leaves
        // the Unix socket (D3/D10).
        let server = GRPCServer(transport: transport, services: [wikiAPIProvider])
        let failureBox = serverFailure
        let task = Task<Void, Never> {
            do {
                try await server.serve()
            } catch {
                // start() returns before bind completes; the probe reads
                // this failure (e.g. EADDRINUSE) instead of waiting out its
                // budget.
                failureBox.set(error)
            }
            // A CLEAN serve exit is recorded too: isServing must go false
            // when the loop stops for ANY reason.
            failureBox.set(ServeExit())
        }
        self.transport = transport
        serverTask = task
        state = .running
    }

    /// Wait until the OS reports the bound address (or fail with the serve
    /// task's error — e.g. EADDRINUSE — or a typed timeout). On success the
    /// OS-assigned port becomes ``listeningPort()``'s answer.
    public func waitUntilServing(timeout: Duration) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            // Surface a serving-task failure (bind error) immediately.
            if let failure = serverFailure.get() { throw failure }
            // The transport's listeningAddress resolves once bound and
            // throws once the transport is gone; bound it to a short probe
            // budget so a wedged await cannot park this task past the
            // deadline loop.
            if let port = await Self.bounded(timeout: .milliseconds(200), probe: { [transport] in
                try await transport?.listeningAddress.ipv4?.port
            }) {
                stateLock.withLock { listeningPortValue = UInt16(port) }
                return
            }
            // A cancelled sleep only shortens the next check; the deadline
            // loop is the actual bound.
            // swiftlint:disable:next silent_try_optional
            try? await Task.sleep(for: servingProbeInterval)
        }
        throw AppDaemonFailure(
            code: .unavailable,
            message: "application-api endpoint did not become ready within \(timeout)")
    }

    /// The OS-assigned TCP port, or nil before the listener is known bound.
    /// Differs from the configured port only when configuration used 0.
    public func listeningPort() -> UInt16? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return listeningPortValue
    }

    /// True while the listener is in the `.running` state AND the serving
    /// task has not recorded a failure or a clean exit.
    public var isServing: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return state == .running && serverFailure.get() == nil
    }

    /// Terminal teardown: stop accepting and join the serve loop's exit.
    /// Idempotent AND joinable — concurrent stoppers await the same task.
    public func stop() async {
        let task: Task<Void, Never>? = stateLock.withLock {
            guard state == .running else { return nil }
            state = .stopped
            let serving = serverTask
            serverTask = nil
            return serving
        }
        task?.cancel()
        _ = await task?.result
        stateLock.withLock { transport = nil }
    }

    // MARK: - Helpers

    /// Await `probe` under a hard budget: a wedged probe yields nil instead
    /// of parking the caller (the deadline loop above remains the bound).
    private static func bounded(
        timeout: Duration, probe: @escaping @Sendable () async throws -> Int?
    ) async -> Int? {
        await withTaskGroup(of: Int?.self) { group in
            group.addTask {
                // swiftlint:disable:next silent_try_optional
                try? await probe()
            }
            group.addTask {
                // swiftlint:disable:next silent_try_optional
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
#endif
