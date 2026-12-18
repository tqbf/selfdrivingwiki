#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiDaemonGRPCContract

extension GRPCStoreMapping {
    /// Operation raw value + executor result JSON → proto reply oneof arm.
    /// Throws AppDaemonFailure(code: .invalidRequest, ...) for unmappable input.
    public static func smallReply(
        operation: String,
        resultJSON: Data
    ) throws -> AppDaemonStoreSmallReply.OneOf_Operation {
        let decoder = JSONDecoder()
        func decode<T: Decodable>(_ type: T.Type) throws -> T {
            do {
                return try decoder.decode(type, from: resultJSON)
            } catch {
                throw AppDaemonFailure(code: .invalidRequest, message: "Invalid SMALL reply for \(operation): \(error)")
            }
        }

        switch DaemonStoreOperation(rawValue: operation) {
        case .activeContentVersion:
            return try .activeContentVersion(smallReplyActiveContentVersion(decode(DaemonActiveContentVersionReply.self)))
        case .activeExtractionProvenance:
            return try .activeExtractionProvenance(smallReplyActiveExtractionProvenance(decode(DaemonActiveExtractionProvenanceReply.self)))
        case .chatAttachments:
            return try .chatAttachments(smallReplyChatAttachments(decode(DaemonChatAttachmentsReply.self)))
        case .chatTranscriptCheckpoint:
            return try .chatTranscriptCheckpoint(smallReplyChatTranscriptCheckpoint(decode(DaemonChatTranscriptCheckpointReply.self)))
        case .chatUsageSummary:
            return try .chatUsageSummary(smallReplyChatUsageSummary(decode(DaemonChatUsageSummaryReply.self)))
        case .fetchState:
            return try .fetchState(smallReplyFetchState(decode(DaemonFetchStateReply.self)))
        case .getChat:
            return try .getChat(smallReplyGetChat(decode(DaemonGetChatReply.self)))
        case .getMetadata:
            return try .getMetadata(smallReplyGetMetadata(decode(DaemonGetMetadataReply.self)))
        case .getWikiStrategyState:
            return try .getWikiStrategyState(smallReplyGetWikiStrategyState(decode(DaemonGetWikiStrategyStateReply.self)))
        case .hasImageSiblings:
            return try .hasImageSiblings_p(smallReplyHasImageSiblings(decode(DaemonHasImageSiblingsReply.self)))
        case .hasProcessedMarkdown:
            return try .hasProcessedMarkdown_p(smallReplyHasProcessedMarkdown(decode(DaemonHasProcessedMarkdownReply.self)))
        case .initialContentVersion:
            return try .initialContentVersion(smallReplyInitialContentVersion(decode(DaemonInitialContentVersionReply.self)))
        case .pageHeadSources:
            return try .pageHeadSources(smallReplyPageHeadSources(decode(DaemonPageHeadSourcesReply.self)))
        case .pageHeadVersionID:
            return try .pageHeadVersionID(smallReplyPageHeadVersionID(decode(DaemonPageHeadVersionIDReply.self)))
        case .pageOKFMetadata:
            return try .pageOkfMetadata(smallReplyPageOKFMetadata(decode(DaemonPageOKFMetadataReply.self)))
        case .pageOrigin:
            return try .pageOrigin(smallReplyPageOrigin(decode(DaemonPageOriginReply.self)))
        case .pageVersionSources:
            return try .pageVersionSources(smallReplyPageVersionSources(decode(DaemonPageVersionSourcesReply.self)))
        case .rendererInputByteCount:
            return try .rendererInputByteCount(smallReplyRendererInputByteCount(decode(DaemonRendererInputByteCountReply.self)))
        case .rendererSourcePreference:
            return try .rendererSourcePreference(smallReplyRendererSourcePreference(decode(DaemonRendererSourcePreferenceReply.self)))
        case .rendererSourcePresentation:
            return try .rendererSourcePresentation(smallReplyRendererSourcePresentation(decode(DaemonRendererSourcePresentationReply.self)))
        case .resolveChatByTitle:
            return try .resolveChatByTitle(smallReplyResolveChatByTitle(decode(DaemonResolveChatByTitleReply.self)))
        case .resolveSourceByName:
            return try .resolveSourceByName(smallReplyResolveSourceByName(decode(DaemonResolveSourceByNameReply.self)))
        case .resolveTitleToID:
            return try .resolveTitleToID(smallReplyResolveTitleToID(decode(DaemonResolveTitleToIDReply.self)))
        case .searchSimilar:
            return try .searchSimilar(smallReplySearchSimilar(decode(DaemonSearchSimilarReply.self)))
        case .searchSimilarChats:
            return try .searchSimilarChats(smallReplySearchSimilarChats(decode(DaemonSearchSimilarChatsReply.self)))
        case .searchSimilarSources:
            return try .searchSimilarSources(smallReplySearchSimilarSources(decode(DaemonSearchSimilarSourcesReply.self)))
        case .setMetadata:
            return try .setMetadata(smallReplySetMetadata(decode(DaemonSetMetadataReply.self)))
        case .sourceMarkdownOKFMetadata:
            return try .sourceMarkdownOkfMetadata(smallReplySourceMarkdownOKFMetadata(decode(DaemonSourceMarkdownOKFMetadataReply.self)))
        case .sourceMatchingURLIdentity:
            return try .sourceMatchingURLIdentity(smallReplySourceMatchingURLIdentity(decode(DaemonSourceMatchingURLIdentityReply.self)))
        case .sourceOrigin:
            return try .sourceOrigin(smallReplySourceOrigin(decode(DaemonSourceOriginReply.self)))
        case .sourceVersion:
            return try .sourceVersion(smallReplySourceVersion(decode(DaemonSourceVersionReply.self)))
        case .vacuumActivities:
            return try .vacuumActivities(smallReplyVacuumActivities(decode(DaemonVacuumActivitiesReply.self)))
        case .vacuumBlobs:
            return try .vacuumBlobs(smallReplyVacuumBlobs(decode(DaemonVacuumBlobsReply.self)))
        case .vacuumPageVersions:
            return try .vacuumPageVersions(smallReplyVacuumPageVersions(decode(DaemonVacuumPageVersionsReply.self)))
        case .wikiStrategyRevision:
            return try .wikiStrategyRevision(smallReplyWikiStrategyRevision(decode(DaemonWikiStrategyRevisionReply.self)))
        case .workspacePageVersion:
            return try .workspacePageVersion(smallReplyWorkspacePageVersion(decode(DaemonWorkspacePageVersionReply.self)))
        case .workspaceSummary:
            return try .workspaceSummary(smallReplyWorkspaceSummary(decode(DaemonWorkspaceSummaryReply.self)))
        case nil:
            throw AppDaemonFailure(code: .invalidRequest, message: "Unknown store operation: \(operation)")
        case .payloadBegin, .payloadChunk, .payloadCommit, .payloadRead, .resolveOutcome,
             .sessionBootstrap, .sinkHandshake, .upgradeSearchIndex,
             .chatMessages, .deletionImpact, .embedDescriptors, .listAllChatsOrderedByID,
             .listBookmarkNodes, .listChats, .listPages, .listPersistedChatTurns, .listSources,
             .markedSourceIDs, .pageEditHistory, .pagesCitingSources, .pageVersionHistory,
             .processedMarkdownAgentNames, .processedMarkdownAlternatives, .processedMarkdownHistory,
             .readChatTranscriptPage, .recentLogEntries, .siblingImageResolvers, .sourceDerivedChains,
             .sourceEditHistory, .sourceOriginsBySource, .sourcesWithPendingFormatJobs,
             .workspaceConflicts, .workspaceRefs, .addSnapshotImage, .addSource, .appendChatMessages,
             .appendChatTranscriptItems, .appendContentVersion, .appendDerivedMarkdown,
             .appendFetchMarkdown, .appendHostSpeechTranscript, .appendInstalledPackageMarkdown,
             .appendPageVersion, .dedupProcessedMarkdown, .appendProcessedMarkdown, .appendUserProcessedMarkdown,
             .attachAcquiredBytes, .checkpointStreamingMessage, .claimNextPersistedChatTurn,
             .createPage, .enqueuePersistedChatTurn, .finishPersistedChatTurn, .getPage, .getWikiIndex,
             .getWikiStrategy, .missingChatEmbeddingWork, .missingPageEmbeddingWork,
             .missingSourceEmbeddingWork, .pageVersionBody, .processedMarkdownHead,
             .processedMarkdownVersion, .recordMarkdownExtraction, .saveWikiStrategy,
             .setWorkspaceIndexBody, .sourceContent, .storeChatChunks, .storePageChunks,
             .storeSourceChunks, .updatePage, .updateWikiIndex, .upsertPage, .workspacePageBody,
             .workspaceWritePage, .abandonWorkspace, .addBytelessSource, .appendLog,
             .cancelUnclaimedPersistedChatTurn, .correctPageOKFVerification,
             .correctSourceMarkdownOKFVerification, .createBookmarkNode, .createChat,
             .createWorkspace, .deleteBookmarkNode, .deleteChat, .deleteResources, .ensureFetchActivity,
             .finalizeStaleDrafts, .markFetchComplete, .markPersistedChatTurnProviderSubmitted,
             .markSourceIngested, .moveBookmarkNode, .reapStaleWorkspaces, .recordPageOKFVerification,
             .recordSourceMarkdownOKFVerification, .removeRendererSourcePresentation,
             .renameBookmarkFolder, .renameChat, .renameSource, .repairMIME, .replaceLinks,
             .restorePage, .retargetBookmarkNode, .revertPage, .setActiveMarkdown, .setChatAttachments,
             .setChatTitleIf, .setChatTitleIfEmpty, .setPageOKFFreshness, .setPageOKFStatus,
             .setRendererSourcePreference, .setRendererSourcePresentation, .setSourceDisplayName,
             .setSourceMarkdownOKFFreshness, .setSourceMarkdownOKFStatus, .updateChatAcpSessionId,
             .updateChatModelAndThinkingSelection, .updateChatModelOverride, .updateMessageSummary,
             .updatePersistedChatTurnUsage, .workspaceMerge, .workspaceRefresh,
             .workspaceResolveConflict, .workspaceRetryMerge:
            throw AppDaemonFailure(code: .invalidRequest, message: "Not a SMALL store operation: \(operation)")
        }
    }
}
#endif
