#if os(macOS)
import WikiDaemonGRPC

/// Keeps an endpoint's queue and chat commands on one daemon admission.
public actor GRPCQueueSession {
    private var current: Task<AppDaemonSessionClient, Error>?
    private let bootstrap: (@Sendable () async throws -> AppDaemonSessionClient)?

    public init(client: AppDaemonSessionClient, bootstrap: (@Sendable () async throws -> AppDaemonSessionClient)?) {
        current = Task { client }
        self.bootstrap = bootstrap
    }

    public func call<Response: Sendable>(
        _ operation: @Sendable (AppDaemonSessionClient) async throws -> Response
    ) async throws -> Response {
        let attempt = try admission()
        let client = try await resolve(attempt)
        do {
            return try await operation(client)
        } catch let failure as AppDaemonFailure where failure.isDaemonSessionRejection
            || (failure.code == .unauthenticated && current != attempt) {
            guard let bootstrap else { throw failure }
            try Task.checkCancellation()
            if current == attempt {
                current = Task { try await bootstrap() }
                client.close()
            }
            let replacement = try await resolve(admission())
            return try await operation(replacement)
        }
    }

    private func admission() throws -> Task<AppDaemonSessionClient, Error> {
        if let current { return current }
        guard let bootstrap else { throw CancellationError() }
        let attempt = Task { try await bootstrap() }
        current = attempt
        return attempt
    }

    private func resolve(_ attempt: Task<AppDaemonSessionClient, Error>) async throws -> AppDaemonSessionClient {
        let client: AppDaemonSessionClient
        do {
            client = try await attempt.value
        } catch {
            if current == attempt { current = nil }
            throw error
        }
        try Task.checkCancellation()
        return client
    }
}
#endif
