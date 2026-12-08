#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiDaemonGRPCContract

extension GRPCStoreMapping {
    public static func stagingRequest(
        _ request: AppDaemonBeginPayloadUploadRequest
    ) throws -> Data {
        // The legacy staging contract has no purpose field.
        try JSONEncoder().encode(DaemonPayloadBeginRequest(
            declaredByteCount: stagingInt(request.totalBytes, field: "total bytes"),
            sha256Hex: stagingHex(request.sha256)))
    }

    public static func stagingRequest(
        _ request: AppDaemonAppendPayloadChunkRequest
    ) throws -> Data {
        try JSONEncoder().encode(DaemonPayloadChunkRequest(
            uploadID: stagingID(request.uploadID, field: "upload ID"),
            orderIndex: stagingInt(request.chunkIndex, field: "chunk index"),
            bytes: request.chunk, runningSHA256Hex: stagingHex(request.runningSha256)))
    }

    public static func stagingRequest(
        _ request: AppDaemonCommitPayloadUploadRequest
    ) throws -> Data {
        try JSONEncoder().encode(DaemonPayloadCommitRequest(
            uploadID: stagingID(request.uploadID, field: "upload ID")))
    }

    public static func stagingRequest(
        _ request: AppDaemonReadPayloadChunkRequest
    ) throws -> DaemonPayloadReadRequest {
        guard request.hasHandle else { throw invalidStagingValue("handle") }
        return try DaemonPayloadReadRequest(
            handleID: stagingID(request.handle.id, field: "handle ID"),
            chunkIndex: stagingInt(request.chunkIndex, field: "chunk index"))
    }

    public static func stagingWikiID(_ wikiID: AppDaemonWikiId, present: Bool) throws -> String {
        guard present, !wikiID.value.isEmpty else { throw invalidStagingValue("wiki ID") }
        return wikiID.value
    }

    public static func resolveOutcomeRequest(
        _ request: AppDaemonResolveStoreOutcomeRequest
    ) throws -> DaemonResolveOutcomeRequest {
        let wikiID = try stagingWikiID(request.wikiID, present: request.hasWikiID)
        guard request.hasStamp else { throw invalidStagingValue("mutation stamp") }
        let requestID = try stagingID(request.stamp.requestID, field: "mutation request ID")
        guard isCanonicalMutationRequestID(requestID) else {
            throw invalidStagingValue("mutation request ID")
        }
        guard let operation = mutationOperationsByArm[request.originalArm] else {
            throw invalidStagingValue("original mutation arm")
        }
        guard request.originalPayloadDigest.count == 32 else {
            throw invalidStagingValue("original payload digest")
        }
        // The ledger hashes the operation raw value followed by the exact
        // legacy payload bytes. The caller supplies that complete digest;
        // hashing it again with the operation would not match the ledger.
        return DaemonResolveOutcomeRequest(
            wikiID: wikiID,
            stamp: DaemonMutationStamp(requestID: requestID, expectedEpoch: request.stamp.expectedEpoch),
            operation: operation.rawValue,
            payloadFingerprintSHA256Hex: stagingHex(request.originalPayloadDigest))
    }

    public static func mutationOutcomeArm(for operation: DaemonStoreOperation) -> UInt32? {
        mutationOperationsByArm.first { $0.value == operation }?.key
    }

    // StoreMutationRequest.operation field numbers, not enum ordinals.
    private static let mutationOperationsByArm: [UInt32: DaemonStoreOperation] = [
        1: .abandonWorkspace, 2: .addBytelessSource, 3: .appendLog,
        4: .cancelUnclaimedPersistedChatTurn, 5: .correctPageOKFVerification,
        6: .correctSourceMarkdownOKFVerification, 7: .createBookmarkNode,
        8: .createChat, 9: .createWorkspace, 10: .deleteBookmarkNode,
        11: .deleteChat, 12: .deleteResources, 13: .ensureFetchActivity,
        14: .finalizeStaleDrafts, 15: .markFetchComplete,
        16: .markPersistedChatTurnProviderSubmitted, 17: .markSourceIngested,
        18: .moveBookmarkNode, 19: .reapStaleWorkspaces, 20: .recordPageOKFVerification,
        21: .recordSourceMarkdownOKFVerification, 22: .removeRendererSourcePresentation,
        23: .renameBookmarkFolder, 24: .renameChat, 25: .renameSource, 26: .repairMIME,
        27: .replaceLinks, 28: .restorePage, 29: .retargetBookmarkNode, 30: .revertPage,
        31: .setActiveMarkdown, 32: .setChatAttachments, 33: .setChatTitleIf,
        34: .setChatTitleIfEmpty, 35: .setPageOKFFreshness, 36: .setPageOKFStatus,
        37: .setRendererSourcePreference, 38: .setRendererSourcePresentation,
        39: .setSourceDisplayName, 40: .setSourceMarkdownOKFFreshness,
        41: .setSourceMarkdownOKFStatus, 42: .updateChatAcpSessionId,
        43: .updateChatModelAndThinkingSelection, 44: .updateChatModelOverride,
        45: .updateMessageSummary, 46: .updatePersistedChatTurnUsage,
        47: .workspaceMerge, 48: .workspaceRefresh, 49: .workspaceResolveConflict,
        50: .workspaceRetryMerge,
    ]

    private static func stagingInt(_ value: UInt64, field: String) throws -> Int {
        guard let result = Int(exactly: value) else { throw invalidStagingValue(field) }
        return result
    }

    private static func stagingID(_ data: Data, field: String) throws -> String {
        guard let result = String(data: data, encoding: .utf8), !result.isEmpty else {
            throw invalidStagingValue(field)
        }
        return result
    }

    private static func stagingHex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private static func invalidStagingValue(_ field: String) -> AppDaemonFailure {
        AppDaemonFailure(code: .invalidRequest, message: "Missing or invalid \(field)")
    }
}
#endif
