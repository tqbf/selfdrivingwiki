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

    /// A session handle that resolves lazily inside the first `call` — the
    /// event feeds start before any unary command, so the admission is
    /// bootstrapped from within the consume loop.
    public init(bootstrap: @escaping @Sendable () async throws -> AppDaemonSessionClient) {
        current = Task { try await bootstrap() }
        self.bootstrap = bootstrap
    }

    /// Force a fresh admission after a STREAM-family rejection. The
    /// streaming RPC's typed rejection surfaces while the caller CONSUMES
    /// the returned stream — outside ``call``'s catch — so the consume loop
    /// reports it here; the next `call` resolves the replacement session.
    public func reAdmitAfterStreamRejection() async {
        guard let bootstrap else { return }
        let attempt = current
        guard current == attempt, let attempt else { return }
        current = Task { try await bootstrap() }
        do {
            let client = try await attempt.value
            client.close()
        } catch {
            // The rejected session's admission task had already failed;
            // nothing to close.
        }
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
