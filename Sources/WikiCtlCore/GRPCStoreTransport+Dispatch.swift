#if os(macOS)
import WikiDaemonContract

extension GRPCStoreTransport {
    /// The family that `send` uses for one store operation.
    enum StoreOperationRoute: Hashable {
        case dedicated, small, list, blob
        /// Submit a stamped write through the typed StoreMutation RPC.
        case mutation
    }

    /// The one exhaustive classification of every store operation. A new
    /// `DaemonStoreOperation` fails to compile until it is routed here.
    static func route(for operation: DaemonStoreOperation) -> StoreOperationRoute {
        switch operation {
        case .chatTranscriptCheckpoint, .chatAttachments, .fetchState, .wikiStrategyRevision,
             .workspacePageVersion, .getMetadata, .hasImageSiblings, .hasProcessedMarkdown,
             .pageHeadVersionID, .resolveChatByTitle, .resolveSourceByName, .resolveTitleToID,
             .activeContentVersion, .initialContentVersion, .sourceVersion, .pageHeadSources,
             .pageVersionSources, .upgradeSearchIndex, .resolveOutcome, .payloadBegin,
             .payloadChunk, .payloadCommit, .payloadRead, .sessionBootstrap, .getPage, .upsertPage:
            return .dedicated
        case .activeExtractionProvenance, .chatUsageSummary, .getChat, .getWikiStrategyState,
             .pageOKFMetadata, .pageOrigin, .rendererInputByteCount, .rendererSourcePreference,
             .rendererSourcePresentation, .searchSimilar, .searchSimilarChats, .searchSimilarSources,
             .setMetadata, .sourceMarkdownOKFMetadata, .sourceMatchingURLIdentity, .sourceOrigin,
             .vacuumActivities, .vacuumBlobs, .vacuumPageVersions, .workspaceSummary:
            return .small
        case .chatMessages, .deletionImpact, .embedDescriptors, .listAllChatsOrderedByID,
             .listBookmarkNodes, .listChats, .listPages, .listPersistedChatTurns, .listSources,
             .markedSourceIDs, .pageEditHistory, .pagesCitingSources, .pageVersionHistory,
             .processedMarkdownAgentNames, .processedMarkdownAlternatives, .processedMarkdownHistory,
             .readChatTranscriptPage, .recentLogEntries, .siblingImageResolvers, .sourceDerivedChains,
             .sourceEditHistory, .sourceOriginsBySource, .sourcesWithPendingFormatJobs,
             .workspaceConflicts, .workspaceRefs:
            return .list
        case .addSnapshotImage, .addSource, .appendChatMessages, .appendChatTranscriptItems,
             .appendContentVersion, .appendDerivedMarkdown, .appendFetchMarkdown,
             .appendHostSpeechTranscript, .appendInstalledPackageMarkdown, .appendPageVersion,
             .dedupProcessedMarkdown, .appendProcessedMarkdown, .appendUserProcessedMarkdown, .attachAcquiredBytes,
             .checkpointStreamingMessage, .claimNextPersistedChatTurn, .createPage,
             .enqueuePersistedChatTurn, .finishPersistedChatTurn, .getWikiIndex, .getWikiStrategy,
             .missingChatEmbeddingWork, .missingPageEmbeddingWork, .missingSourceEmbeddingWork,
             .pageVersionBody, .processedMarkdownHead, .processedMarkdownVersion,
             .recordMarkdownExtraction, .saveWikiStrategy, .setWorkspaceIndexBody, .sourceContent,
             .storeChatChunks, .storePageChunks, .storeSourceChunks, .updatePage, .updateWikiIndex,
             .workspacePageBody, .workspaceWritePage:
            return .blob
        case .abandonWorkspace, .addBytelessSource, .appendLog, .cancelUnclaimedPersistedChatTurn,
             .correctPageOKFVerification, .correctSourceMarkdownOKFVerification, .createBookmarkNode,
             .createChat, .createWorkspace, .deleteBookmarkNode, .deleteChat, .deleteResources,
             .ensureFetchActivity, .finalizeStaleDrafts, .markFetchComplete,
             .markPersistedChatTurnProviderSubmitted, .markSourceIngested, .moveBookmarkNode,
             .reapStaleWorkspaces, .recordPageOKFVerification, .recordSourceMarkdownOKFVerification,
             .removeRendererSourcePresentation, .renameBookmarkFolder, .renameChat, .renameSource,
             .repairMIME, .replaceLinks, .restorePage, .retargetBookmarkNode, .revertPage,
             .setActiveMarkdown, .setChatAttachments, .setChatTitleIf, .setChatTitleIfEmpty,
             .setPageOKFFreshness, .setPageOKFStatus, .setRendererSourcePreference,
             .setRendererSourcePresentation, .setSourceDisplayName, .setSourceMarkdownOKFFreshness,
             .setSourceMarkdownOKFStatus, .updateChatAcpSessionId, .updateChatModelAndThinkingSelection,
             .updateChatModelOverride, .updateMessageSummary, .updatePersistedChatTurnUsage,
             .workspaceMerge, .workspaceRefresh, .workspaceResolveConflict, .workspaceRetryMerge:
            return .mutation
        case .sinkHandshake:
            return .dedicated
        }
    }
}
#endif
