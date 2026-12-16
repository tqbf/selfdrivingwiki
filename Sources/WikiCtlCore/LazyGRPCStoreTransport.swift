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

    public func send(_ request: DaemonDomainRequest, sinkRegistrationID: UUID?) async throws -> DaemonDomainReply {
        guard !closed else { throw CancellationError() }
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
        return try await session.transport.send(request, sinkRegistrationID: sinkRegistrationID)
    }

    /// On interruption, release the old admission; the next call can re-admit.
    public func reset() async {
        let attempt = opening
        opening = nil
        attempt?.task.cancel()
        if let attempt, case .success(let session) = await attempt.task.result {
            session.transport.stopStoreEvents()
            session.client.close()
        }
    }

    public func close() async {
        closed = true
        await reset()
    }
}
#endif
