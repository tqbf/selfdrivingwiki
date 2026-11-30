#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiDaemonGRPCContract

extension GRPCStoreMapping {
    /// Full-request entry: extracts the arm and merges the envelope's
    /// continuation token into the payload JSON object. The executor probes
    /// each list payload for a flat `pageToken` key (its ListContinuationKey),
    /// while the wire carries the token at the envelope level — this merge
    /// is the bridge between the two.
    public static func listRequest(
        from request: AppDaemonStoreListRequest
    ) throws -> (operation: String, payload: Data?) {
        guard let arm = request.operation else {
            throw AppDaemonFailure(
                code: .invalidRequest, message: "StoreList carries no operation")
        }
        var (operation, payload) = try listRequest(from: arm)
        if let token = listRequestPageToken(from: request) {
            let object = try JSONSerialization.jsonObject(with: payload ?? Data())
            guard var fields = object as? [String: Any] else {
                throw AppDaemonFailure(
                    code: .invalidRequest, message: "list payload is not a JSON object")
            }
            fields["pageToken"] = token
            payload = try JSONSerialization.data(withJSONObject: fields)
        }
        return (operation, payload)
    }

    public static func listRequest(
        from arm: AppDaemonStoreListRequest.OneOf_Operation
    ) throws -> (operation: String, payload: Data?) {
        switch arm {
        case .chatMessages(let request):
            return (DaemonStoreOperation.chatMessages.rawValue, try encodeList(request))
        case .deletionImpact(let request):
            return (DaemonStoreOperation.deletionImpact.rawValue, try encodeList(request))
        case .embedDescriptors(let request):
            return (DaemonStoreOperation.embedDescriptors.rawValue, try encodeList(request))
        case .listAllChatsOrderedByID(let request):
            return (DaemonStoreOperation.listAllChatsOrderedByID.rawValue, try encodeList(request))
        case .listBookmarkNodes(let request):
            return (DaemonStoreOperation.listBookmarkNodes.rawValue, try encodeList(request))
        case .listChats(let request):
            return (DaemonStoreOperation.listChats.rawValue, try encodeList(request))
        case .listPersistedChatTurns(let request):
            return (DaemonStoreOperation.listPersistedChatTurns.rawValue, try encodeList(request))
        case .listSources(let request):
            return (DaemonStoreOperation.listSources.rawValue, try encodeList(request))
        case .markedSourceIds(let request):
            return (DaemonStoreOperation.markedSourceIDs.rawValue, try encodeList(request))
        case .pageEditHistory(let request):
            return (DaemonStoreOperation.pageEditHistory.rawValue, try encodeList(request))
        case .pagesCitingSources(let request):
            return (DaemonStoreOperation.pagesCitingSources.rawValue, try encodeList(request))
        case .pageVersionHistory(let request):
            return (DaemonStoreOperation.pageVersionHistory.rawValue, try encodeList(request))
        case .processedMarkdownAgentNames(let request):
            return (DaemonStoreOperation.processedMarkdownAgentNames.rawValue, try encodeList(request))
        case .processedMarkdownAlternatives(let request):
            return (DaemonStoreOperation.processedMarkdownAlternatives.rawValue, try encodeList(request))
        case .processedMarkdownHistory(let request):
            return (DaemonStoreOperation.processedMarkdownHistory.rawValue, try encodeList(request))
        case .readChatTranscriptPage(let request):
            return (DaemonStoreOperation.readChatTranscriptPage.rawValue, try encodeList(request))
        case .recentLogEntries(let request):
            return (DaemonStoreOperation.recentLogEntries.rawValue, try encodeList(request))
        case .siblingImageResolvers(let request):
            return (DaemonStoreOperation.siblingImageResolvers.rawValue, try encodeList(request))
        case .sourceDerivedChains(let request):
            return (DaemonStoreOperation.sourceDerivedChains.rawValue, try encodeList(request))
        case .sourceEditHistory(let request):
            return (DaemonStoreOperation.sourceEditHistory.rawValue, try encodeList(request))
        case .sourceOriginsBySource(let request):
            return (DaemonStoreOperation.sourceOriginsBySource.rawValue, try encodeList(request))
        case .sourcesWithPendingFormatJobs(let request):
            return (DaemonStoreOperation.sourcesWithPendingFormatJobs.rawValue, try encodeList(request))
        case .workspaceConflicts(let request):
            return (DaemonStoreOperation.workspaceConflicts.rawValue, try encodeList(request))
        case .workspaceRefs(let request):
            return (DaemonStoreOperation.workspaceRefs.rawValue, try encodeList(request))
        }
    }

    public static func listRequestWikiID(
        from request: AppDaemonStoreListRequest
    ) -> String { request.wikiID.value }

    /// The envelope's continuation token, separate from operation arguments.
    public static func listRequestPageToken(from request: AppDaemonStoreListRequest) -> String? {
        request.hasPageToken ? request.pageToken : nil
    }

    private static func encodeList(_ request: AppDaemonChatMessagesRequest) throws -> Data {
        try JSONEncoder().encode(DaemonChatMessagesRequest(chatID: request.chatID.value))
    }

    private static func encodeList(_ request: AppDaemonDeletionImpactRequest) throws -> Data {
        let targets = try request.targets.map { entry -> DaemonResourceDeletionTarget in
            switch entry.target {
            case .page(let id): return .page(id: id.value)
            case .source(let id): return .source(id: id.value)
            case nil:
                throw AppDaemonFailure(code: .invalidRequest, message: "Deletion target must name a page or source.")
            }
        }
        return try JSONEncoder().encode(DaemonDeletionImpactRequest(targets: targets))
    }

    private static func encodeList(_: AppDaemonEmbedDescriptorsRequest) throws -> Data {
        try JSONEncoder().encode(DaemonEmbedDescriptorsRequest())
    }

    private static func encodeList(_: AppDaemonListAllChatsOrderedByIDRequest) throws -> Data {
        try JSONEncoder().encode(DaemonListAllChatsOrderedByIDRequest())
    }

    private static func encodeList(_: AppDaemonListBookmarkNodesRequest) throws -> Data {
        try JSONEncoder().encode(DaemonListBookmarkNodesRequest())
    }

    private static func encodeList(_: AppDaemonListChatsRequest) throws -> Data {
        try JSONEncoder().encode(DaemonListChatsRequest())
    }

    private static func encodeList(_ request: AppDaemonListPersistedChatTurnsRequest) throws -> Data {
        try JSONEncoder().encode(DaemonListPersistedChatTurnsRequest(chatID: request.chatID.value))
    }

    private static func encodeList(_: AppDaemonListSourcesRequest) throws -> Data {
        try JSONEncoder().encode(DaemonListSourcesRequest())
    }

    private static func encodeList(_: AppDaemonMarkedSourceIDsRequest) throws -> Data {
        try JSONEncoder().encode(DaemonMarkedSourceIDsRequest())
    }

    private static func encodeList(_ request: AppDaemonPageEditHistoryRequest) throws -> Data {
        try JSONEncoder().encode(DaemonPageEditHistoryRequest(pageID: request.pageID.value))
    }

    private static func encodeList(_ request: AppDaemonPagesCitingSourcesRequest) throws -> Data {
        try JSONEncoder().encode(DaemonPagesCitingSourcesRequest(
            sourceIDs: request.sourceIds.map(\.value), limit: Int(request.limit)
        ))
    }

    private static func encodeList(_ request: AppDaemonPageVersionHistoryRequest) throws -> Data {
        try JSONEncoder().encode(DaemonPageVersionHistoryRequest(pageID: request.pageID.value))
    }

    private static func encodeList(_ request: AppDaemonProcessedMarkdownAgentNamesRequest) throws -> Data {
        try JSONEncoder().encode(DaemonProcessedMarkdownAgentNamesRequest(sourceID: request.sourceID.value))
    }

    private static func encodeList(_ request: AppDaemonProcessedMarkdownAlternativesRequest) throws -> Data {
        try JSONEncoder().encode(DaemonProcessedMarkdownAlternativesRequest(sourceID: request.sourceID.value))
    }

    private static func encodeList(_ request: AppDaemonProcessedMarkdownHistoryRequest) throws -> Data {
        try JSONEncoder().encode(DaemonProcessedMarkdownHistoryRequest(sourceID: request.sourceID.value))
    }

    private static func encodeList(_ request: AppDaemonReadChatTranscriptPageRequest) throws -> Data {
        try JSONEncoder().encode(DaemonReadChatTranscriptPageRequest(
            chatID: request.chatID.value,
            after: request.hasAfter ? DaemonChatTranscriptCursor(rawValue: request.after.rawValue) : nil,
            limit: Int(request.limit)
        ))
    }

    private static func encodeList(_ request: AppDaemonRecentLogEntriesRequest) throws -> Data {
        try JSONEncoder().encode(DaemonRecentLogEntriesRequest(limit: Int(request.limit)))
    }

    private static func encodeList(_: AppDaemonSiblingImageResolversRequest) throws -> Data {
        try JSONEncoder().encode(DaemonSiblingImageResolversRequest())
    }

    private static func encodeList(_: AppDaemonSourceDerivedChainsRequest) throws -> Data {
        try JSONEncoder().encode(DaemonSourceDerivedChainsRequest())
    }

    private static func encodeList(_ request: AppDaemonSourceEditHistoryRequest) throws -> Data {
        try JSONEncoder().encode(DaemonSourceEditHistoryRequest(sourceID: request.sourceID.value))
    }

    private static func encodeList(_: AppDaemonSourceOriginsBySourceRequest) throws -> Data {
        try JSONEncoder().encode(DaemonSourceOriginsBySourceRequest())
    }

    private static func encodeList(_: AppDaemonSourcesWithPendingFormatJobsRequest) throws -> Data {
        try JSONEncoder().encode(DaemonSourcesWithPendingFormatJobsRequest())
    }

    private static func encodeList(_ request: AppDaemonWorkspaceConflictsRequest) throws -> Data {
        try JSONEncoder().encode(DaemonWorkspaceConflictsRequest(workspaceID: request.workspaceID.value))
    }

    private static func encodeList(_ request: AppDaemonWorkspaceRefsRequest) throws -> Data {
        try JSONEncoder().encode(DaemonWorkspaceRefsRequest(workspaceID: request.workspaceID.value))
    }
}
#endif
