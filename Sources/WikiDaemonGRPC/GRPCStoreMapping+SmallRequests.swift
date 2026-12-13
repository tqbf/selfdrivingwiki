#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiDaemonGRPCContract

extension GRPCStoreMapping {
    private static func encodeSmall(_ request: AppDaemonActiveContentVersionRequest) throws -> Data {
        try encodeLegacyRequest(DaemonActiveContentVersionRequest(sourceID: request.sourceID.value))
    }

    private static func encodeSmall(_ request: AppDaemonActiveExtractionProvenanceRequest) throws -> Data {
        try encodeLegacyRequest(DaemonActiveExtractionProvenanceRequest(sourceID: request.sourceID.value))
    }

    private static func encodeSmall(_ request: AppDaemonChatAttachmentsRequest) throws -> Data {
        try encodeLegacyRequest(DaemonChatAttachmentsRequest(chatID: request.chatID.value))
    }

    private static func encodeSmall(_ request: AppDaemonChatTranscriptCheckpointRequest) throws -> Data {
        try encodeLegacyRequest(DaemonChatTranscriptCheckpointRequest(chatID: request.chatID.value))
    }

    private static func encodeSmall(_ request: AppDaemonChatUsageSummaryRequest) throws -> Data {
        try encodeLegacyRequest(DaemonChatUsageSummaryRequest(chatID: request.chatID.value))
    }

    private static func encodeSmall(_ request: AppDaemonFetchStateRequest) throws -> Data {
        try encodeLegacyRequest(DaemonFetchStateRequest(sourceID: request.sourceID.value))
    }

    private static func encodeSmall(_ request: AppDaemonGetChatRequest) throws -> Data {
        try encodeLegacyRequest(DaemonGetChatRequest(id: request.id.value))
    }

    private static func encodeSmall(_ request: AppDaemonGetMetadataRequest) throws -> Data {
        try encodeLegacyRequest(DaemonGetMetadataRequest(key: request.key))
    }

    private static func encodeSmall(_: AppDaemonGetWikiStrategyStateRequest) throws -> Data {
        try encodeLegacyRequest(DaemonGetWikiStrategyStateRequest())
    }

    private static func encodeSmall(_ request: AppDaemonHasImageSiblingsRequest) throws -> Data {
        try encodeLegacyRequest(DaemonHasImageSiblingsRequest(sourceID: request.sourceID.value))
    }

    private static func encodeSmall(_ request: AppDaemonHasProcessedMarkdownRequest) throws -> Data {
        try encodeLegacyRequest(DaemonHasProcessedMarkdownRequest(sourceID: request.sourceID.value))
    }

    private static func encodeSmall(_ request: AppDaemonInitialContentVersionRequest) throws -> Data {
        try encodeLegacyRequest(DaemonInitialContentVersionRequest(sourceID: request.sourceID.value))
    }

    private static func encodeSmall(_ request: AppDaemonPageHeadSourcesRequest) throws -> Data {
        try encodeLegacyRequest(DaemonPageHeadSourcesRequest(pageID: request.pageID.value))
    }

    private static func encodeSmall(_ request: AppDaemonPageHeadVersionIDRequest) throws -> Data {
        try encodeLegacyRequest(DaemonPageHeadVersionIDRequest(pageID: request.pageID.value))
    }

    private static func encodeSmall(_ request: AppDaemonPageOKFMetadataRequest) throws -> Data {
        try encodeLegacyRequest(DaemonPageOKFMetadataRequest(
            versionID: request.versionID, includeCorrected: request.includeCorrected
        ))
    }

    private static func encodeSmall(_ request: AppDaemonPageOriginRequest) throws -> Data {
        try encodeLegacyRequest(DaemonPageOriginRequest(pageID: request.pageID.value))
    }

    private static func encodeSmall(_ request: AppDaemonPageVersionSourcesRequest) throws -> Data {
        try encodeLegacyRequest(DaemonPageVersionSourcesRequest(versionID: request.versionID))
    }

    private static func encodeSmall(_ request: AppDaemonRendererInputByteCountRequest) throws -> Data {
        let input: DaemonRendererBridgeInput
        switch request.input.input {
        case .source(let version):
            input = .source(versionID: version.rawValue)
        case .markdown(let version):
            input = .markdown(versionID: version.rawValue)
        case .inlineArtifact:
            throw AppDaemonFailure(
                code: .invalidRequest, message: "Inline renderer input lacks required artifact identity fields."
            )
        case nil:
            throw AppDaemonFailure(code: .invalidRequest, message: "Renderer input is required.")
        }
        return try encodeLegacyRequest(DaemonRendererInputByteCountRequest(input: input))
    }

    private static func encodeSmall(_ request: AppDaemonRendererSourcePreferenceRequest) throws -> Data {
        try encodeLegacyRequest(DaemonRendererSourcePreferenceRequest(sourceID: request.sourceID.value))
    }

    private static func encodeSmall(_ request: AppDaemonRendererSourcePresentationRequest) throws -> Data {
        try encodeLegacyRequest(DaemonRendererSourcePresentationRequest(sourceID: request.sourceID.value))
    }

    private static func encodeSmall(_ request: AppDaemonResolveChatByTitleRequest) throws -> Data {
        try encodeLegacyRequest(DaemonResolveChatByTitleRequest(title: request.title))
    }

    private static func encodeSmall(_ request: AppDaemonResolveSourceByNameRequest) throws -> Data {
        try encodeLegacyRequest(DaemonResolveSourceByNameRequest(displayName: request.displayName))
    }

    private static func encodeSmall(_ request: AppDaemonResolveTitleToIDRequest) throws -> Data {
        try encodeLegacyRequest(DaemonResolveTitleToIDRequest(title: request.title))
    }

    private static func encodeSmall(_ request: AppDaemonSearchSimilarRequest) throws -> Data {
        let leg = request.hasBm25Leg ? request.bm25Leg.items.map { page in
            DaemonPageSummary(
                id: page.id.value, title: page.title,
                updatedAt: page.updatedAt.date, createdAt: page.createdAt.date
            )
        } : nil
        return try encodeLegacyRequest(DaemonSearchSimilarRequest(
            query: request.query, limit: Int(request.limit), bm25Leg: leg
        ))
    }

    private static func encodeSmall(_ request: AppDaemonSearchSimilarChatsRequest) throws -> Data {
        let leg = request.hasBm25Leg ? try request.bm25Leg.items.map { chat in
            let kind: DaemonChatKind
            switch chat.kind {
            case .edit: kind = .edit
            case .unspecified, .UNRECOGNIZED:
                throw AppDaemonFailure(code: .invalidRequest, message: "Invalid search chat kind.")
            }
            return DaemonChatSummary(
                id: chat.id.value, kind: kind, title: chat.title,
                createdAt: chat.createdAt.date, updatedAt: chat.updatedAt.date,
                messageCount: Int(chat.messageCount),
                acpSessionId: chat.hasAcpSessionID ? chat.acpSessionID.value : nil,
                modelProviderId: chat.hasModelProviderID ? chat.modelProviderID.value : nil,
                modelId: chat.hasModelID ? chat.modelID.value : nil,
                configuredThinkingOptionID: chat.hasConfiguredThinkingOptionID ? chat.configuredThinkingOptionID.value : nil,
                effectiveThinkingOptionID: chat.hasEffectiveThinkingOptionID ? chat.effectiveThinkingOptionID.value : nil
            )
        } : nil
        return try encodeLegacyRequest(DaemonSearchSimilarChatsRequest(
            query: request.query, limit: Int(request.limit), bm25Leg: leg
        ))
    }

    private static func encodeSmall(_ request: AppDaemonSearchSimilarSourcesRequest) throws -> Data {
        let leg = request.hasBm25Leg ? try request.bm25Leg.items.map { source in
            let role: String
            switch source.role {
            case .primary: role = "primary"
            case .media: role = "media"
            case .unspecified, .UNRECOGNIZED:
                throw AppDaemonFailure(code: .invalidRequest, message: "Invalid search source role.")
            }
            return DaemonSourceSummary(
                id: source.id.value, filename: source.filename, ext: source.ext,
                mimeType: source.hasMimeType ? source.mimeType : nil,
                byteSize: Int(source.byteSize), createdAt: source.createdAt.date,
                updatedAt: source.updatedAt.date, version: Int(source.version),
                externalItemKey: source.hasExternalItemKey ? source.externalItemKey : nil,
                externalItemTitle: source.hasExternalItemTitle ? source.externalItemTitle : nil,
                displayName: source.hasDisplayName ? source.displayName : nil, role: role
            )
        } : nil
        return try encodeLegacyRequest(DaemonSearchSimilarSourcesRequest(
            query: request.query, limit: Int(request.limit), bm25Leg: leg
        ))
    }

    private static func encodeSmall(_ request: AppDaemonSetMetadataRequest) throws -> Data {
        try encodeLegacyRequest(DaemonSetMetadataRequest(key: request.key, value: request.value))
    }

    private static func encodeSmall(_ request: AppDaemonSourceMarkdownOKFMetadataRequest) throws -> Data {
        try encodeLegacyRequest(DaemonSourceMarkdownOKFMetadataRequest(
            versionID: request.versionID, includeCorrected: request.includeCorrected
        ))
    }

    private static func encodeSmall(_ request: AppDaemonSourceMatchingURLIdentityRequest) throws -> Data {
        try encodeLegacyRequest(DaemonSourceMatchingURLIdentityRequest(identity: request.identity))
    }

    private static func encodeSmall(_ request: AppDaemonSourceOriginRequest) throws -> Data {
        try encodeLegacyRequest(DaemonSourceOriginRequest(sourceID: request.sourceID.value))
    }

    private static func encodeSmall(_ request: AppDaemonSourceVersionRequest) throws -> Data {
        try encodeLegacyRequest(DaemonSourceVersionRequest(versionID: request.versionID))
    }

    private static func encodeSmall(_ request: AppDaemonVacuumActivitiesRequest) throws -> Data {
        try encodeLegacyRequest(DaemonVacuumActivitiesRequest(dryRun: request.dryRun))
    }

    private static func encodeSmall(_ request: AppDaemonVacuumBlobsRequest) throws -> Data {
        try encodeLegacyRequest(DaemonVacuumBlobsRequest(dryRun: request.dryRun))
    }

    private static func encodeSmall(_ request: AppDaemonVacuumPageVersionsRequest) throws -> Data {
        try encodeLegacyRequest(DaemonVacuumPageVersionsRequest(dryRun: request.dryRun))
    }

    private static func encodeSmall(_: AppDaemonWikiStrategyRevisionRequest) throws -> Data {
        try encodeLegacyRequest(DaemonWikiStrategyRevisionRequest())
    }

    private static func encodeSmall(_ request: AppDaemonWorkspacePageVersionRequest) throws -> Data {
        try encodeLegacyRequest(DaemonWorkspacePageVersionRequest(
            workspaceID: request.workspaceID, pageID: request.pageID.value
        ))
    }

    private static func encodeSmall(_ request: AppDaemonWorkspaceSummaryRequest) throws -> Data {
        try encodeLegacyRequest(DaemonWorkspaceSummaryRequest(id: request.id))
    }

    /// Proto arm → (operation raw value, JSON-encoded DTO payload).
    /// Throws AppDaemonFailure(code: .invalidRequest, ...) for unmappable input.
    public static func smallRequest(
        from arm: AppDaemonStoreSmallRequest.OneOf_Operation
    ) throws -> (operation: String, payload: Data?) {
        switch arm {
        case .activeContentVersion(let request):
            return (DaemonStoreOperation.activeContentVersion.rawValue, try encodeSmall(request))
        case .activeExtractionProvenance(let request):
            return (DaemonStoreOperation.activeExtractionProvenance.rawValue, try encodeSmall(request))
        case .chatAttachments(let request):
            return (DaemonStoreOperation.chatAttachments.rawValue, try encodeSmall(request))
        case .chatTranscriptCheckpoint(let request):
            return (DaemonStoreOperation.chatTranscriptCheckpoint.rawValue, try encodeSmall(request))
        case .chatUsageSummary(let request):
            return (DaemonStoreOperation.chatUsageSummary.rawValue, try encodeSmall(request))
        case .fetchState(let request):
            return (DaemonStoreOperation.fetchState.rawValue, try encodeSmall(request))
        case .getChat(let request):
            return (DaemonStoreOperation.getChat.rawValue, try encodeSmall(request))
        case .getMetadata(let request):
            return (DaemonStoreOperation.getMetadata.rawValue, try encodeSmall(request))
        case .getWikiStrategyState(let request):
            return (DaemonStoreOperation.getWikiStrategyState.rawValue, try encodeSmall(request))
        case .hasImageSiblings_p(let request):
            return (DaemonStoreOperation.hasImageSiblings.rawValue, try encodeSmall(request))
        case .hasProcessedMarkdown_p(let request):
            return (DaemonStoreOperation.hasProcessedMarkdown.rawValue, try encodeSmall(request))
        case .initialContentVersion(let request):
            return (DaemonStoreOperation.initialContentVersion.rawValue, try encodeSmall(request))
        case .pageHeadSources(let request):
            return (DaemonStoreOperation.pageHeadSources.rawValue, try encodeSmall(request))
        case .pageHeadVersionID(let request):
            return (DaemonStoreOperation.pageHeadVersionID.rawValue, try encodeSmall(request))
        case .pageOkfMetadata(let request):
            return (DaemonStoreOperation.pageOKFMetadata.rawValue, try encodeSmall(request))
        case .pageOrigin(let request):
            return (DaemonStoreOperation.pageOrigin.rawValue, try encodeSmall(request))
        case .pageVersionSources(let request):
            return (DaemonStoreOperation.pageVersionSources.rawValue, try encodeSmall(request))
        case .rendererInputByteCount(let request):
            return (DaemonStoreOperation.rendererInputByteCount.rawValue, try encodeSmall(request))
        case .rendererSourcePreference(let request):
            return (DaemonStoreOperation.rendererSourcePreference.rawValue, try encodeSmall(request))
        case .rendererSourcePresentation(let request):
            return (DaemonStoreOperation.rendererSourcePresentation.rawValue, try encodeSmall(request))
        case .resolveChatByTitle(let request):
            return (DaemonStoreOperation.resolveChatByTitle.rawValue, try encodeSmall(request))
        case .resolveSourceByName(let request):
            return (DaemonStoreOperation.resolveSourceByName.rawValue, try encodeSmall(request))
        case .resolveTitleToID(let request):
            return (DaemonStoreOperation.resolveTitleToID.rawValue, try encodeSmall(request))
        case .searchSimilar(let request):
            return (DaemonStoreOperation.searchSimilar.rawValue, try encodeSmall(request))
        case .searchSimilarChats(let request):
            return (DaemonStoreOperation.searchSimilarChats.rawValue, try encodeSmall(request))
        case .searchSimilarSources(let request):
            return (DaemonStoreOperation.searchSimilarSources.rawValue, try encodeSmall(request))
        case .setMetadata(let request):
            return (DaemonStoreOperation.setMetadata.rawValue, try encodeSmall(request))
        case .sourceMarkdownOkfMetadata(let request):
            return (DaemonStoreOperation.sourceMarkdownOKFMetadata.rawValue, try encodeSmall(request))
        case .sourceMatchingURLIdentity(let request):
            return (DaemonStoreOperation.sourceMatchingURLIdentity.rawValue, try encodeSmall(request))
        case .sourceOrigin(let request):
            return (DaemonStoreOperation.sourceOrigin.rawValue, try encodeSmall(request))
        case .sourceVersion(let request):
            return (DaemonStoreOperation.sourceVersion.rawValue, try encodeSmall(request))
        case .vacuumActivities(let request):
            return (DaemonStoreOperation.vacuumActivities.rawValue, try encodeSmall(request))
        case .vacuumBlobs(let request):
            return (DaemonStoreOperation.vacuumBlobs.rawValue, try encodeSmall(request))
        case .vacuumPageVersions(let request):
            return (DaemonStoreOperation.vacuumPageVersions.rawValue, try encodeSmall(request))
        case .wikiStrategyRevision(let request):
            return (DaemonStoreOperation.wikiStrategyRevision.rawValue, try encodeSmall(request))
        case .workspacePageVersion(let request):
            return (DaemonStoreOperation.workspacePageVersion.rawValue, try encodeSmall(request))
        case .workspaceSummary(let request):
            return (DaemonStoreOperation.workspaceSummary.rawValue, try encodeSmall(request))
        }
    }

    public static func smallRequest(
        from request: AppDaemonStoreSmallRequest
    ) throws -> (operation: String, payload: Data?, stamp: DaemonMutationStamp?) {
        guard let arm = request.operation else {
            throw AppDaemonFailure(code: .invalidRequest, message: "StoreSmall carries no operation")
        }
        let (operation, payload) = try smallRequest(from: arm)
        guard request.hasStamp else { return (operation, payload, nil) }
        guard let kind = DaemonStoreOperation(rawValue: operation),
              DaemonStoreOperation.smallMutators.contains(kind) else {
            throw AppDaemonFailure(code: .invalidRequest, message: "StoreSmall reads cannot carry a mutation stamp")
        }
        guard let requestID = String(bytes: request.stamp.requestID, encoding: .utf8),
              isCanonicalMutationRequestID(requestID) else {
            throw AppDaemonFailure(code: .invalidRequest, message: "Invalid mutation stamp request ID")
        }
        return (operation, payload, .init(requestID: requestID, expectedEpoch: request.stamp.expectedEpoch))
    }

    /// The wikiID to echo into the DaemonStoreRequest envelope.
    static func smallRequestWikiID(
        from request: AppDaemonStoreSmallRequest
    ) -> String { request.wikiID.value }
}
#endif
