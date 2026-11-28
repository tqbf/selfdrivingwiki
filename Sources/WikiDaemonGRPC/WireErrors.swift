#if os(macOS)
import Foundation
import GRPCCore
import GRPCProtobuf
import SwiftProtobuf
import WikiDaemonContract
import WikiDaemonGRPCContract

/// The typed failure vocabulary of the app–daemon gRPC contract, mirrored
/// from `AppDaemonErrorDetails.Code` (the proto file is the source of truth;
/// the numeric values there are the compatibility contract).
///
/// Server handlers throw these; ``googleRPCStatus(instanceID:)`` converts to
/// a `GoogleRPCStatus` whose `grpc-status-details-bin` carries the versioned
/// `AppDaemonErrorDetails`. Clients convert failures back with
/// ``AppDaemonFailure/error(from:)``. This is the whole error mapping —
/// nothing maps through raw strings.
public struct AppDaemonFailure: Error, Equatable, Sendable {

    public enum Code: Equatable, Sendable, CaseIterable {
        case invalidRequest
        case unauthenticated
        case capabilityMismatch
        case resyncRequired
        case wikiNotFound
        case unavailable
        case resourceExhausted
        case deadlineExceeded
        // Workload-family codes (step 3): the typed producers the family
        // migration wires carry these from DaemonStoreError through the
        // stable ErrorDetails numeric codes (plans/app-daemon-wire-contract.md
        // §"Typed failures").
        case storeOpenFailed
        case storeSqlite
        case pageNotFound
        case chatNotFound
        case sourceNotFound
        case sourceVersionNotFound
        case sourceMarkdownVersionNotFound
        case noProcessedMarkdown
        case deletionRestricted
        case invalidBookmarkRow
        case invalidRendererEventID
        case storeUnexpected
        case duplicateContent
        case duplicateURL
        case pageConflict
        case pageCreateConflict
        case pageExpectedTargetMissing
        case strategyRevisionConflict
        case sourceMarkdownConflict
        case storeEpochMismatch
        case outcomeUnknown
        case queueOwnershipTransition
        case operationFailed
        case invalidEnvelope

        var detailsCode: AppDaemonErrorDetails.Code {
            switch self {
            case .invalidRequest: .invalidRequest
            case .unauthenticated: .unauthenticated
            case .capabilityMismatch: .capabilityMismatch
            case .resyncRequired: .resyncRequired
            case .wikiNotFound: .wikiNotFound
            case .unavailable: .unavailable
            case .resourceExhausted: .resourceExhausted
            case .deadlineExceeded: .deadlineExceeded
            case .storeOpenFailed: .storeOpenFailed
            case .storeSqlite: .storeSqlite
            case .pageNotFound: .pageNotFound
            case .chatNotFound: .chatNotFound
            case .sourceNotFound: .sourceNotFound
            case .sourceVersionNotFound: .sourceVersionNotFound
            case .sourceMarkdownVersionNotFound: .sourceMarkdownVersionNotFound
            case .noProcessedMarkdown: .noProcessedMarkdown
            case .deletionRestricted: .deletionRestricted
            case .invalidBookmarkRow: .invalidBookmarkRow
            case .invalidRendererEventID: .invalidRendererEventID
            case .storeUnexpected: .storeUnexpected
            case .duplicateContent: .duplicateContent
            case .duplicateURL: .duplicateURL
            case .pageConflict: .pageConflict
            case .pageCreateConflict: .pageCreateConflict
            case .pageExpectedTargetMissing: .pageExpectedTargetMissing
            case .strategyRevisionConflict: .strategyRevisionConflict
            case .sourceMarkdownConflict: .sourceMarkdownConflict
            case .storeEpochMismatch: .storeEpochMismatch
            case .outcomeUnknown: .outcomeUnknown
            case .queueOwnershipTransition: .queueOwnershipTransition
            case .operationFailed: .operationFailed
            case .invalidEnvelope: .invalidEnvelope
            }
        }

        init?(detailsCode: AppDaemonErrorDetails.Code) {
            switch detailsCode {
            case .invalidRequest: self = .invalidRequest
            case .unauthenticated: self = .unauthenticated
            case .capabilityMismatch: self = .capabilityMismatch
            case .resyncRequired: self = .resyncRequired
            case .wikiNotFound: self = .wikiNotFound
            case .unavailable: self = .unavailable
            case .resourceExhausted: self = .resourceExhausted
            case .deadlineExceeded: self = .deadlineExceeded
            case .storeOpenFailed: self = .storeOpenFailed
            case .storeSqlite: self = .storeSqlite
            case .pageNotFound: self = .pageNotFound
            case .chatNotFound: self = .chatNotFound
            case .sourceNotFound: self = .sourceNotFound
            case .sourceVersionNotFound: self = .sourceVersionNotFound
            case .sourceMarkdownVersionNotFound: self = .sourceMarkdownVersionNotFound
            case .noProcessedMarkdown: self = .noProcessedMarkdown
            case .deletionRestricted: self = .deletionRestricted
            case .invalidBookmarkRow: self = .invalidBookmarkRow
            case .invalidRendererEventID: self = .invalidRendererEventID
            case .storeUnexpected: self = .storeUnexpected
            case .duplicateContent: self = .duplicateContent
            case .duplicateURL: self = .duplicateURL
            case .pageConflict: self = .pageConflict
            case .pageCreateConflict: self = .pageCreateConflict
            case .pageExpectedTargetMissing: self = .pageExpectedTargetMissing
            case .strategyRevisionConflict: self = .strategyRevisionConflict
            case .sourceMarkdownConflict: self = .sourceMarkdownConflict
            case .storeEpochMismatch: self = .storeEpochMismatch
            case .outcomeUnknown: self = .outcomeUnknown
            case .queueOwnershipTransition: self = .queueOwnershipTransition
            case .operationFailed: self = .operationFailed
            case .invalidEnvelope: self = .invalidEnvelope
            // A code this build does not know (peer is newer) stays
            // conservative — never a guessed family.
            case .unspecified, .UNRECOGNIZED: return nil
            }
        }

        var grpcCode: RPCError.Code {
            switch self {
            case .invalidRequest: .invalidArgument
            case .unauthenticated: .unauthenticated
            case .capabilityMismatch: .failedPrecondition
            case .resyncRequired: .failedPrecondition
            case .wikiNotFound: .notFound
            case .unavailable: .unavailable
            case .resourceExhausted: .resourceExhausted
            case .deadlineExceeded: .deadlineExceeded
            case .storeOpenFailed: .internalError
            case .storeSqlite: .internalError
            case .pageNotFound: .notFound
            case .chatNotFound: .notFound
            case .sourceNotFound: .notFound
            case .sourceVersionNotFound: .notFound
            case .sourceMarkdownVersionNotFound: .notFound
            case .noProcessedMarkdown: .failedPrecondition
            case .deletionRestricted: .failedPrecondition
            case .invalidBookmarkRow: .dataLoss
            case .invalidRendererEventID: .invalidArgument
            case .storeUnexpected: .internalError
            case .duplicateContent: .alreadyExists
            case .duplicateURL: .alreadyExists
            case .pageConflict: .aborted
            case .pageCreateConflict: .alreadyExists
            case .pageExpectedTargetMissing: .failedPrecondition
            case .strategyRevisionConflict: .aborted
            case .sourceMarkdownConflict: .aborted
            case .storeEpochMismatch: .failedPrecondition
            case .outcomeUnknown: .failedPrecondition
            case .queueOwnershipTransition: .failedPrecondition
            case .operationFailed: .internalError
            case .invalidEnvelope: .invalidArgument
            }
        }

        var isRetryable: Bool {
            switch self {
            case .unavailable: true
            default: false
            }
        }
    }

    public let code: Code
    public let message: String
    public let retryable: Bool
    /// The daemon instance that produced the failure (server-side fill;
    /// client-side copy from decoded details when present).
    public let daemonInstanceID: String?

    public init(code: Code, message: String, retryable: Bool? = nil, daemonInstanceID: String? = nil) {
        self.code = code
        self.message = message
        self.retryable = retryable ?? code.isRetryable
        self.daemonInstanceID = daemonInstanceID
    }

    /// Typed conversion from the store executor's error contract. The
    /// stable numeric code rides in `ErrorDetails`; associated identifiers
    /// (ULIDs, epochs, SQLite codes) ride in the bounded diagnostic message.
    /// Payload-shaped data (summaries, blockers, snapshots) is intentionally
    /// NOT inlined — the client reconciles through typed reads, never by
    /// parsing error text.
    public init(storeError: DaemonStoreError) {
        switch storeError {
        case .open(let reason):
            self.init(code: .storeOpenFailed, message: Self.bounded(reason))
        case .sqlite(let code, let message):
            self.init(code: .storeSqlite, message: Self.bounded("sqlite \(code): \(message)"))
        case .notFound(let id):
            self.init(code: .pageNotFound, message: id)
        case .chatNotFound(let id):
            self.init(code: .chatNotFound, message: id)
        case .sourceNotFound(let id):
            self.init(code: .sourceNotFound, message: id)
        case .sourceVersionNotFound(let id):
            self.init(code: .sourceVersionNotFound, message: id)
        case .sourceMarkdownVersionNotFound(let id):
            self.init(code: .sourceMarkdownVersionNotFound, message: id)
        case .noProcessedMarkdown(let id):
            self.init(code: .noProcessedMarkdown, message: id)
        case .deletionRestricted(let blockers):
            self.init(
                code: .deletionRestricted,
                message: Self.bounded(
                    "restricted by \(blockers.ordered.count) provenance citations"))
        case .invalidBookmarkRow(let id, let reason):
            self.init(code: .invalidBookmarkRow, message: Self.bounded("\(id): \(reason)"))
        case .invalidRendererEventID(let raw):
            self.init(code: .invalidRendererEventID, message: Self.bounded(raw))
        case .unexpected(let reason):
            self.init(code: .storeUnexpected, message: Self.bounded(reason))
        case .duplicateContent(let existing):
            self.init(code: .duplicateContent, message: existing.id)
        case .duplicateURL(let existing):
            self.init(code: .duplicateURL, message: existing.id)
        case .pageConflict(let detail):
            self.init(
                code: .pageConflict,
                message: Self.bounded(
                    "\(detail.pageID) expected \(detail.expectedVersionID) "
                        + "actual \(detail.actualVersionID ?? "?")"))
        case .pageCreateConflict(let detail):
            self.init(
                code: .pageCreateConflict,
                message: Self.bounded(
                    "\(detail.pageID) title \(detail.title) head "
                        + "\(detail.actualVersionID ?? "?")"))
        case .pageExpectedTargetMissing(let detail):
            self.init(
                code: .pageExpectedTargetMissing,
                message: Self.bounded(
                    "\(detail.pageID ?? "?") title \(detail.title) head "
                        + "\(detail.expectedHeadVersionID)"))
        case .strategyRevisionConflict(let detail):
            self.init(
                code: .strategyRevisionConflict,
                message: Self.bounded(
                    "expected \(detail.expectedRevision.map(String.init) ?? "?") "
                        + "current \(detail.currentRevision.map(String.init) ?? "?")"))
        case .sourceMarkdownConflict(let detail):
            self.init(
                code: .sourceMarkdownConflict,
                message: Self.bounded(
                    "\(detail.sourceID) expected \(detail.expectedHead) "
                        + "current \(detail.currentHead ?? "?")"))
        case .epochMismatch(let expectedEpoch, let actualEpoch):
            self.init(
                code: .storeEpochMismatch,
                message: "expected \(expectedEpoch) actual \(actualEpoch)")
        case .daemonUnavailable(let reason):
            self.init(code: .unavailable, message: Self.bounded(reason))
        case .outcomeUnknown(let reason):
            self.init(code: .outcomeUnknown, message: Self.bounded(reason))
        }
    }

    /// Cap diagnostic text carried in ErrorDetails so a failure can never
    /// balloon the status payload.
    private static func bounded(_ text: String, limit: Int = 300) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "…"
    }

    // MARK: Server side

    /// The current semantics version of AppDaemonErrorDetails (matches the
    /// proto comment: additive, non-breaking changes bump this).
    static let errorDetailsVersion: UInt32 = 1

    /// Convert to the throw-worthy rich status. The details ride in
    /// `grpc-status-details-bin`; the gRPC status code mirrors the failure
    /// family. The Any carries the message's fully-qualified proto name so
    /// both languages resolve it identically.
    public func googleRPCStatus(instanceID: String) -> GoogleRPCStatus {
        let details = AppDaemonErrorDetails.with {
            $0.version = Self.errorDetailsVersion
            $0.code = code.detailsCode
            $0.message = message
            $0.retryable = retryable
            $0.daemonInstanceID = instanceID
        }
        let packed: Google_Protobuf_Any
        do {
            packed = try Google_Protobuf_Any.with {
                $0.typeURL = "type.googleapis.com/\(AppDaemonErrorDetails.protoMessageName)"
                $0.value = try details.serializedBytes()
            }
        } catch {
            // Encoding of this fixed-shape value cannot fail in practice; if
            // it ever does, degrade to a bare status rather than a lie.
            return GoogleRPCStatus(code: code.grpcCode, message: message, details: [])
        }
        return GoogleRPCStatus(
            code: code.grpcCode,
            message: message,
            details: [.any(packed)])
    }

    // MARK: Client side

    /// Decode a received RPC failure into a typed failure. Checks the
    /// packed `AppDaemonErrorDetails` when present; falls back to a
    /// conservative mapping from the bare gRPC status code when the peer is
    /// older or the transport synthesized the error. An unknown details
    /// code maps to a conservative failure, never to a guessed family.
    public static func error(from rpcError: RPCError) -> AppDaemonFailure {
        // Undecodable details (older peer, transport-synthesized error)
        // fall through to the conservative bare-status mapping below —
        // that fallback IS the documented handling, so try? is the
        // intended control flow here.
        // swiftlint:disable:next silent_try_optional
        if let status = try? rpcError.unpackGoogleRPCStatus() {
            for detail in status.details {
                if let any = detail.any,
                   // A detail we cannot unpack (older/unknown type) is
                   // skipped; the loop continues to the conservative map.
                   // swiftlint:disable:next silent_try_optional
                   let decoded = try? AppDaemonErrorDetails(unpackingAny: any),
                   // A details VERSION this build does not understand is
                   // likewise skipped — its numeric codes mean nothing to us.
                   decoded.version == AppDaemonFailure.errorDetailsVersion,
                   let code = Code(detailsCode: decoded.code) {
                    return AppDaemonFailure(
                        code: code,
                        message: decoded.message.isEmpty ? rpcError.message : decoded.message,
                        retryable: decoded.retryable,
                        daemonInstanceID: decoded.daemonInstanceID.isEmpty
                            ? nil : decoded.daemonInstanceID)
                }
            }
        }
        return AppDaemonFailure(code: Self.fallbackCode(for: rpcError.code), message: rpcError.message)
    }

    private static func fallbackCode(for grpcCode: RPCError.Code) -> Code {
        switch grpcCode {
        case .unauthenticated: .unauthenticated
        case .invalidArgument: .invalidRequest
        case .notFound: .wikiNotFound
        case .resourceExhausted: .resourceExhausted
        case .deadlineExceeded: .deadlineExceeded
        case .failedPrecondition: .capabilityMismatch
        case .unavailable: .unavailable
        default: .unavailable
        }
    }
}
#endif
