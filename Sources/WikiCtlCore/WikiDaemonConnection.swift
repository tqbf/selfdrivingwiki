#if os(macOS)
import Foundation
import WikiFSCore
import WikiDaemonContract

/// Connection states for the wikid daemon. Drives the menu-bar icon badge
/// and the in-app disconnected/reconnected banner. All transitions are logged
/// via `DebugLog.store`. See `plans/daemon-health.md` (#878).
public enum DaemonConnectionState: String, Sendable, Equatable {
    /// The daemon responded to the last health probe (or the initial connect).
    case connected
    /// The daemon is unreachable — either the XPC connection was invalidated
    /// (daemon died) or a health ping failed. There is no local engine to
    /// fall back to; queue activity surfaces its unavailable state.
    case disconnected
    /// A reconnect attempt is in flight (between a failed probe and the next
    /// one). The app holds no local fallback while reconnecting.
    case reconnecting
}

/// Thread-safe single-resume wrapper for a `CheckedContinuation`. The first
/// call to ``resume(_:_:)`` wins; subsequent calls are no-ops.
///
/// Used by ``WikiDaemonConnection.healthCheck(timeout:)`` where the XPC reply,
/// the XPC error handler, and a timeout can all race — only the first should
/// resume the continuation. Internal `NSLock` makes it genuinely thread-safe,
/// justifying `@unchecked Sendable`.
// NSLock protects the only mutable field and each continuation resumes at most once.
// swiftlint:disable:next unchecked_sendable
private final class ContinuationResumeBox: @unchecked Sendable {
    private var resumed = false
    private let lock = NSLock()

    func resume<T, E>(
        _ result: Result<T, E>,
        _ continuation: CheckedContinuation<T, E>
    ) where T: Sendable, E: Error & Sendable {
        lock.lock()
        let shouldResume = !resumed
        resumed = true
        lock.unlock()
        if shouldResume {
            continuation.resume(with: result)
        }
    }
}

/// Thin XPC client for the `wikid` daemon. Connects via the XPC service name
/// (resolves to `Contents/XPCServices/wikid.xpc` in the app bundle);
/// `NSXPCConnection` auto-launches the XPC service on first use — no
/// LaunchAgent, no launchctl.
///
/// The connection carries the daemon's narrowed XPC surface:
/// gRPC endpoint admission (``grpcAdmission``) and the signed-extractor
/// probe (``runSignedExtractorProbe``). The health check probes the
/// admitted gRPC path, and every workload rides the gRPC session — see
/// ``DaemonGRPCSession`` and `plans/app-daemon-wire-contract.md`.
///
/// `@unchecked Sendable`: `NSXPCConnection` is thread-safe for proxy access
/// (Apple's XPC APIs are designed for concurrent use), and `connection` is an
/// immutable `let`.
public final class WikiDaemonConnection: @unchecked Sendable {

    /// The XPC service name — must match the `CFBundleIdentifier` in the
    /// wikid.xpc Info.plist, which `build.sh` writes from the same resolved
    /// value. Per-developer (see ``WikiIdentifiers/daemonServiceID``): the
    /// daemon needs its own explicit App ID to carry the App Group + keychain
    /// entitlements, and App IDs are globally unique across App Store Connect,
    /// so this cannot be a shared constant.
    ///
    /// `WIKI_DAEMON_SERVICE_NAME` overrides it for standalone drivers (the
    /// signed smoke): an app-bundled XPC service label resolves only for the
    /// containing app on current macOS, so a non-app driver must target a
    /// launchd agent that advertises the same mach service.
    public static let serviceName =
        ProcessInfo.processInfo.environment["WIKI_DAEMON_SERVICE_NAME"]
        ?? WikiIdentifiers.daemonServiceID

    private let connection: NSXPCConnection

    init(connection: NSXPCConnection) {
        self.connection = connection
    }

    /// Connect to the daemon as an **embedded XPC service** bundled in
    /// `Contents/XPCServices/wikid.xpc`. macOS launches the service on demand
    /// when the connection is resumed and terminates it when the app quits —
    /// no LaunchAgent or `launchctl` needed.
    public static func connect() throws -> WikiDaemonConnection {
        let connection = NSXPCConnection(serviceName: serviceName)
        connection.remoteObjectInterface = NSXPCInterface(with: WikiDaemonProtocol.self)
        connection.resume()
        return WikiDaemonConnection(connection: connection)
    }

    // MARK: - Health & invalidation (#878)

    /// Probe the daemon's gRPC path with a full session bootstrap: XPC
    /// admission over THIS connection (``grpcAdmission``) → channel connect
    /// → exchange → capabilities check. Returns `true` if the admitted gRPC
    /// path answered within `timeout`, `false` if the XPC connection was
    /// invalidated, the admission or handshake failed, or the probe timed
    /// out. A daemon whose XPC service is up but whose gRPC path is down
    /// therefore reports unhealthy — gRPC is what every workload uses.
    ///
    /// While no session has been admitted yet, the probe bootstraps one on
    /// this same connection (the admission is per-connection and idempotent
    /// within its bootstrap window), so pre-admission probing works exactly
    /// as before.
    ///
    /// The bootstrap runs in a detached child raced against the caller's
    /// `timeout`; the first side to fire resumes a single continuation and
    /// the others are no-ops via `ContinuationResumeBox`, so the method
    /// always returns within `timeout` even when the mach service is wedged
    /// or the gRPC channel hangs (#884 discipline: never a task group — it
    /// would wait for the wedged child past the bound).
    public func healthCheck(timeout: TimeInterval = 5) async -> Bool {
        let box = ContinuationResumeBox()

        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            // Timeout — fires if the daemon never answers (no mach service
            // registered, or a hung gRPC channel). This guarantees the
            // method always returns within `timeout`.
            let timeoutTask = Task.detached(priority: .userInitiated) {
                do {
                    try await Task.sleep(for: .seconds(timeout))
                    box.resume(.success(false), cont)
                } catch is CancellationError {
                    // The probe completed before the timeout fired.
                } catch {
                    DebugLog.store("WikiDaemonConnection.healthCheck timeout task failed unexpectedly: \(error)")
                }
            }

            func finish(_ value: Bool) {
                timeoutTask.cancel()
                box.resume(.success(value), cont)
            }

            Task.detached(priority: .userInitiated) { [connection = self] in
                do {
                    let client = try await DaemonGRPCSession.bootstrap(connection: connection)
                    client.close()
                    finish(true)
                } catch {
                    DebugLog.store(
                        "WikiDaemonConnection.healthCheck: gRPC bootstrap probe failed: \(error)")
                    finish(false)
                }
            }
        }
    }

    /// Install an invalidation handler on the underlying `NSXPCConnection`.
    /// Fires when the daemon process exits (crash, quit, launchd unload) —
    /// the app uses this to surface the disconnected state in the UI
    /// (#878 BLOCKER 1.4 + MEDIUM 2).
    ///
    /// Only one handler may be set per connection (XPC replaces the prior one).
    /// The handler is `@Sendable` (fires on an XPC-internal queue); callers that
    /// need main-actor isolation must hop themselves.
    public func setInvalidationHandler(_ handler: @escaping @Sendable () -> Void) {
        connection.invalidationHandler = handler
    }

    /// Install an interruption handler on the underlying `NSXPCConnection`.
    /// Fires when the daemon *process* dies but the connection remains usable —
    /// launchd auto-relaunches the mach service on the next message, so the
    /// SAME connection transparently reconnects to a FRESH daemon instance.
    /// Unlike invalidation, interruption is not terminal, so the app must NOT
    /// tear down; instead it re-establishes per-process state on the new
    /// daemon instance's gRPC session (admission, event streams).
    ///
    /// Only one handler may be set per connection (XPC replaces the prior one).
    /// The handler is `@Sendable` (fires on an XPC-internal queue); callers that
    /// need main-actor isolation must hop themselves.
    public func setInterruptionHandler(_ handler: @escaping @Sendable () -> Void) {
        connection.interruptionHandler = handler
    }

    /// Invalidate the connection explicitly (e.g. before building a new one
    /// for a reconnect attempt).
    public func invalidate() {
        connection.invalidate()
    }

    // MARK: - gRPC endpoint admission (plans/app-daemon-wire-contract.md)

    /// Ask the daemon to admit THIS connection to its gRPC endpoint. Returns
    /// the versioned reply; `endpointAvailable == false` means the client
    /// stays on XPC. Never logs the bootstrap credential.
    public func grpcAdmission(
        timeout: Duration = .seconds(15)
    ) async throws -> DaemonGRPCAdmissionReply {
        let requestData = try JSONEncoder().encode(DaemonGRPCAdmissionRequest())
        let box = ContinuationResumeBox()
        let replyData = try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Data, Error>) in
            let timeoutTask = Task.detached(priority: .userInitiated) {
                do {
                    try await Task.sleep(for: timeout)
                    box.resume(.failure(WikiDaemonError.connectionFailed), continuation)
                } catch is CancellationError {
                    // The XPC reply or error handler completed first.
                } catch {
                    DebugLog.store("grpcAdmission: timeout task failed: \(error)")
                    box.resume(.failure(WikiDaemonError.connectionFailed), continuation)
                }
            }
            func finish(_ result: Result<Data, Error>) {
                timeoutTask.cancel()
                box.resume(result, continuation)
            }
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                DebugLog.store("grpcAdmission: XPC failed: \(error)")
                finish(.failure(WikiDaemonError.connectionFailed))
            }
            guard let daemon = proxy as? WikiDaemonProtocol else {
                finish(.failure(WikiDaemonError.connectionFailed))
                return
            }
            daemon.grpcAdmission(request: requestData) { data in
                finish(.success(data))
            }
        }
        let reply = try JSONDecoder().decode(DaemonGRPCAdmissionReply.self, from: replyData)
        guard reply.version == DaemonGRPCAdmissionWire.currentVersion else {
            throw WikiDaemonError.unexpectedReply
        }
        return reply
    }

    // MARK: - Signed extractor probe

    /// Run the signed production-service extractor boundary probe.
    public func runSignedExtractorProbe(
        _ request: SignedWikiDExtractorProbeRequest,
        timeout: Duration = .seconds(15)
    ) async throws -> SignedWikiDExtractorProbeReply {
        let requestData = try JSONEncoder().encode(request)
        let box = ContinuationResumeBox()
        let replyData = try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Data, Error>) in
            let timeoutTask = Task.detached(priority: .userInitiated) {
                do {
                    try await Task.sleep(for: timeout)
                    box.resume(.failure(WikiDaemonError.connectionFailed), continuation)
                } catch is CancellationError {
                    // The XPC reply or error handler completed first.
                } catch {
                    DebugLog.store("runSignedExtractorProbe: timeout task failed: \(error)")
                    box.resume(.failure(WikiDaemonError.connectionFailed), continuation)
                }
            }
            func finish(_ result: Result<Data, Error>) {
                timeoutTask.cancel()
                box.resume(result, continuation)
            }
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                DebugLog.store("runSignedExtractorProbe: XPC failed: \(error)")
                finish(.failure(WikiDaemonError.connectionFailed))
            }
            guard let daemon = proxy as? WikiDaemonProtocol else {
                finish(.failure(WikiDaemonError.connectionFailed))
                return
            }
            daemon.runSignedExtractorProbe(request: requestData) { data in
                finish(.success(data))
            }
        }
        do {
            return try JSONDecoder().decode(SignedWikiDExtractorProbeReply.self, from: replyData)
        } catch {
            DebugLog.store("runSignedExtractorProbe: malformed XPC reply: \(error)")
            throw WikiDaemonError.unexpectedReply
        }
    }
}
#endif
