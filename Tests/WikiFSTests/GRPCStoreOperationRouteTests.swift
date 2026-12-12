#if os(macOS)
import Testing
@testable import WikiCtlCore
import WikiDaemonContract

struct GRPCStoreOperationRouteTests {
    @Test func exactFamilyMembership() {
        let expected: [GRPCStoreTransport.StoreOperationRoute: Set<DaemonStoreOperation>] = [
            .dedicated: [
                .chatTranscriptCheckpoint, .chatAttachments, .fetchState, .wikiStrategyRevision,
                .workspacePageVersion, .getMetadata, .hasImageSiblings, .hasProcessedMarkdown,
                .pageHeadVersionID, .resolveChatByTitle, .resolveSourceByName, .resolveTitleToID,
                .activeContentVersion, .initialContentVersion, .sourceVersion, .pageHeadSources,
                .pageVersionSources, .upgradeSearchIndex, .resolveOutcome, .payloadBegin,
                .payloadChunk, .payloadCommit, .payloadRead,
            ],
            .small: [
                .activeExtractionProvenance, .chatUsageSummary, .getChat, .getWikiStrategyState,
                .pageOKFMetadata, .pageOrigin, .rendererInputByteCount, .rendererSourcePreference,
                .rendererSourcePresentation, .searchSimilar, .searchSimilarChats, .searchSimilarSources,
                .setMetadata, .sourceMarkdownOKFMetadata, .sourceMatchingURLIdentity, .sourceOrigin,
                .vacuumActivities, .vacuumBlobs, .vacuumPageVersions, .workspaceSummary,
            ],
            .list: [
                .chatMessages, .deletionImpact, .embedDescriptors, .listAllChatsOrderedByID,
                .listBookmarkNodes, .listChats, .listPages, .listPersistedChatTurns, .listSources,
                .markedSourceIDs, .pageEditHistory, .pagesCitingSources, .pageVersionHistory,
                .processedMarkdownAgentNames, .processedMarkdownAlternatives, .processedMarkdownHistory,
                .readChatTranscriptPage, .recentLogEntries, .siblingImageResolvers, .sourceDerivedChains,
                .sourceEditHistory, .sourceOriginsBySource, .sourcesWithPendingFormatJobs,
                .workspaceConflicts, .workspaceRefs,
            ],
            .blob: [
                .addSnapshotImage, .addSource, .appendChatMessages, .appendChatTranscriptItems,
                .appendContentVersion, .appendDerivedMarkdown, .appendFetchMarkdown,
                .appendHostSpeechTranscript, .appendInstalledPackageMarkdown, .appendPageVersion,
                .appendProcessedMarkdown, .appendUserProcessedMarkdown, .attachAcquiredBytes,
                .checkpointStreamingMessage, .claimNextPersistedChatTurn, .createPage,
                .enqueuePersistedChatTurn, .finishPersistedChatTurn, .getWikiIndex, .getWikiStrategy,
                .missingChatEmbeddingWork, .missingPageEmbeddingWork, .missingSourceEmbeddingWork,
                .pageVersionBody, .processedMarkdownHead, .processedMarkdownVersion,
                .recordMarkdownExtraction, .saveWikiStrategy, .setWorkspaceIndexBody, .sourceContent,
                .storeChatChunks, .storePageChunks, .storeSourceChunks, .updatePage, .updateWikiIndex,
                .workspacePageBody, .workspaceWritePage,
            ],
            .mutationPending: [
                .abandonWorkspace, .addBytelessSource, .appendLog, .cancelUnclaimedPersistedChatTurn,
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
                .workspaceMerge, .workspaceRefresh, .workspaceResolveConflict, .workspaceRetryMerge,
            ],
            .notMapped: [.getPage, .upsertPage, .sessionBootstrap, .sinkHandshake],
        ]

        let byRoute = Dictionary(grouping: DaemonStoreOperation.allCases) {
            GRPCStoreTransport.route(for: $0)
        }
        #expect(byRoute.mapValues { Set($0) } == expected)
    }
}
#endif
