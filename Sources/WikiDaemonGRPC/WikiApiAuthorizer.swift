#if os(macOS)
import Foundation
import GRPCCore

/// The ONE `wiki.api.v1` authorization check both listeners run (D10,
/// plans/single-application-api.md): the Unix socket's session bearer and the
/// application-server listener's trusted-proxy credential + identity
/// assertion must admit and reject identically, because both mounts resolve
/// the SAME admitted-caller shape in front of one shared
/// `WikiApiServiceProvider` dispatch.
///
/// Per request (P5, plans/application-server-grpc-web.md) the resolver
/// returns the admitted caller — ``WikiApiServiceProvider/JobCaller``: the
/// caller login plus the transport connection identifier. The socket path
/// derives it from session admission (`DaemonSessionStore.validate`): the
/// local account login and the REAL socket connection identifier. The proxy
/// path derives it from ``TrustedProxyAuthenticator``'s assertion: the
/// asserted login. No `wiki.api.v1` seam sees a session bearer credential —
/// receipts, uploads, and stream ownership key on the caller login, and
/// staging cleanup keys on the connection identifier.
///
/// This type serves ONLY the `wiki.api.v1` provider. The app–daemon service
/// keeps its own `SessionAuthorizer` and `SessionContext` and does not change
/// (P5).
public struct WikiApiAuthorizer: Sendable {

    /// The whole-request admission: the admitted caller, or nil when the
    /// request is not admitted.
    private let admit: @Sendable (GRPCCore.Metadata) -> WikiApiServiceProvider.JobCaller?

    /// Socket mounts: validate the request's session bearer against the
    /// daemon's session store; the admitted caller is the local account that
    /// runs the daemon (D9 — `localLogin`, evaluated per request) with the
    /// session's REAL connection identifier. The default login source is
    /// `NSUserName()`; tests inject their own.
    public init(
        store: DaemonSessionStore,
        localLogin: @escaping @Sendable () -> String = { NSUserName() }
    ) {
        self.admit = { metadata in
            // The shared bearer parse so both services reject the same
            // malformed credentials (D10).
            guard let bearer = SessionAuthorizer.bearerHex(from: metadata),
                  let session = store.validate(bearerHex: bearer)
            else { return nil }
            return WikiApiServiceProvider.JobCaller(
                login: localLogin(), connectionID: session.connectionID)
        }
    }

    /// Trusted-proxy mounts (D10, Phase 4): the authenticator owns the whole
    /// admission decision — the proxy's shared credential in its configured
    /// metadata key and the caller identity assertion in its configured key —
    /// and returns the asserted caller.
    public init(authenticatingWith proxy: TrustedProxyAuthenticator) {
        self.admit = { proxy.admittedCaller(from: $0) }
    }

    /// The admitted caller for a request's credential, or nil when the
    /// request is not admitted. Every rejection is indistinguishable: the
    /// contract wants no signal that narrows the search.
    public func admittedCaller(
        from metadata: GRPCCore.Metadata
    ) -> WikiApiServiceProvider.JobCaller? {
        admit(metadata)
    }
}
#endif
