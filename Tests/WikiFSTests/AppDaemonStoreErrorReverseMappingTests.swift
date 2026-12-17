#if os(macOS)
import Foundation
import GRPCCore
import Testing
import WikiDaemonContract
import WikiDaemonGRPC

struct AppDaemonStoreErrorReverseMappingTests {
    @Test func legacyCasesRoundTrip() {
        let date = Date(timeIntervalSince1970: 0)
        let source = DaemonSourceSummary(id: "source", filename: "fixture.pdf", ext: "pdf",
            mimeType: "application/pdf", byteSize: 128, createdAt: date, updatedAt: date, version: 0, role: "primary")
        let blocker = DaemonProvenanceDeletionBlocker(sourceID: "source", pageVersionID: "version", pageID: "page")
        let errors: [DaemonStoreError] = [
            .open("cannot open"), .sqlite(code: 19, message: "constraint"),
            .notFound("page"), .chatNotFound("chat"), .sourceNotFound("source"),
            .sourceVersionNotFound("source version"), .sourceMarkdownVersionNotFound("markdown version"),
            .noProcessedMarkdown("source"), .deletionRestricted(.init(ordered: [blocker])),
            .invalidBookmarkRow(id: "bookmark", reason: "invalid kind"), .invalidRendererEventID("bad ID"),
            .unexpected("diagnostic"), .duplicateContent(source), .duplicateURL(source),
            .pageConflict(.init(pageID: "page", expectedVersionID: "old", actualVersionID: "new")),
            .pageCreateConflict(.init(pageID: "page", title: "Title", actualVersionID: nil)),
            .pageExpectedTargetMissing(.init(pageID: nil, expectedHeadVersionID: "old", title: "Title")),
            .strategyRevisionConflict(.init(expectedRevision: 1, currentRevision: 2, currentStrategy: nil)),
            .sourceMarkdownConflict(.init(sourceID: "source", expectedHead: "old", currentHead: "new")),
            .epochMismatch(expectedEpoch: 1, actualEpoch: 2), .daemonUnavailable("daemon unavailable"),
            .outcomeUnknown("outcome evicted"),
        ]
        for error in errors {
            let failure = AppDaemonFailure(storeError: error)
            #expect(failure.storeError == error)
            #expect(!failure.isTransportFailure)
        }
    }

    @Test(arguments: AppDaemonFailure.Code.allCases)
    func everyCodeCanConvertWithoutContext(code: AppDaemonFailure.Code) {
        let message = "fixture"
        let result = AppDaemonFailure(code: code, message: message).storeError
        switch code {
        case .unavailable, .unauthenticated, .deadlineExceeded, .resourceExhausted:
            #expect(result == .daemonUnavailable(message))
        case .invalidRequest, .capabilityMismatch, .resyncRequired, .wikiNotFound,
             .queueOwnershipTransition, .operationFailed, .invalidEnvelope, .storeUnexpected:
            #expect(result == .unexpected(message))
        default:
            #expect(result == .unexpected("Invalid store error context for \(code)"))
        }
    }

    @Test func bareRPCStatusIsTransportFailure() {
        let failure = AppDaemonFailure.error(from: RPCError(code: .unavailable, message: "connection closed"))
        #expect(failure.isTransportFailure)
    }
}
#endif
