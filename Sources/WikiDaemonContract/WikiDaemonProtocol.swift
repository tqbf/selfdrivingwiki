#if os(macOS)
import Foundation

/// The XPC contract between the `wikid` daemon and its clients.
///
/// The workload contract moved to gRPC (see `plans/app-daemon-wire-contract.md`):
/// XPC now carries ONLY the gRPC endpoint admission, the signed-extractor
/// boundary probe, and a lightweight liveness read. The service lifecycle
/// (connect, invalidation/interruption handlers) stays on `NSXPCConnection`.
///
/// Uses `@objc` + `@escaping` reply closures (standard macOS XPC). Swift
/// `Codable` types that are not `NSSecureCoding` are serialized to JSON
/// `Data` (which bridges to `NSData`) and deserialized by the client via
/// `JSONDecoder`.
///
/// The set of declared selectors is pinned by
/// `WikiDaemonXPCSurfaceContractTests` — a workload selector may not quietly
/// return here; new app→daemon work belongs on the gRPC contract.
@objc public protocol WikiDaemonProtocol {
    /// Full snapshot of all queue items (JSON-encoded `QueueSnapshot`). No
    /// workload caller remains — this selector survives as the daemon's
    /// lightweight liveness probe: `WikiDaemonConnection.healthCheck` sends
    /// one real XPC message and waits for the reply to decide
    /// connected/reconnecting.
    func queueSnapshot(reply: @escaping (Data) -> Void)

    /// Run the opt-in signed extractor process-boundary probe.
    /// The daemon uses only its bundled reviewed fixture and App Group files.
    /// Request and reply values use the versioned JSON envelopes below.
    func runSignedExtractorProbe(request: Data, reply: @escaping (Data) -> Void)

    // MARK: - gRPC endpoint admission (plans/app-daemon-wire-contract.md)

    /// Admit THIS connection to the daemon's gRPC endpoint: the reply is the
    /// JSON-encoded `DaemonGRPCAdmissionReply` — endpoint path + short-lived
    /// bootstrap credential bound to this connection and daemon instance.
    /// One logical session per connection: repeated calls for the same live
    /// connection return an admission for the SAME session (a fresh
    /// bootstrap window), never a second one. Returns the
    /// `endpointAvailable == false` reply when the listener is not serving.
    /// The credential is never logged on either side.
    func grpcAdmission(request: Data, reply: @escaping (Data) -> Void)
}

public struct SignedWikiDExtractorProbeRequest: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public let version: Int
    public let requestID: String

    public init(version: Int = Self.currentVersion, requestID: String) {
        self.version = version
        self.requestID = requestID
    }
}

public struct SignedWikiDExtractorProbeReply: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public let version: Int
    public let requestID: String
    public let reviewedPackageResolved: Bool
    public let operationDirectoryIsPrivate: Bool
    public let protocolExchangeSucceeded: Bool
    public let processGroupTerminated: Bool
    public let fixtureChildTerminated: Bool
    public let diagnostics: [String]

    public init(
        version: Int = Self.currentVersion,
        requestID: String,
        reviewedPackageResolved: Bool,
        operationDirectoryIsPrivate: Bool,
        protocolExchangeSucceeded: Bool,
        processGroupTerminated: Bool,
        fixtureChildTerminated: Bool,
        diagnostics: [String] = []
    ) {
        self.version = version
        self.requestID = requestID
        self.reviewedPackageResolved = reviewedPackageResolved
        self.operationDirectoryIsPrivate = operationDirectoryIsPrivate
        self.protocolExchangeSucceeded = protocolExchangeSucceeded
        self.processGroupTerminated = processGroupTerminated
        self.fixtureChildTerminated = fixtureChildTerminated
        self.diagnostics = diagnostics
    }

    public var passed: Bool {
        version == Self.currentVersion
            && reviewedPackageResolved
            && operationDirectoryIsPrivate
            && protocolExchangeSucceeded
            && processGroupTerminated
            && fixtureChildTerminated
            && diagnostics.isEmpty
    }
}
#endif
