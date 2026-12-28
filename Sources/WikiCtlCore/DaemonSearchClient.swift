#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiFSCore

/// One request/reply round trip to the daemon's search endpoint. `reply`
/// fires exactly once — with the daemon's JSON-encoded `SearchRPCReply`, or
/// with a failure when the transport died before any reply (the daemon's own
/// query failures arrive AS replies carrying a `SearchRPCError`). This
/// closure is ``DaemonSearchClient``'s injection seam.
public typealias DaemonSearchTransport = @Sendable (
    _ request: Data,
    _ reply: @escaping @Sendable (Result<Data, any Error>) -> Void
) -> Void

/// Resume-once carrier for one daemon search reply (#1428 pattern, same as
/// `DaemonXPCReplyBox` behind the former XPC workload client): the reply, a
/// timeout, or a cancellation settles the box exactly once; stragglers are
/// absorbed.
// NSLock protects the only mutable field and each continuation resumes at most once.
// swiftlint:disable:next unchecked_sendable
private final class SearchReplyBox: @unchecked Sendable {

    private enum Payload {
        case idle
        case waiting(CheckedContinuation<Data, Error>)
        case settled(Result<Data, Error>)
    }

    private let lock = NSLock()
    private var payload: Payload

    init() {
        self.payload = .idle
    }

    func fulfill(_ data: Data) {
        settle(.success(data))
    }

    func fail(_ error: Error) {
        settle(.failure(error))
    }

    /// Every settle path ends in `.settled` — the terminal state — so a
    /// duplicate reply can never reinstall a live payload or double-resume.
    private func settle(_ result: Result<Data, Error>) {
        lock.lock()
        let continuation: CheckedContinuation<Data, Error>?
        switch payload {
        case .idle:
            payload = .settled(result)
            continuation = nil
        case .waiting(let waiting):
            payload = .settled(result)
            continuation = waiting
        case .settled:
            continuation = nil
        }
        lock.unlock()
        continuation?.resume(with: result)
    }

    /// Wait for the reply. Task cancellation releases the box with
    /// `CancellationError` so the timeout group always finishes.
    func wait() async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                lock.lock()
                switch payload {
                case .idle:
                    payload = .waiting(continuation)
                    lock.unlock()
                case .settled(let result):
                    lock.unlock()
                    continuation.resume(with: result)
                case .waiting:
                    // One box serves one reply and one waiter; a second
                    // waiter is a caller bug — fail it, never double-resume.
                    lock.unlock()
                    continuation.resume(throwing: DaemonXPCError.unexpectedReply)
                }
            }
        } onCancel: {
            fail(CancellationError())
        }
    }
}

/// Async client for the daemon's unified search + autocomplete endpoint over
/// an injected transport — the standalone CLI's Tantivy leg rides the
/// daemon's local search socket (`CLITantivyLegResolver`). The daemon is the
/// sole index owner; every search/autocomplete is one timed round trip.
///
/// The former XPC connection backend was removed with the dead XPC workload
/// surface; the app's search leg is `GRPCSearchServices` on the admitted
/// gRPC session.
///
/// Callers pass a `WikiID`, a query, optional `TantivyDocumentKind` filters,
/// and a limit, and get `[TantivyShadowSearchResult]` — or a thrown error:
/// ``DaemonXPCError/timeout`` (no reply in time), ``DaemonXPCError/failure(_:)``
/// (the daemon answered with a `SearchRPCError`, formatted `"<code>: <message>"`),
/// or ``DaemonXPCError/unexpectedReply`` (malformed reply, wrong version, or a
/// hit naming an unknown kind). Transport failures rethrow as-is.
//
// The backend and timeout are immutable Sendable values.
public final class DaemonSearchClient: Sendable {

    /// Production bound for one search round trip — shared with the daemon's
    /// other per-call bounds so every daemon call documents one worst case.
    public static let defaultTimeout: TimeInterval = 30

    private let transport: DaemonSearchTransport
    private let timeout: TimeInterval

    /// Create a client over an injected transport. Tests inject a fake here
    /// so fault-injection scenarios never touch a real socket.
    ///
    /// - Parameter timeout: per-call reply bound in seconds; tests inject a
    ///   short value, production callers use ``defaultTimeout``.
    public init(transport: @escaping DaemonSearchTransport, timeout: TimeInterval = DaemonSearchClient.defaultTimeout) {
        self.transport = transport
        self.timeout = timeout
    }

    // MARK: - Public API

    /// Search the daemon's index for one wiki. `kinds` filters the hit kinds
    /// (empty = all kinds). Hits arrive best-first in the daemon's rank order.
    public func search(
        wikiID: WikiID,
        query: String,
        kinds: [TantivyDocumentKind] = [],
        limit: Int = 20
    ) async throws -> [TantivyShadowSearchResult] {
        let kindNames = kinds.map(\.rawValue)
        let request = SearchRPCRequest(
            wikiID: wikiID.rawValue,
            operation: .search(
                query: query,
                kinds: kindNames.isEmpty ? nil : kindNames,
                limit: limit))
        return try decodeHits(try await send(request))
    }

    /// Autocomplete against the daemon's index for one wiki. `distance` is the
    /// fuzzy edit distance. Mirrors the `SearchServices.autocomplete` shape.
    public func autocomplete(
        wikiID: WikiID,
        partial: String,
        kinds: Set<TantivyDocumentKind> = [],
        distance: Int = 2,
        limit: Int = 8
    ) async throws -> [TantivyShadowSearchResult] {
        // Sorted so the encoded request is deterministic for a given input.
        let kindNames = kinds.map(\.rawValue).sorted()
        let request = SearchRPCRequest(
            wikiID: wikiID.rawValue,
            operation: .autocomplete(
                partial: partial,
                kinds: kindNames.isEmpty ? nil : kindNames,
                distance: distance,
                limit: limit))
        return try decodeHits(try await send(request))
    }

    // MARK: - Round trip

    /// Encode, send through the transport, await the reply under the timeout.
    private func send(_ request: SearchRPCRequest) async throws -> Data {
        let requestData = try SearchRPCWire.encode(request)
        let box = SearchReplyBox()
        transport(requestData) { result in
            switch result {
            case .success(let data): box.fulfill(data)
            case .failure(let error): box.fail(error)
            }
        }
        return try await withTimeout {
            try await box.wait()
        }
    }

    /// Race the reply wait against the timeout.
    private func withTimeout<T: Sendable>(
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let timeout = timeout
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                throw DaemonXPCError.timeout
            }
            guard let result = try await group.next() else {
                throw DaemonXPCError.unexpectedReply
            }
            group.cancelAll()
            return result
        }
    }

    /// Decode the reply envelope and map hits to typed results. A reply with
    /// neither hits nor error is malformed, not an empty success.
    private func decodeHits(_ data: Data) throws -> [TantivyShadowSearchResult] {
        let reply: SearchRPCReply
        do {
            reply = try JSONDecoder().decode(SearchRPCReply.self, from: data)
        } catch {
            DebugLog.store("DaemonSearchClient: malformed search reply: \(error)")
            throw DaemonXPCError.unexpectedReply
        }
        guard reply.version == SearchRPCVersion.current else {
            throw DaemonXPCError.unexpectedReply
        }
        if let error = reply.error {
            throw DaemonXPCError.failure("daemon search \(error.code.rawValue): \(error.message)")
        }
        guard let hits = reply.hits else {
            DebugLog.store("DaemonSearchClient: success reply carried neither hits nor error")
            throw DaemonXPCError.unexpectedReply
        }
        return try hits.map { hit in
            guard let kind = TantivyDocumentKind(rawValue: hit.kind) else {
                throw DaemonXPCError.unexpectedReply
            }
            return TantivyShadowSearchResult(
                documentID: hit.documentID,
                kind: kind,
                title: hit.title,
                score: Float(hit.score))
        }
    }
}
#endif
