#if os(macOS)
import Foundation
import GRPCCore
import WikiDaemonGRPCContract

/// Trusted-proxy admission for the application-server listener (Phase 4,
/// plans/application-protocol-v1.md "Transport → Trusted proxy"): the server
/// listens on loopback and admits a connection only when the proxy
/// authenticates itself with a shared credential AND asserts the caller's
/// identity in its own header. The proxy in front — TLS termination and
/// stripping every client-supplied identity header — is a deployment
/// concern and is NOT part of this type: this is the server side of that
/// contract.
///
/// The admission decision is the value ``WikiApiAuthorizer`` resolves for a
/// request, so the application-server listener and the Unix-socket listener
/// share ONE authorization path (D10): transport-specific authentication
/// (socket session bearer vs proxy credential + assertion) in front of the
/// same `WikiApiServiceProvider` dispatch.
///
/// Failure granularity is deliberately absent from the wire: a missing
/// credential, a wrong credential, and a missing assertion all fail
/// UNAUTHENTICATED with exactly one typed `wiki.api.v1` `ErrorDetail`, so
/// nothing an unauthenticated caller learns narrows the search.
///
/// The shared credential is a secret: it is never logged and never placed in
/// a reply. It is not part of the admitted caller either — the caller carries
/// only the asserted login and the connection identifier.
public struct TrustedProxyAuthenticator: Sendable {

    /// Deployment configuration. The metadata key names are a deployment
    /// concern (the contract says so explicitly); these defaults only fix a
    /// documented shape so a bare `wikid --serve-application-api` run works.
    public struct Configuration: Sendable {

        /// The metadata key that must carry the proxy's shared credential.
        public var credentialMetadataKey: String

        /// The metadata key that must carry the identity assertion: the
        /// login the proxy resolved for the caller. The proxy strips every
        /// client-supplied value of this header before setting its own.
        public var assertionMetadataKey: String

        /// The shared credential the proxy must present. Secret.
        public var sharedCredential: String

        /// The documented default deployment: the credential arrives in
        /// `x-wiki-proxy-credential` and the asserted caller login in
        /// `x-wiki-proxy-caller`.
        public init(
            credentialMetadataKey: String = "x-wiki-proxy-credential",
            assertionMetadataKey: String = "x-wiki-proxy-caller",
            sharedCredential: String
        ) {
            self.credentialMetadataKey = credentialMetadataKey
            self.assertionMetadataKey = assertionMetadataKey
            self.sharedCredential = sharedCredential
        }
    }

    public let configuration: Configuration

    public init(configuration: Configuration) {
        self.configuration = configuration
    }

    /// The request's admitted caller, or nil when the proxy failed to
    /// authenticate: the credential metadata is absent, duplicated, or does
    /// not match (constant-time), or the identity assertion is absent,
    /// duplicated, or empty.
    ///
    /// The admitted caller carries the ASSERTED LOGIN as its `login` (for a
    /// proxy-admitted call the admitted identity is the asserted caller) and
    /// the asserted login as its connection identifier — the proxy transport
    /// exposes no per-connection id, and distinct asserted logins are the
    /// distinct connection scopes the wiki.api.v1 path keys staging cleanup
    /// on (P5, "as it does today").
    public func admittedCaller(
        from metadata: GRPCCore.Metadata
    ) -> WikiApiServiceProvider.JobCaller? {
        guard let login = assertedLogin(from: metadata) else { return nil }
        return admittedCaller(forAssertedLogin: login)
    }

    /// The admitted caller for an already-asserted login. Separate so the
    /// ``WikiApiAuthorizer`` proxy bridge resolves the SAME caller shape from
    /// either entry point.
    public func admittedCaller(
        forAssertedLogin login: String
    ) -> WikiApiServiceProvider.JobCaller? {
        guard !login.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return WikiApiServiceProvider.JobCaller(login: login, connectionID: login)
    }

    /// The asserted caller login, or nil when admission fails (see
    /// ``admittedCaller(from:)``). Kept separate so the application-server
    /// principal supplier can read the assertion from the same metadata the
    /// authorizer already validated.
    public func assertedLogin(from metadata: GRPCCore.Metadata) -> String? {
        guard Self.singleValue(metadata, forKey: configuration.credentialMetadataKey)
            .map({ Self.matchesCredential($0, configuration.sharedCredential) }) == true
        else { return nil }
        guard let login = Self.singleValue(metadata, forKey: configuration.assertionMetadataKey),
              !login.trimmingCharacters(in: .whitespaces).isEmpty
        else { return nil }
        return login
    }

    /// Exactly one value for the key, or nil (duplicates are an admission
    /// failure — the proxy sets its own header once).
    private static func singleValue(
        _ metadata: GRPCCore.Metadata, forKey key: String
    ) -> String? {
        let values = Array(metadata[stringValues: key])
        guard values.count == 1 else { return nil }
        return values[0]
    }

    /// Timing-safe credential comparison: every byte contributes to the
    /// result, and the length difference contributes too, so neither the
    /// matching prefix length nor the credential length is observable in
    /// timing.
    private static func matchesCredential(_ presented: String, _ expected: String) -> Bool {
        let left = Array(presented.utf8)
        let right = Array(expected.utf8)
        var difference = left.count ^ right.count
        let longest = Swift.max(left.count, right.count)
        for index in 0 ..< longest {
            let leftByte = index < left.count ? left[index] : UInt8(0)
            let rightByte = index < right.count ? right[index] : UInt8(0)
            difference |= Int(leftByte ^ rightByte)
        }
        return difference == 0
    }
}
#endif
