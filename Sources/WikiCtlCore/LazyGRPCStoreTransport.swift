#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiDaemonGRPC
import WikiFSTypes

/// Owns one admitted client and transport for all app wiki sessions.
public actor LazyGRPCStoreTransport: RemoteWikiStoreTransport {
    private struct Session: Sendable {
        let client: AppDaemonSessionClient
        let transport: GRPCStoreTransport
    }

    private let bootstrap: @Sendable () async throws -> AppDaemonSessionClient
    private let deliverEvent: @Sendable (Data) -> Void
    private let streamFailed: @Sendable (WikiID, any Error) -> Void
    private var opening: (id: UUID, task: Task<Session, Error>)?
    private var closed = false

    public init(
        bootstrap: @escaping @Sendable () async throws -> AppDaemonSessionClient,
        deliverEvent: @escaping @Sendable (Data) -> Void,
        streamFailed: @escaping @Sendable (WikiID, any Error) -> Void
    ) {
        self.bootstrap = bootstrap
        self.deliverEvent = deliverEvent
        self.streamFailed = streamFailed
    }

    public nonisolated var connectionIdentifier: String? { nil }

    public func send(_ request: DaemonDomainRequest) async throws -> DaemonDomainReply {
        try await sendWithPageBody(request).reply
    }

    /// Forwards the whole result — the reply AND the inline page body. A
    /// reply-only forward drops the body, and the store then reads the
    /// reply's payload handle, whose id names the pinned version: a handle
    /// that was never staged.
    public func sendWithPageBody(
        _ request: DaemonDomainRequest
    ) async throws -> (reply: DaemonDomainReply, pageBody: Data?) {
        let (id, session) = try await admittedSession()
        do {
            return try await session.transport.sendWithPageBody(request, propagateUnauthenticated: true)
        } catch let failure as AppDaemonFailure where failure.isDaemonSessionRejection
            || (failure.code == .unauthenticated && opening?.id != id) {
            try Task.checkCancellation()
            if opening?.id == id {
                opening = nil
                session.transport.stopStoreEvents(notifying: failure)
                session.client.close()
            }
            let (_, replacement) = try await admittedSession()
            return try await replacement.transport.sendWithPageBody(request, propagateUnauthenticated: true)
        } catch let failure as AppDaemonFailure where failure.code == .unauthenticated && !failure.isTransportFailure {
            let reply = DaemonStoreReply(result: nil, error: failure.storeError)
            return (.init(version: request.version, requestID: request.requestID, family: request.family,
                          operation: request.operation, payload: try DaemonStoreWire.encode(reply)), nil)
        }
    }

    private func admittedSession() async throws -> (UUID, Session) {
        guard !closed else {
            throw RemoteStoreClientError.daemonUnavailable("The daemon connection was invalidated")
        }
        let attempt: (id: UUID, task: Task<Session, Error>)
        if let opening {
            attempt = opening
        } else {
            attempt = (UUID(), Task { [bootstrap, deliverEvent, streamFailed] in
                let client = try await bootstrap()
                if Task.isCancelled {
                    client.close()
                    throw CancellationError()
                }
                return Session(client: client, transport: GRPCStoreTransport(
                    session: client, deliverEvent: deliverEvent, streamFailed: streamFailed))
            })
            opening = attempt
        }
        let session: Session
        do {
            session = try await attempt.task.value
        } catch {
            if opening?.id == attempt.id { opening = nil }
            throw error
        }
        try Task.checkCancellation()
        guard opening?.id == attempt.id else { throw CancellationError() }
        return (attempt.id, session)
    }

    private func release(_ session: Session) {
        session.transport.stopStoreEvents()
        session.client.close()
    }

    /// On interruption, release the old admission; the next call can re-admit.
    public func reset() async {
        let attempt = opening
        opening = nil
        attempt?.task.cancel()
        if let attempt, case .success(let session) = await attempt.task.result {
            release(session)
        }
    }

    public func close() async {
        closed = true
        await reset()
    }
}
#endif
