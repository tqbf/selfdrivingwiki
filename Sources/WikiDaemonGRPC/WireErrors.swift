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
    /// Typed associated values for workload-family failures.
    public let context: AppDaemonWorkloadErrorContext?
    /// The daemon instance that produced the failure (server-side fill;
    /// client-side copy from decoded details when present).
    public let daemonInstanceID: String?
    /// True when no recognized typed details were available in the RPC status.
    public let isTransportFailure: Bool

    /// A typed rejection from the daemon, not a local missing-bearer error.
    public var isDaemonSessionRejection: Bool {
        code == .unauthenticated && daemonInstanceID != nil && !isTransportFailure
    }

    public init(
        code: Code, message: String, retryable: Bool? = nil,
        context: AppDaemonWorkloadErrorContext? = nil,
        daemonInstanceID: String? = nil,
        isTransportFailure: Bool = false
    ) {
        self.code = code
        self.message = message
        self.retryable = retryable ?? code.isRetryable
        self.context = context
        self.daemonInstanceID = daemonInstanceID
        self.isTransportFailure = isTransportFailure
    }

    /// Typed conversion from the store executor's error contract. Associated
    /// values ride in WorkloadErrorContext; message is stable and non-payload.
    public init(storeError: DaemonStoreError) {
        switch storeError {
        case .open(let reason):
            self.init(code: .storeOpenFailed, message: "store open failed", context: Self.diagnosticContext(.open, reason))
        case .sqlite(let code, let message):
            self.init(code: .storeSqlite, message: "sqlite failure", context: Self.sqliteContext(code, message))
        case .notFound(let id):
            self.init(code: .pageNotFound, message: "page not found", context: Self.identifierContext(.page, id))
        case .chatNotFound(let id):
            self.init(code: .chatNotFound, message: "chat not found", context: Self.identifierContext(.chat, id))
        case .sourceNotFound(let id):
            self.init(code: .sourceNotFound, message: "source not found", context: Self.identifierContext(.source, id))
        case .sourceVersionNotFound(let id):
            self.init(code: .sourceVersionNotFound, message: "source version not found", context: Self.identifierContext(.sourceVersion, id))
        case .sourceMarkdownVersionNotFound(let id):
            self.init(code: .sourceMarkdownVersionNotFound, message: "source Markdown version not found", context: Self.identifierContext(.sourceMarkdownVersion, id))
        case .noProcessedMarkdown(let id):
            self.init(code: .noProcessedMarkdown, message: "processed Markdown unavailable", context: Self.identifierContext(.noProcessedMarkdownSource, id))
        case .deletionRestricted(let blockers):
            self.init(code: .deletionRestricted, message: "deletion restricted", context: Self.deletionContext(blockers))
        case .invalidBookmarkRow(let id, let reason):
            self.init(code: .invalidBookmarkRow, message: "invalid bookmark row", context: Self.invalidBookmarkContext(id, reason))
        case .invalidRendererEventID(let raw):
            self.init(code: .invalidRendererEventID, message: "invalid renderer event ID", context: Self.invalidRendererContext(raw))
        case .unexpected(let reason):
            self.init(code: .storeUnexpected, message: "unexpected store failure", context: Self.diagnosticContext(.unexpected, reason))
        case .duplicateContent(let existing):
            self.init(code: .duplicateContent, message: "duplicate content", context: Self.sourceSummaryContext(existing))
        case .duplicateURL(let existing):
            self.init(code: .duplicateURL, message: "duplicate URL", context: Self.sourceSummaryContext(existing))
        case .pageConflict(let detail):
            self.init(code: .pageConflict, message: "page head conflict", context: Self.pageConflictContext(detail))
        case .pageCreateConflict(let detail):
            self.init(code: .pageCreateConflict, message: "page create conflict", context: Self.pageCreateConflictContext(detail))
        case .pageExpectedTargetMissing(let detail):
            self.init(code: .pageExpectedTargetMissing, message: "expected page target missing", context: Self.pageExpectedTargetMissingContext(detail))
        case .strategyRevisionConflict(let detail):
            self.init(code: .strategyRevisionConflict, message: "strategy revision conflict", context: Self.strategyRevisionContext(detail))
        case .sourceMarkdownConflict(let detail):
            self.init(code: .sourceMarkdownConflict, message: "source Markdown conflict", context: Self.sourceMarkdownConflictContext(detail))
        case .epochMismatch(let expectedEpoch, let actualEpoch):
            self.init(code: .storeEpochMismatch, message: "daemon epoch mismatch", context: Self.epochContext(expectedEpoch, actualEpoch))
        case .daemonUnavailable:
            self.init(code: .unavailable, message: "daemon unavailable")
        case .outcomeUnknown(let reason):
            self.init(code: .outcomeUnknown, message: "mutation outcome unknown", context: Self.diagnosticContext(.outcomeUnknown, reason))
        }
    }

    /// Workload codes recover their values from typed context. Availability codes
    /// map to daemonUnavailable; contract codes map to unexpected with the message.
    public var storeError: DaemonStoreError {
        let invalidContext = DaemonStoreError.unexpected("Invalid store error context for \(code)")
        switch code {
        case .unavailable, .deadlineExceeded, .resourceExhausted, .unauthenticated:
            return .daemonUnavailable(message)
        case .invalidRequest, .capabilityMismatch, .resyncRequired, .wikiNotFound,
             .queueOwnershipTransition, .operationFailed, .invalidEnvelope:
            return .unexpected(message)
        case .storeOpenFailed:
            guard case .open(let detail) = context?.context else { return invalidContext }
            return .open(detail.diagnostic)
        case .storeSqlite:
            guard case .sqlite(let detail) = context?.context else { return invalidContext }
            return .sqlite(code: detail.code, message: detail.diagnostic)
        case .pageNotFound:
            guard case .page(let detail) = context?.context else { return invalidContext }
            return .notFound(detail.value)
        case .chatNotFound:
            guard case .chat(let detail) = context?.context else { return invalidContext }
            return .chatNotFound(detail.value)
        case .sourceNotFound:
            guard case .source(let detail) = context?.context else { return invalidContext }
            return .sourceNotFound(detail.value)
        case .sourceVersionNotFound:
            guard case .sourceVersion(let detail) = context?.context else { return invalidContext }
            return .sourceVersionNotFound(detail.value)
        case .sourceMarkdownVersionNotFound:
            guard case .sourceMarkdownVersion(let detail) = context?.context else { return invalidContext }
            return .sourceMarkdownVersionNotFound(detail.value)
        case .noProcessedMarkdown:
            guard case .noProcessedMarkdownSource(let detail) = context?.context else { return invalidContext }
            return .noProcessedMarkdown(detail.value)
        case .deletionRestricted:
            guard case .deletionBlockers(let detail) = context?.context,
                  !detail.blockers.isEmpty else { return invalidContext }
            let blockers = detail.blockers.map { blocker in
                DaemonProvenanceDeletionBlocker(sourceID: blocker.sourceID,
                    pageVersionID: blocker.pageVersionID, pageID: blocker.pageID)
            }
            return .deletionRestricted(.init(ordered: blockers))
        case .invalidBookmarkRow:
            guard case .invalidBookmarkRow(let detail) = context?.context else { return invalidContext }
            return .invalidBookmarkRow(id: detail.id, reason: detail.reason)
        case .invalidRendererEventID:
            guard case .invalidRendererEventID(let detail) = context?.context else { return invalidContext }
            return .invalidRendererEventID(detail.value)
        case .storeUnexpected:
            guard case .unexpected(let detail) = context?.context else { return .unexpected(message) }
            return .unexpected(detail.diagnostic)
        case .duplicateContent, .duplicateURL:
            guard case .duplicateSource(let detail) = context?.context,
                  let byteSize = Int(exactly: detail.byteSize) else { return invalidContext }
            // ErrorDetails carries only the identifying subset of a source summary.
            let unknownDate = Date(timeIntervalSince1970: 0)
            let source = DaemonSourceSummary(id: detail.id, filename: detail.filename, ext: detail.ext,
                mimeType: detail.hasMimeType ? detail.mimeType : nil, byteSize: byteSize,
                createdAt: unknownDate, updatedAt: unknownDate, version: 0, role: "primary")
            return code == .duplicateContent ? .duplicateContent(source) : .duplicateURL(source)
        case .pageConflict:
            guard case .pageConflict(let detail) = context?.context else { return invalidContext }
            return .pageConflict(.init(pageID: detail.pageID, expectedVersionID: detail.expectedVersionID,
                actualVersionID: detail.hasActualVersionID ? detail.actualVersionID : nil))
        case .pageCreateConflict:
            guard case .pageCreateConflict(let detail) = context?.context else { return invalidContext }
            return .pageCreateConflict(.init(pageID: detail.pageID, title: detail.title,
                actualVersionID: detail.hasActualVersionID ? detail.actualVersionID : nil))
        case .pageExpectedTargetMissing:
            guard case .pageExpectedTargetMissing(let detail) = context?.context else { return invalidContext }
            return .pageExpectedTargetMissing(.init(pageID: detail.hasPageID ? detail.pageID : nil,
                expectedHeadVersionID: detail.expectedHeadVersionID, title: detail.title))
        case .strategyRevisionConflict:
            guard case .strategyRevisionConflict(let detail) = context?.context else { return invalidContext }
            return .strategyRevisionConflict(.init(
                expectedRevision: detail.hasExpectedRevision ? detail.expectedRevision : nil,
                currentRevision: detail.hasCurrentRevision ? detail.currentRevision : nil,
                currentStrategy: nil))
        case .sourceMarkdownConflict:
            guard case .sourceMarkdownConflict(let detail) = context?.context else { return invalidContext }
            return .sourceMarkdownConflict(.init(sourceID: detail.sourceID, expectedHead: detail.expectedHead,
                currentHead: detail.hasCurrentHead ? detail.currentHead : nil))
        case .storeEpochMismatch:
            guard case .epochMismatch(let detail) = context?.context else { return invalidContext }
            return .epochMismatch(expectedEpoch: detail.expectedEpoch, actualEpoch: detail.actualEpoch)
        case .outcomeUnknown:
            guard case .outcomeUnknown(let detail) = context?.context else { return invalidContext }
            return .outcomeUnknown(detail.diagnostic)
        }
    }

    private enum IdentifierArm { case page, chat, source, sourceVersion, sourceMarkdownVersion, noProcessedMarkdownSource }
    private enum DiagnosticArm { case open, unexpected, outcomeUnknown }

    private static func identifierContext(
        _ arm: IdentifierArm,
        _ value: String
    ) -> AppDaemonWorkloadErrorContext {
        var context = AppDaemonWorkloadErrorContext()
        switch arm {
        case .page: context.context = .page(.with { $0.value = bounded(value) })
        case .chat: context.context = .chat(.with { $0.value = bounded(value) })
        case .source: context.context = .source(.with { $0.value = bounded(value) })
        case .sourceVersion: context.context = .sourceVersion(.with { $0.value = bounded(value) })
        case .sourceMarkdownVersion: context.context = .sourceMarkdownVersion(.with { $0.value = bounded(value) })
        case .noProcessedMarkdownSource: context.context = .noProcessedMarkdownSource(.with { $0.value = bounded(value) })
        }
        return context
    }

    private static func diagnosticContext(
        _ arm: DiagnosticArm, _ diagnostic: String
    ) -> AppDaemonWorkloadErrorContext {
        var context = AppDaemonWorkloadErrorContext()
        let value = AppDaemonWorkloadErrorContext.Diagnostic.with { $0.diagnostic = bounded(diagnostic) }
        switch arm {
        case .open: context.context = .open(value)
        case .unexpected: context.context = .unexpected(value)
        case .outcomeUnknown: context.context = .outcomeUnknown(value)
        }
        return context
    }

    private static func sqliteContext(_ code: Int32, _ diagnostic: String) -> AppDaemonWorkloadErrorContext {
        .with { $0.context = .sqlite(.with { $0.code = code; $0.diagnostic = bounded(diagnostic) }) }
    }

    private static func deletionContext(_ blockers: DaemonDeletionBlockers) -> AppDaemonWorkloadErrorContext {
        .with { context in
            context.context = .deletionBlockers(.with { payload in
                payload.blockers = blockers.ordered.map { blocker in
                    .with {
                        $0.sourceID = bounded(blocker.sourceID)
                        $0.pageVersionID = bounded(blocker.pageVersionID)
                        $0.pageID = bounded(blocker.pageID)
                    }
                }
            })
        }
    }

    private static func invalidBookmarkContext(_ id: String, _ reason: String) -> AppDaemonWorkloadErrorContext {
        .with { $0.context = .invalidBookmarkRow(.with { $0.id = bounded(id); $0.reason = bounded(reason) }) }
    }

    private static func invalidRendererContext(_ value: String) -> AppDaemonWorkloadErrorContext {
        .with { $0.context = .invalidRendererEventID(.with { $0.value = bounded(value) }) }
    }

    private static func sourceSummaryContext(_ summary: DaemonSourceSummary) -> AppDaemonWorkloadErrorContext {
        .with { $0.context = .duplicateSource(.with {
            $0.id = bounded(summary.id); $0.filename = bounded(summary.filename)
            $0.ext = bounded(summary.ext); $0.byteSize = Int64(summary.byteSize)
            if let mimeType = summary.mimeType { $0.mimeType = bounded(mimeType) }
        }) }
    }

    private static func pageConflictContext(_ detail: DaemonPageConflictDetail) -> AppDaemonWorkloadErrorContext {
        .with { $0.context = .pageConflict(.with {
            $0.pageID = bounded(detail.pageID); $0.expectedVersionID = bounded(detail.expectedVersionID)
            if let actual = detail.actualVersionID { $0.actualVersionID = bounded(actual) }
        }) }
    }

    private static func pageCreateConflictContext(_ detail: DaemonPageCreateConflictDetail) -> AppDaemonWorkloadErrorContext {
        .with { $0.context = .pageCreateConflict(.with {
            $0.pageID = bounded(detail.pageID); $0.title = bounded(detail.title)
            if let actual = detail.actualVersionID { $0.actualVersionID = bounded(actual) }
        }) }
    }

    private static func pageExpectedTargetMissingContext(_ detail: DaemonPageExpectedTargetMissingDetail) -> AppDaemonWorkloadErrorContext {
        .with { $0.context = .pageExpectedTargetMissing(.with {
            if let pageID = detail.pageID { $0.pageID = bounded(pageID) }
            $0.expectedHeadVersionID = bounded(detail.expectedHeadVersionID); $0.title = bounded(detail.title)
        }) }
    }

    private static func strategyRevisionContext(_ detail: DaemonStrategyConflictDetail) -> AppDaemonWorkloadErrorContext {
        .with { $0.context = .strategyRevisionConflict(.with {
            if let expected = detail.expectedRevision { $0.expectedRevision = expected }
            if let current = detail.currentRevision { $0.currentRevision = current }
        }) }
    }

    private static func sourceMarkdownConflictContext(_ detail: DaemonSourceMarkdownConflictDetail) -> AppDaemonWorkloadErrorContext {
        .with { $0.context = .sourceMarkdownConflict(.with {
            $0.sourceID = bounded(detail.sourceID); $0.expectedHead = bounded(detail.expectedHead)
            if let current = detail.currentHead { $0.currentHead = bounded(current) }
        }) }
    }

    private static func epochContext(_ expected: UInt64, _ actual: UInt64) -> AppDaemonWorkloadErrorContext {
        .with { $0.context = .epochMismatch(.with { $0.expectedEpoch = expected; $0.actualEpoch = actual }) }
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
    static let errorDetailsVersion: UInt32 = 2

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
            if let context { $0.context = context }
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
                   // Version 1 is the legacy form of the same stable fields;
                   // version 2 adds the optional typed workload context.
                   (decoded.version == 1 || decoded.version == AppDaemonFailure.errorDetailsVersion),
                   let code = Code(detailsCode: decoded.code),
                    Self.contextIsValid(decoded.context, for: code) {
                    return AppDaemonFailure(
                        code: code,
                        message: decoded.message.isEmpty ? rpcError.message : decoded.message,
                        retryable: decoded.retryable,
                        context: decoded.hasContext ? decoded.context : nil,
                        daemonInstanceID: decoded.daemonInstanceID.isEmpty
                            ? nil : decoded.daemonInstanceID)
                }
            }
        }
        return AppDaemonFailure(code: Self.fallbackCode(for: rpcError.code),
                                message: rpcError.message, isTransportFailure: true)
    }

    private static func contextIsValid(
        _ context: AppDaemonWorkloadErrorContext?,
        for code: Code
    ) -> Bool {
        switch (code, context?.context) {
        // Reply mappers can send storeUnexpected with only a message.
        case (.storeUnexpected, .none): return true
        // Other workload codes require their matching typed arm.
        case (.pageNotFound, .page), (.chatNotFound, .chat),
             (.sourceNotFound, .source), (.sourceVersionNotFound, .sourceVersion),
             (.sourceMarkdownVersionNotFound, .sourceMarkdownVersion),
             (.noProcessedMarkdown, .noProcessedMarkdownSource),
             (.deletionRestricted, .deletionBlockers),
             (.invalidBookmarkRow, .invalidBookmarkRow),
             (.invalidRendererEventID, .invalidRendererEventID),
             (.duplicateContent, .duplicateSource), (.duplicateURL, .duplicateSource),
             (.pageConflict, .pageConflict), (.pageCreateConflict, .pageCreateConflict),
             (.pageExpectedTargetMissing, .pageExpectedTargetMissing),
             (.strategyRevisionConflict, .strategyRevisionConflict),
             (.sourceMarkdownConflict, .sourceMarkdownConflict),
             (.storeEpochMismatch, .epochMismatch), (.storeSqlite, .sqlite),
             (.storeOpenFailed, .open), (.storeUnexpected, .unexpected),
             (.outcomeUnknown, .outcomeUnknown): return true
        // A workload code with NO context is invalid — its required arm is
        // missing (the decoder never parses `message` to recover values).
        case (.storeOpenFailed, .none), (.storeSqlite, .none),
             (.pageNotFound, .none), (.chatNotFound, .none),
             (.sourceNotFound, .none), (.sourceVersionNotFound, .none),
             (.sourceMarkdownVersionNotFound, .none),
             (.noProcessedMarkdown, .none), (.deletionRestricted, .none),
             (.invalidBookmarkRow, .none), (.invalidRendererEventID, .none),
             (.duplicateContent, .none),
             (.duplicateURL, .none), (.pageConflict, .none),
             (.pageCreateConflict, .none), (.pageExpectedTargetMissing, .none),
             (.strategyRevisionConflict, .none), (.sourceMarkdownConflict, .none),
             (.storeEpochMismatch, .none), (.outcomeUnknown, .none):
            return false
        // Codes without a required arm (first-slice codes, .unavailable)
        // validate WITHOUT context. An arm on such a code is a mismatch.
        case (_, .none): return true
        default: return false
        }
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
