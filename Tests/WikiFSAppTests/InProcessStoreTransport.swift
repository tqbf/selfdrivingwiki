#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiCtlCore
import WikiFSCore
@testable import wikid

/// In-process store transport for tests (the former production
/// `XPCStoreTransport`, reduced to its invoker seam): one `.store`-family
/// round trip per call routed through the fixture daemon's store-op handler
/// (the same `DaemonStoreCommandExecutor` path the gRPC store transport
/// serves), replying with the SAME `DaemonDomainReply` envelope bytes.
///
/// Every call races the reply against the timeout — a test stub that never
/// replies (the daemon-down shape) gets a typed `deadlineExceeded` instead
/// of a hang.
struct InProcessStoreTransport: RemoteWikiStoreTransport {
    /// One store op: the request's wiki id, the envelope payload, and the
    /// reply closure the harness invokes exactly once (or never, for
    /// daemon-down fault injection).
    let invoker: @Sendable (
        _ wikiID: String,
        _ request: Data,
        _ reply: @escaping @Sendable (Data) -> Void
    ) -> Void
    let timeout: TimeInterval

    init(
        invoker: @escaping @Sendable (
            _ wikiID: String,
            _ request: Data,
            _ reply: @escaping @Sendable (Data) -> Void
        ) -> Void,
        timeout: TimeInterval = 20
    ) {
        self.invoker = invoker
        self.timeout = timeout
    }

    var connectionIdentifier: String? { nil }

    func send(
        _ request: DaemonDomainRequest
    ) async throws -> DaemonDomainReply {
        let payload = try Self.requirePayload(request)
        // The selector carries the wiki scoping as its first argument (the
        // executor validates it against the request's own wikiID), so the
        // wiki id decodes from the store request the store already encoded.
        let storeRequest: DaemonStoreRequest
        do {
            storeRequest = try DaemonStoreWire.decodeRequest(payload)
        } catch {
            throw RemoteStoreClientError.malformedReply(
                "\(request.operation) request payload was not a decodable "
                    + "store request: " + String(describing: error))
        }
        let replyData = try await invokeSelector(
            wikiID: storeRequest.wikiID,
            request: payload,
            operation: request.operation)
        let domainReply: DaemonDomainReply
        do {
            domainReply = try JSONDecoder().decode(DaemonDomainReply.self, from: replyData)
        } catch {
            throw RemoteStoreClientError.malformedReply(
                "\(request.operation) reply envelope decode failed: "
                    + String(describing: error))
        }
        return domainReply
    }

    /// One round trip: race the harness reply against the timeout — the
    /// first side to finish resumes, the rest are no-ops (the
    /// `ContinuationResumeBox` discipline).
    private func invokeSelector(
        wikiID: String, request: Data, operation: String
    ) async throws -> Data {
        let box = ReplyResumeBox()
        return try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Data, Error>) in
            let timeoutTask = Task.detached(priority: .userInitiated) {
                do {
                    try await Task.sleep(for: .seconds(self.timeout))
                    box.resume(
                        .failure(RemoteStoreClientError.deadlineExceeded(
                            operation: operation, seconds: self.timeout)),
                        continuation)
                } catch is CancellationError {
                    // The reply completed before the timeout fired.
                } catch {
                    box.resume(
                        .failure(RemoteStoreClientError.daemonUnavailable(
                            "store transport timeout task failed: "
                                + String(describing: error))),
                        continuation)
                }
            }
            @Sendable func finish(_ result: Result<Data, Error>) {
                timeoutTask.cancel()
                box.resume(result, continuation)
            }
            invoker(wikiID, request) { replyData in
                finish(.success(replyData))
            }
        }
    }

    private static func requirePayload(
        _ request: DaemonDomainRequest
    ) throws -> Data {
        guard let payload = request.payload, !payload.isEmpty else {
            throw RemoteStoreClientError.malformedReply(
                "\(request.operation) request carried no payload")
        }
        return payload
    }
}

/// Thread-safe single-resume wrapper (the `WikiDaemonConnection`
/// `ContinuationResumeBox` discipline, file-local): the harness reply and
/// the timeout can race — only the first resumes.
// NSLock protects the only mutable field and each continuation resumes at
// most once.
// swiftlint:disable:next unchecked_sendable
private final class ReplyResumeBox: @unchecked Sendable {
    private var resumed = false
    private let lock = NSLock()

    func resume(
        _ result: Result<Data, Error>,
        _ continuation: CheckedContinuation<Data, Error>
    ) {
        lock.lock()
        let shouldResume = !resumed
        resumed = true
        lock.unlock()
        if shouldResume {
            continuation.resume(with: result)
        }
    }
}
#endif

/// Test shim for the store leg of the removed XPC exporter: routes one
/// store op through the fixture daemon's executor exactly as the former
/// `WikiDaemonExporter.storeOperation` handler did (same envelope bytes,
/// same executor; the sink-registration correlation is gone with the dead
/// XPC workload surface). Suites that only need a store-op transport hold
/// this instead of constructing an exporter.
struct FixtureStoreExporter {
    let daemon: WikiDaemon

    func storeOperation(
        _ wikiID: String, request: Data, reply: @escaping @Sendable (Data) -> Void
    ) {
        Task {
            reply(await daemon.storeOperationData(wikiID: wikiID, request: request))
        }
    }
}
