#if os(macOS)
import WikiDaemonContract
import WikiDaemonGRPCContract
import WikiFSTypes

extension GRPCStoreMapping {
    public static func queueKind(_ kind: AppDaemonQueueKind, operation: String) throws -> AppDaemonQueueKind {
        switch kind {
        case .ingestion, .transcription: return kind
        case .unspecified, .UNRECOGNIZED:
            throw AppDaemonFailure(code: .invalidRequest, message: "Missing or invalid \(operation) queue kind")
        }
    }

    public static func queueItemID(_ id: AppDaemonQueueItemId, present: Bool, operation: String) throws -> QueueItemID {
        guard present, isCanonicalMutationRequestID(id.value) else {
            throw AppDaemonFailure(code: .invalidRequest, message: "Missing or invalid \(operation) queue item ID")
        }
        return QueueItemID(rawValue: id.value)
    }

    public static func queueWikiID(_ id: AppDaemonWikiId, present: Bool, operation: String) throws -> WikiID {
        guard present, isCanonicalMutationRequestID(id.value) else {
            throw AppDaemonFailure(code: .invalidRequest, message: "Missing or invalid \(operation) wiki ID")
        }
        return WikiID(rawValue: id.value)
    }

    public static func queueSourceID(_ id: AppDaemonSourceId) throws -> SourceID {
        guard isCanonicalMutationRequestID(id.value) else {
            throw AppDaemonFailure(code: .invalidRequest, message: "Invalid EnqueueItem source ID")
        }
        return SourceID(rawValue: id.value)
    }

    public static func queueLintPageID(_ id: AppDaemonPageId) throws -> PageID {
        guard isCanonicalMutationRequestID(id.value) else {
            throw AppDaemonFailure(code: .invalidRequest, message: "Invalid EnqueueItem page ID")
        }
        return PageID(rawValue: id.value)
    }

    private static let queueReportSummaryBatchLimit = 1_000

    public static func queueReportSummaryIDs(_ request: AppDaemonLoadQueueReportSummariesRequest) throws -> [QueueItemID] {
        guard request.itemIds.count <= queueReportSummaryBatchLimit else {
            throw AppDaemonFailure(code: .invalidRequest, message: "LoadQueueReportSummaries exceeds the queue item batch limit")
        }
        return try request.itemIds.map { try queueItemID($0, present: true, operation: "LoadQueueReportSummaries") }
    }

    public static func relinquishQueueRequest(_ request: AppDaemonRelinquishQueueRequest) throws -> QueueRelinquishmentRequest {
        guard request.hasExpectedEpoch else {
            throw AppDaemonFailure(code: .invalidRequest, message: "Missing RelinquishQueue expected epoch")
        }
        return QueueRelinquishmentRequest(expectedEpoch: QueueOwnershipEpoch(rawValue: request.expectedEpoch.value))
    }
}
#endif
