#if os(macOS)
import Foundation
import GRPCCore
import GRPCProtobuf
import SwiftProtobuf
import Testing
import WikiDaemonContract
import WikiDaemonGRPC
import WikiDaemonGRPCContract

/// Round-trip contract for the typed workload error context (review fix on
/// PR #1490): every DaemonStoreError maps to its stable numeric code, its
/// required WorkloadErrorContext arm, and a STABLE non-payload message;
/// the decoder validates the required arm and never parses `message`.
/// A workload code with a missing or mismatched arm decodes conservatively.
@Suite("App Daemon workload error context")
struct AppDaemonWorkloadErrorContextTests {

    /// Encode → pack into grpc-status-details-bin → decode.
    static func roundTrip(_ failure: AppDaemonFailure) -> AppDaemonFailure {
        let status = failure.googleRPCStatus(instanceID: "instance-test")
        let bytes: Data = (try? status.serializedBytes()) ?? Data()
        var metadata = GRPCCore.Metadata()
        metadata.addBinary([UInt8](bytes), forKey: "grpc-status-details-bin")
        return AppDaemonFailure.error(from: RPCError(
            code: status.code, message: status.message, metadata: metadata))
    }

    @Test(arguments: ["Invalid committed payload metadata", "Invalid committed payload digest", "Invalid payload read metadata"])
    func messageOnlyStoreUnexpectedRoundTrip(message: String) {
        let decoded = Self.roundTrip(.init(code: .storeUnexpected, message: message))
        #expect(decoded.code == .storeUnexpected)
        #expect(decoded.context == nil)
        #expect(!decoded.isTransportFailure)
        #expect(decoded.storeError == .unexpected(message))
    }

    @Test("storeUnexpected prefers its typed diagnostic over the status message")
    func typedStoreUnexpectedRoundTrip() {
        let decoded = Self.roundTrip(.init(storeError: .unexpected("staging invariant")))
        #expect(decoded.message == "unexpected store failure")
        #expect(!decoded.isTransportFailure)
        #expect(decoded.storeError == .unexpected("staging invariant"))
    }

    @Test("every store error round-trips code, context arm and stable message")
    func storeErrorRoundTrip() {
        let cases: [(DaemonStoreError, AppDaemonFailure.Code, AppDaemonWorkloadErrorContext.OneOf_Context?, String)] = [
            (.open("db locked"), .storeOpenFailed, .open(.with { $0.diagnostic = "db locked" }), "store open failed"),
            (.sqlite(code: 11, message: "corrupt"), .storeSqlite, .sqlite(.with { $0.code = 11; $0.diagnostic = "corrupt" }), "sqlite failure"),
            (.notFound("p-1"), .pageNotFound, .page(.with { $0.value = "p-1" }), "page not found"),
            (.chatNotFound("c-1"), .chatNotFound, .chat(.with { $0.value = "c-1" }), "chat not found"),
            (.sourceNotFound("s-1"), .sourceNotFound, .source(.with { $0.value = "s-1" }), "source not found"),
            (.sourceVersionNotFound("sv-1"), .sourceVersionNotFound, .sourceVersion(.with { $0.value = "sv-1" }), "source version not found"),
            (.sourceMarkdownVersionNotFound("sm-1"), .sourceMarkdownVersionNotFound, .sourceMarkdownVersion(.with { $0.value = "sm-1" }), "source Markdown version not found"),
            (.noProcessedMarkdown("s-2"), .noProcessedMarkdown, .noProcessedMarkdownSource(.with { $0.value = "s-2" }), "processed Markdown unavailable"),
            (.invalidBookmarkRow(id: "b-1", reason: "bad row"), .invalidBookmarkRow, .invalidBookmarkRow(.with { $0.id = "b-1"; $0.reason = "bad row" }), "invalid bookmark row"),
            (.invalidRendererEventID("r-1"), .invalidRendererEventID, .invalidRendererEventID(.with { $0.value = "r-1" }), "invalid renderer event ID"),
            (.unexpected("invariant"), .storeUnexpected, .unexpected(.with { $0.diagnostic = "invariant" }), "unexpected store failure"),
            (.pageConflict(.init(pageID: "p-2", expectedVersionID: "v1", actualVersionID: "v2")), .pageConflict, .pageConflict(.with { $0.pageID = "p-2"; $0.expectedVersionID = "v1"; $0.actualVersionID = "v2" }), "page head conflict"),
            (.strategyRevisionConflict(.init(expectedRevision: 3, currentRevision: 4, currentStrategy: nil)), .strategyRevisionConflict, .strategyRevisionConflict(.with { $0.expectedRevision = 3; $0.currentRevision = 4 }), "strategy revision conflict"),
            (.sourceMarkdownConflict(.init(sourceID: "s-3", expectedHead: "h1", currentHead: "h2")), .sourceMarkdownConflict, .sourceMarkdownConflict(.with { $0.sourceID = "s-3"; $0.expectedHead = "h1"; $0.currentHead = "h2" }), "source Markdown conflict"),
            (.epochMismatch(expectedEpoch: 7, actualEpoch: 8), .storeEpochMismatch, .epochMismatch(.with { $0.expectedEpoch = 7; $0.actualEpoch = 8 }), "daemon epoch mismatch"),
            (.daemonUnavailable("restarting"), .unavailable, nil, "daemon unavailable"),
            (.outcomeUnknown("commit lost"), .outcomeUnknown, .outcomeUnknown(.with { $0.diagnostic = "commit lost" }), "mutation outcome unknown"),
        ]
        for (storeError, expectedCode, expectedArm, expectedMessage) in cases {
            let failure = AppDaemonFailure(storeError: storeError)
            let decoded = Self.roundTrip(failure)
            #expect(decoded.code == expectedCode, "\(expectedCode) code round-trip")
            #expect(decoded.message == expectedMessage, "\(expectedCode) message stays stable")
            switch (decoded.context?.context, expectedArm) {
            case (.none, .none):
                break
            case (.some(let got), .some(let want)):
                #expect(got == want, "\(expectedCode) context arm round-trip")
            default:
                Issue.record("\(expectedCode): context arm presence mismatch")
            }
        }
    }

    @Test("duplicate-content contexts carry the existing source identity")
    func duplicateContexts() throws {
        let summary = DaemonSourceSummary(
            id: "s-9", filename: "a.pdf", ext: "pdf", mimeType: nil,
            byteSize: 12, createdAt: .distantPast, updatedAt: .distantPast,
            version: 1, role: "primary")
        for storeError in [DaemonStoreError.duplicateContent(summary), .duplicateURL(summary)] {
            let decoded = Self.roundTrip(AppDaemonFailure(storeError: storeError))
            guard case .duplicateSource(let context)? = decoded.context?.context else {
                Issue.record("\(storeError) must carry a duplicateSource arm")
                continue
            }
            #expect(context.id == "s-9")
            #expect(context.filename == "a.pdf")
        }
    }

    @Test("deletion restrictions carry the ordered blockers")
    func deletionBlockerContext() {
        // DaemonDeletionBlockers' blocker shape mirrors provenance citations;
        // construct the minimal empty form — the arm must still round-trip.
        let blockers = DaemonDeletionBlockers(ordered: [])
        let decoded = Self.roundTrip(
            AppDaemonFailure(storeError: .deletionRestricted(blockers)))
        guard case .deletionBlockers? = decoded.context?.context else {
            Issue.record("deletionRestricted must carry a deletionBlockers arm")
            return
        }
        #expect(decoded.code == .deletionRestricted)
    }

    @Test("missing required arm decodes conservatively")
    func missingArmIsConservative() throws {
        let failure = AppDaemonFailure(storeError: .notFound("p-1"))
        let status = failure.googleRPCStatus(instanceID: "instance-test")
        guard let any = status.details[0].any else {
            Issue.record("details must carry an Any")
            return
        }
        var details = try AppDaemonErrorDetails(unpackingAny: any)
        details.clearContext()  // strip the required .page arm
        let repacked = try Google_Protobuf_Any.with {
            $0.typeURL = "type.googleapis.com/\(AppDaemonErrorDetails.protoMessageName)"
            $0.value = try details.serializedBytes()
        }
        let rpcStatus = GoogleRPCStatus(
            code: status.code, message: status.message, details: [.any(repacked)])
        let bytes: Data = try rpcStatus.serializedBytes()
        var metadata = GRPCCore.Metadata()
        metadata.addBinary([UInt8](bytes), forKey: "grpc-status-details-bin")
        let decoded = AppDaemonFailure.error(from: RPCError(
            code: status.code, message: status.message, metadata: metadata))
        // The page code requires its identifier arm; without it the decoder
        // falls back conservatively instead of trusting the bare code.
        #expect(decoded.context == nil)
        #expect(decoded.daemonInstanceID == nil)
    }

    @Test("wrong arm for the code decodes conservatively")
    func wrongArmIsConservative() throws {
        let failure = AppDaemonFailure(storeError: .notFound("p-1"))
        let status = failure.googleRPCStatus(instanceID: "instance-test")
        guard let any = status.details[0].any else {
            Issue.record("details must carry an Any")
            return
        }
        var details = try AppDaemonErrorDetails(unpackingAny: any)
        details.context = AppDaemonWorkloadErrorContext.with {
            $0.context = .chat(.with { $0.value = "c-9" })  // chat arm on a page code
        }
        let repacked = try Google_Protobuf_Any.with {
            $0.typeURL = "type.googleapis.com/\(AppDaemonErrorDetails.protoMessageName)"
            $0.value = try details.serializedBytes()
        }
        let rpcStatus = GoogleRPCStatus(
            code: status.code, message: status.message, details: [.any(repacked)])
        let bytes: Data = try rpcStatus.serializedBytes()
        var metadata = GRPCCore.Metadata()
        metadata.addBinary([UInt8](bytes), forKey: "grpc-status-details-bin")
        let decoded = AppDaemonFailure.error(from: RPCError(
            code: status.code, message: status.message, metadata: metadata))
        #expect(decoded.context == nil)
        #expect(decoded.daemonInstanceID == nil)
    }

    @Test("legacy v1 details preserve stable fields")
    func legacyV1DetailsPreserveStableFields() throws {
        let details = AppDaemonErrorDetails.with {
            $0.version = 1
            $0.code = .wikiNotFound
            $0.message = "no such wiki"
            $0.retryable = false
            $0.daemonInstanceID = "legacy-instance"
        }
        let packed = try Google_Protobuf_Any.with {
            $0.typeURL = "type.googleapis.com/\(AppDaemonErrorDetails.protoMessageName)"
            $0.value = try details.serializedBytes()
        }
        let status = GoogleRPCStatus(
            code: .notFound, message: details.message, details: [.any(packed)])
        let bytes: Data = try status.serializedBytes()
        var metadata = GRPCCore.Metadata()
        metadata.addBinary([UInt8](bytes), forKey: "grpc-status-details-bin")

        let decoded = AppDaemonFailure.error(from: RPCError(
            code: status.code, message: status.message, metadata: metadata))
        #expect(decoded.code == AppDaemonFailure.Code.wikiNotFound)
        #expect(decoded.message == "no such wiki")
        #expect(decoded.daemonInstanceID == "legacy-instance")
        #expect(decoded.context == nil)
    }

    @Test("unknown details version decodes conservatively")
    func unknownVersionIsConservative() throws {
        let failure = AppDaemonFailure(storeError: .notFound("p-1"))
        let status = failure.googleRPCStatus(instanceID: "instance-test")
        guard let any = status.details[0].any else {
            Issue.record("details must carry an Any")
            return
        }
        var details = try AppDaemonErrorDetails(unpackingAny: any)
        details.version = 99  // a future semantics version this build rejects
        let repacked = try Google_Protobuf_Any.with {
            $0.typeURL = "type.googleapis.com/\(AppDaemonErrorDetails.protoMessageName)"
            $0.value = try details.serializedBytes()
        }
        let rpcStatus = GoogleRPCStatus(
            code: status.code, message: status.message, details: [.any(repacked)])
        let bytes: Data = try rpcStatus.serializedBytes()
        var metadata = GRPCCore.Metadata()
        metadata.addBinary([UInt8](bytes), forKey: "grpc-status-details-bin")
        let decoded = AppDaemonFailure.error(from: RPCError(
            code: status.code, message: status.message, metadata: metadata))
        #expect(decoded.context == nil)
    }

    @Test("non-workload codes validate without context")
    func nonWorkloadWithoutContextIsValid() {
        let decoded = Self.roundTrip(
            AppDaemonFailure(code: .unauthenticated, message: "no credential"))
        #expect(decoded.code == .unauthenticated)
        #expect(decoded.message == "no credential")
        #expect(decoded.context == nil)
    }

    @Test("non-workload code carrying an arm decodes conservatively")
    func nonWorkloadWithArmIsConservative() throws {
        let plain = AppDaemonFailure(code: .unauthenticated, message: "no credential")
        let status = plain.googleRPCStatus(instanceID: "instance-test")
        guard let any = status.details[0].any else {
            Issue.record("details must carry an Any")
            return
        }
        var details = try AppDaemonErrorDetails(unpackingAny: any)
        details.context = AppDaemonWorkloadErrorContext.with {
            $0.context = .page(.with { $0.value = "p-x" })  // arm on a code that needs none
        }
        let repacked = try Google_Protobuf_Any.with {
            $0.typeURL = "type.googleapis.com/\(AppDaemonErrorDetails.protoMessageName)"
            $0.value = try details.serializedBytes()
        }
        let rpcStatus = GoogleRPCStatus(
            code: status.code, message: status.message, details: [.any(repacked)])
        let bytes: Data = try rpcStatus.serializedBytes()
        var metadata = GRPCCore.Metadata()
        metadata.addBinary([UInt8](bytes), forKey: "grpc-status-details-bin")
        let decoded = AppDaemonFailure.error(from: RPCError(
            code: status.code, message: status.message, metadata: metadata))
        #expect(decoded.context == nil)
        #expect(decoded.daemonInstanceID == nil)
    }
}
#endif
