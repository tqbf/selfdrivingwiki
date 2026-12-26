#if os(macOS)
import Foundation
import GRPCCore

/// The ONE session-authorization check both socket services run (D10,
/// plans/single-application-api.md: "The socket listener and the proxy
/// listener run the same authorization code and the same tests").
///
/// `AppDaemonServiceProvider.authenticate` and every
/// `WikiApiServiceProvider` handler validate the request's bearer credential
/// through this type, so the socket and a future proxy listener provably run
/// the same authorization code. The validation itself stays a seam:
/// production wraps `DaemonSessionStore.validate(bearerHex:)`; tests can
/// inject their own.
public struct SessionAuthorizer: Sendable {

    /// Validates one bearer hex credential; nil means missing, unknown,
    /// expired, or revoked. Production wraps
    /// `DaemonSessionStore.validate(bearerHex:)`.
    public typealias Validator = @Sendable (String) -> DaemonSessionStore.SessionContext?

    private let validate: Validator

    /// Production: validate against the daemon's session store.
    public init(store: DaemonSessionStore) {
        self.init(validate: { store.validate(bearerHex: $0) })
    }

    /// Tests and alternate mounts: validate against any seam.
    public init(validate: @escaping Validator) {
        self.validate = validate
    }

    /// The bearer credential carried in request metadata, or nil when the
    /// authorization metadata is missing or not a bearer token. The parse is
    /// shared so both services reject the same malformed credentials.
    public static func bearerHex(from metadata: GRPCCore.Metadata) -> String? {
        for value in metadata[stringValues: "authorization"] {
            let string = value.trimmingCharacters(in: .whitespaces)
            if string.lowercased().hasPrefix("bearer ") {
                let token = String(string.dropFirst("bearer ".count))
                    .trimmingCharacters(in: .whitespaces)
                if !token.isEmpty { return token }
            }
        }
        return nil
    }

    /// The session context for a raw bearer credential, or nil when the
    /// credential does not validate.
    public func sessionContext(bearerHex: String) -> DaemonSessionStore.SessionContext? {
        validate(bearerHex)
    }

    /// The session context for a request's bearer credential, or nil when
    /// the credential is missing or does not validate. Callers that need to
    /// distinguish "no credential" from "invalid credential" use
    /// ``bearerHex(from:)`` first.
    public func sessionContext(from metadata: GRPCCore.Metadata) -> DaemonSessionStore.SessionContext? {
        guard let bearer = Self.bearerHex(from: metadata) else { return nil }
        return sessionContext(bearerHex: bearer)
    }
}
#endif
