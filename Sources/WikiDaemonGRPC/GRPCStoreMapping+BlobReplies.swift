#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiDaemonGRPCContract

extension GRPCStoreMapping {
    public static func blobReply(
        operation: String,
        resultJSON: Data
    ) throws -> AppDaemonStoreBlobReply.OneOf_Operation {
        let invalidOperation = AppDaemonFailure(
            code: .invalidRequest, message: "No StoreBlob reply arm for \(operation)")
        guard let op = DaemonStoreOperation(rawValue: operation), op.family == .blob else {
            throw invalidOperation
        }

        func decode<T: Decodable>(_ type: T.Type) throws -> T {
            do {
                return try JSONDecoder().decode(type, from: resultJSON)
            } catch {
                throw AppDaemonFailure(
                    code: .storeUnexpected, message: "Invalid executor reply for \(op.rawValue)")
            }
        }

        switch op {
        case .addSnapshotImage: return try .addSnapshotImage(blobMap(decode(DaemonAddSnapshotImageReply.self)))
        case .addSource: return try .addSource(blobMap(decode(DaemonAddSourceReply.self)))
        case .appendChatMessages: return try .appendChatMessages(blobMap(decode(DaemonAppendChatMessagesReply.self)))
        case .appendChatTranscriptItems: return try .appendChatTranscriptItems(blobMap(decode(DaemonAppendChatTranscriptItemsReply.self)))
        case .appendContentVersion: return try .appendContentVersion(blobMap(decode(DaemonAppendContentVersionReply.self)))
        case .appendDerivedMarkdown: return try .appendDerivedMarkdown(blobMap(decode(DaemonAppendDerivedMarkdownReply.self)))
        case .appendFetchMarkdown: return try .appendFetchMarkdown(blobMap(decode(DaemonAppendFetchMarkdownReply.self)))
        case .appendHostSpeechTranscript: return try .appendHostSpeechTranscript(blobMap(decode(DaemonAppendHostSpeechTranscriptReply.self)))
        case .appendInstalledPackageMarkdown: return try .appendInstalledPackageMarkdown(blobMap(decode(DaemonAppendInstalledPackageMarkdownReply.self)))
        case .appendPageVersion: return try .appendPageVersion(blobMap(decode(DaemonAppendPageVersionReply.self)))
        case .appendProcessedMarkdown: return try .appendProcessedMarkdown(blobMap(decode(DaemonAppendProcessedMarkdownReply.self)))
        case .dedupProcessedMarkdown: return try .dedupProcessedMarkdown(blobMap(decode(DaemonDedupProcessedMarkdownReply.self)))
        case .appendUserProcessedMarkdown: return try .appendUserProcessedMarkdown(blobMap(decode(DaemonAppendUserProcessedMarkdownReply.self)))
        case .attachAcquiredBytes: return try .attachAcquiredBytes(blobMap(decode(DaemonAttachAcquiredBytesReply.self)))
        case .checkpointStreamingMessage: return try .checkpointStreamingMessage(blobMap(decode(DaemonCheckpointStreamingMessageReply.self)))
        case .claimNextPersistedChatTurn: return try .claimNextPersistedChatTurn(blobMap(decode(DaemonClaimNextPersistedChatTurnReply.self)))
        case .createPage: return try .createPage(blobMap(decode(DaemonCreatePageReply.self)))
        case .enqueuePersistedChatTurn: return try .enqueuePersistedChatTurn(blobMap(decode(DaemonEnqueuePersistedChatTurnReply.self)))
        case .finishPersistedChatTurn: return try .finishPersistedChatTurn(blobMap(decode(DaemonFinishPersistedChatTurnReply.self)))
        case .getWikiIndex: return try .getWikiIndex(blobMap(decode(DaemonGetWikiIndexReply.self)))
        case .getWikiStrategy: return try .getWikiStrategy(blobMap(decode(DaemonGetWikiStrategyReply.self)))
        case .missingChatEmbeddingWork: return try .missingChatEmbeddingWork(blobMap(decode(DaemonMissingChatEmbeddingWorkReply.self)))
        case .missingPageEmbeddingWork: return try .missingPageEmbeddingWork(blobMap(decode(DaemonMissingPageEmbeddingWorkReply.self)))
        case .missingSourceEmbeddingWork: return try .missingSourceEmbeddingWork(blobMap(decode(DaemonMissingSourceEmbeddingWorkReply.self)))
        case .pageVersionBody: return try .pageVersionBody(blobMap(decode(DaemonPageVersionBodyReply.self)))
        case .processedMarkdownHead: return try .processedMarkdownHead(blobMap(decode(DaemonProcessedMarkdownHeadReply.self)))
        case .processedMarkdownVersion: return try .processedMarkdownVersion(blobMap(decode(DaemonProcessedMarkdownVersionReply.self)))
        case .recordMarkdownExtraction: return try .recordMarkdownExtraction(blobMap(decode(DaemonRecordMarkdownExtractionReply.self)))
        case .saveWikiStrategy: return try .saveWikiStrategy(blobMap(decode(DaemonSaveWikiStrategyReply.self)))
        case .setWorkspaceIndexBody: return try .setWorkspaceIndexBody(blobMap(decode(DaemonSetWorkspaceIndexBodyReply.self)))
        case .sourceContent: return try .sourceContent(blobMap(decode(DaemonSourceContentReply.self)))
        case .storeChatChunks: return try .storeChatChunks(blobMap(decode(DaemonStoreChatChunksReply.self)))
        case .storePageChunks: return try .storePageChunks(blobMap(decode(DaemonStorePageChunksReply.self)))
        case .storeSourceChunks: return try .storeSourceChunks(blobMap(decode(DaemonStoreSourceChunksReply.self)))
        case .updatePage: return try .updatePage(blobMap(decode(DaemonUpdatePageReply.self)))
        case .updateWikiIndex: return try .updateWikiIndex(blobMap(decode(DaemonUpdateWikiIndexReply.self)))
        case .workspacePageBody: return try .workspacePageBody(blobMap(decode(DaemonWorkspacePageBodyReply.self)))
        case .workspaceWritePage: return try .workspaceWritePage(blobMap(decode(DaemonWorkspaceWritePageReply.self)))
        case .getPage, .upsertPage,
             .payloadBegin, .payloadChunk, .payloadCommit, .payloadRead, .resolveOutcome,
             .sessionBootstrap, .sinkHandshake, .upgradeSearchIndex,
             .activeContentVersion, .activeExtractionProvenance, .chatAttachments,
             .chatTranscriptCheckpoint, .chatUsageSummary, .fetchState, .getChat,
             .getMetadata, .getWikiStrategyState, .hasImageSiblings, .hasProcessedMarkdown,
             .initialContentVersion, .pageHeadSources, .pageHeadVersionID, .pageOKFMetadata,
             .pageOrigin, .pageVersionSources, .rendererInputByteCount, .rendererSourcePreference,
             .rendererSourcePresentation, .resolveChatByTitle, .resolveSourceByName, .resolveTitleToID,
             .searchSimilar, .searchSimilarChats, .searchSimilarSources, .setMetadata,
             .sourceMarkdownOKFMetadata, .sourceMatchingURLIdentity, .sourceOrigin, .sourceVersion,
             .vacuumActivities, .vacuumBlobs, .vacuumPageVersions, .wikiStrategyRevision,
             .workspacePageVersion, .workspaceSummary,
             .chatMessages, .deletionImpact, .embedDescriptors, .listAllChatsOrderedByID,
             .listBookmarkNodes, .listChats, .listPages, .listPersistedChatTurns, .listSources,
             .markedSourceIDs, .pageEditHistory, .pagesCitingSources, .pageVersionHistory,
             .processedMarkdownAgentNames, .processedMarkdownAlternatives, .processedMarkdownHistory,
             .readChatTranscriptPage, .recentLogEntries, .siblingImageResolvers, .sourceDerivedChains,
             .sourceEditHistory, .sourceOriginsBySource, .sourcesWithPendingFormatJobs,
             .workspaceConflicts, .workspaceRefs,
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
             .workspaceMerge, .workspaceRefresh, .workspaceResolveConflict, .workspaceRetryMerge:
            throw invalidOperation
        }
    }
}
#endif
