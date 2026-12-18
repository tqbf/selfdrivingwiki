#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiDaemonGRPCContract

extension GRPCStoreMapping {
    public static func listReply(
        operation: String,
        resultJSON: Data
    ) throws -> AppDaemonStoreListReply.OneOf_Operation {
        func decode<T: Decodable>(_ type: T.Type) throws -> T {
            do {
                return try JSONDecoder().decode(type, from: resultJSON)
            } catch {
                throw AppDaemonFailure(code: .storeUnexpected, message: "Could not decode List reply for \(operation)")
            }
        }

        switch DaemonStoreOperation(rawValue: operation) {
        case .chatMessages: return try .chatMessages(listProto(decode(DaemonChatMessagesReply.self)))
        case .deletionImpact: return try .deletionImpact(listProto(decode(DaemonDeletionImpactReply.self)))
        case .embedDescriptors: return try .embedDescriptors(listProto(decode(DaemonEmbedDescriptorsReply.self)))
        case .listAllChatsOrderedByID: return try .listAllChatsOrderedByID(listProto(decode(DaemonListAllChatsOrderedByIDReply.self)))
        case .listBookmarkNodes: return try .listBookmarkNodes(listProto(decode(DaemonListBookmarkNodesReply.self)))
        case .listChats: return try .listChats(listProto(decode(DaemonListChatsReply.self)))
        case .listPersistedChatTurns: return try .listPersistedChatTurns(listProto(decode(DaemonListPersistedChatTurnsReply.self)))
        case .listSources: return try .listSources(listProto(decode(DaemonListSourcesReply.self)))
        case .markedSourceIDs: return try .markedSourceIds(listProto(decode(DaemonMarkedSourceIDsReply.self)))
        case .pageEditHistory: return try .pageEditHistory(listProto(decode(DaemonPageEditHistoryReply.self)))
        case .pagesCitingSources: return try .pagesCitingSources(listProto(decode(DaemonPagesCitingSourcesReply.self)))
        case .pageVersionHistory: return try .pageVersionHistory(listProto(decode(DaemonPageVersionHistoryReply.self)))
        case .processedMarkdownAgentNames: return try .processedMarkdownAgentNames(listProto(decode(DaemonProcessedMarkdownAgentNamesReply.self)))
        case .processedMarkdownAlternatives: return try .processedMarkdownAlternatives(listProto(decode(DaemonProcessedMarkdownAlternativesReply.self)))
        case .processedMarkdownHistory: return try .processedMarkdownHistory(listProto(decode(DaemonProcessedMarkdownHistoryReply.self)))
        case .readChatTranscriptPage: return try .readChatTranscriptPage(listProto(decode(DaemonReadChatTranscriptPageReply.self)))
        case .recentLogEntries: return try .recentLogEntries(listProto(decode(DaemonRecentLogEntriesReply.self)))
        case .siblingImageResolvers: return try .siblingImageResolvers(listProto(decode(DaemonSiblingImageResolversReply.self)))
        case .sourceDerivedChains: return try .sourceDerivedChains(listProto(decode(DaemonSourceDerivedChainsReply.self)))
        case .sourceEditHistory: return try .sourceEditHistory(listProto(decode(DaemonSourceEditHistoryReply.self)))
        case .sourceOriginsBySource: return try .sourceOriginsBySource(listProto(decode(DaemonSourceOriginsBySourceReply.self)))
        case .sourcesWithPendingFormatJobs: return try .sourcesWithPendingFormatJobs(listProto(decode(DaemonSourcesWithPendingFormatJobsReply.self)))
        case .workspaceConflicts: return try .workspaceConflicts(listProto(decode(DaemonWorkspaceConflictsReply.self)))
        case .workspaceRefs: return try .workspaceRefs(listProto(decode(DaemonWorkspaceRefsReply.self)))
        case nil:
            throw AppDaemonFailure(code: .invalidRequest, message: "Unknown store operation: \(operation)")
        case .activeContentVersion, .activeExtractionProvenance, .chatAttachments,
             .chatTranscriptCheckpoint, .chatUsageSummary, .fetchState, .getChat, .getMetadata,
             .getWikiStrategyState, .hasImageSiblings, .hasProcessedMarkdown, .initialContentVersion,
             .pageHeadSources, .pageHeadVersionID, .pageOKFMetadata, .pageOrigin, .pageVersionSources,
             .rendererInputByteCount, .rendererSourcePreference, .rendererSourcePresentation,
             .resolveChatByTitle, .resolveSourceByName, .resolveTitleToID, .searchSimilar,
             .searchSimilarChats, .searchSimilarSources, .setMetadata, .sourceMarkdownOKFMetadata,
             .sourceMatchingURLIdentity, .sourceOrigin, .sourceVersion, .vacuumActivities,
             .vacuumBlobs, .vacuumPageVersions, .wikiStrategyRevision, .workspacePageVersion,
             .workspaceSummary, .listPages,
             .payloadBegin, .payloadChunk, .payloadCommit, .payloadRead, .resolveOutcome,
             .sessionBootstrap, .sinkHandshake, .upgradeSearchIndex,
             .addSnapshotImage, .addSource, .appendChatMessages,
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
            throw AppDaemonFailure(code: .invalidRequest, message: "Not a List reply operation: \(operation)")
        }
    }
}
#endif
