#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiDaemonGRPCContract

extension GRPCStoreMapping {
    private static func cursor(_ value: DaemonReplyCursor) -> String? { value.pageToken }
    private static func int32(_ value: Int, _ field: String) throws -> Int32 {
        guard let result = Int32(exactly: value) else { throw AppDaemonFailure(code: .invalidRequest, message: "\(field) is outside the protobuf int32 range.") }
        return result
    }
    private static func int64(_ value: Int, _ field: String) throws -> Int64 {
        guard let result = Int64(exactly: value) else { throw AppDaemonFailure(code: .invalidRequest, message: "\(field) is outside the protobuf int64 range.") }
        return result
    }
    private static func setToken(_ token: String?, _ reply: inout String) { if let token { reply = token } }

    static func listProto(_ dto: DaemonChatMessagesReply) throws -> AppDaemonChatMessagesReply {
        var reply = AppDaemonChatMessagesReply()
        reply.messages = try dto.messages.map(chatMessage)
        setToken(cursor(dto.cursor), &reply.nextPageToken)
        return reply
    }
    static func listProto(_ dto: DaemonDeletionImpactReply) throws -> AppDaemonDeletionImpactReply {
        var reply = AppDaemonDeletionImpactReply()
        reply.impact = try deletionImpact(dto.impact)
        setToken(cursor(dto.cursor), &reply.nextPageToken)
        return reply
    }
    static func listProto(_ dto: DaemonEmbedDescriptorsReply) throws -> AppDaemonEmbedDescriptorsReply {
        .with { reply in reply.entries = dto.entries.map { entry in .with { $0.sourceID = .with { $0.value = entry.sourceID }; $0.descriptor = embedDescriptor(entry.descriptor) } }; setToken(cursor(dto.cursor), &reply.nextPageToken) }
    }
    static func listProto(_ dto: DaemonListAllChatsOrderedByIDReply) throws -> AppDaemonListAllChatsOrderedByIDReply {
        var reply = AppDaemonListAllChatsOrderedByIDReply()
        reply.chats = try dto.chats.map(chatSummary)
        setToken(cursor(dto.cursor), &reply.nextPageToken)
        return reply
    }
    static func listProto(_ dto: DaemonListBookmarkNodesReply) throws -> AppDaemonListBookmarkNodesReply {
        var reply = AppDaemonListBookmarkNodesReply()
        reply.nodes = try dto.nodes.map(bookmarkNode)
        setToken(cursor(dto.cursor), &reply.nextPageToken)
        return reply
    }
    static func listProto(_ dto: DaemonListChatsReply) throws -> AppDaemonListChatsReply {
        var reply = AppDaemonListChatsReply()
        reply.chats = try dto.chats.map(chatSummary)
        setToken(cursor(dto.cursor), &reply.nextPageToken)
        return reply
    }
    static func listProto(_ dto: DaemonListPersistedChatTurnsReply) throws -> AppDaemonListPersistedChatTurnsReply {
        var reply = AppDaemonListPersistedChatTurnsReply()
        reply.turns = try dto.turns.map(persistedChatTurn)
        setToken(cursor(dto.cursor), &reply.nextPageToken)
        return reply
    }
    static func listProto(_ dto: DaemonListSourcesReply) throws -> AppDaemonListSourcesReply {
        var reply = AppDaemonListSourcesReply()
        reply.sources = try dto.sources.map(sourceSummary)
        setToken(cursor(dto.cursor), &reply.nextPageToken)
        return reply
    }
    static func listProto(_ dto: DaemonMarkedSourceIDsReply) throws -> AppDaemonMarkedSourceIDsReply {
        .with { reply in reply.sourceIds = dto.sourceIDs.map { id in .with { $0.value = id } }; setToken(cursor(dto.cursor), &reply.nextPageToken) }
    }
    static func listProto(_ dto: DaemonPageEditHistoryReply) throws -> AppDaemonPageEditHistoryReply {
        .with { reply in reply.entries = dto.entries.map(pageOrigin); setToken(cursor(dto.cursor), &reply.nextPageToken) }
    }
    static func listProto(_ dto: DaemonPagesCitingSourcesReply) throws -> AppDaemonPagesCitingSourcesReply {
        .with { reply in reply.pages = dto.pages.map { entry in .with { $0.pageID = .with { $0.value = entry.pageID }; if let title = entry.title { $0.title = title } } }; setToken(cursor(dto.cursor), &reply.nextPageToken) }
    }
    static func listProto(_ dto: DaemonPageVersionHistoryReply) throws -> AppDaemonPageVersionHistoryReply {
        .with { reply in reply.versions = dto.versions.map(pageVersionSummary); setToken(cursor(dto.cursor), &reply.nextPageToken) }
    }
    static func listProto(_ dto: DaemonProcessedMarkdownAgentNamesReply) throws -> AppDaemonProcessedMarkdownAgentNamesReply {
        .with { reply in reply.entries = dto.entries.map { entry in .with { $0.versionID = .with { $0.value = entry.versionID }; $0.agentName = entry.agentName } }; setToken(cursor(dto.cursor), &reply.nextPageToken) }
    }
    static func listProto(_ dto: DaemonProcessedMarkdownAlternativesReply) throws -> AppDaemonProcessedMarkdownAlternativesReply {
        var reply = AppDaemonProcessedMarkdownAlternativesReply()
        reply.alternatives = try dto.alternatives.map(extractionAlternative)
        reply.contents = payloadHandle(dto.contents)
        reply.contentByteCount = Int64(dto.contentByteCount)
        setToken(cursor(dto.cursor), &reply.nextPageToken)
        return reply
    }
    static func listProto(_ dto: DaemonProcessedMarkdownHistoryReply) throws -> AppDaemonProcessedMarkdownHistoryReply {
        .with { reply in reply.versions = dto.versions.map(sourceMarkdownVersionHeader); reply.contents = payloadHandle(dto.contents); reply.contentByteCount = Int64(dto.contentByteCount); setToken(cursor(dto.cursor), &reply.nextPageToken) }
    }
    static func listProto(_ dto: DaemonReadChatTranscriptPageReply) throws -> AppDaemonReadChatTranscriptPageReply {
        var reply = AppDaemonReadChatTranscriptPageReply()
        reply.page = try transcriptPage(dto.page)
        setToken(cursor(dto.cursor), &reply.nextPageToken)
        return reply
    }
    static func listProto(_ dto: DaemonRecentLogEntriesReply) throws -> AppDaemonRecentLogEntriesReply {
        .with { reply in reply.entries = dto.entries.map(logEntry); setToken(cursor(dto.cursor), &reply.nextPageToken) }
    }
    static func listProto(_ dto: DaemonSiblingImageResolversReply) throws -> AppDaemonSiblingImageResolversReply {
        .with { reply in reply.entries = dto.entries.map { entry in .with { $0.sourceID = .with { $0.value = entry.sourceID }; $0.resolvers = entry.resolvers.map { resolver in .with { $0.originalPath = resolver.originalPath; $0.sourceID = .with { $0.value = resolver.sourceID } } } } }; setToken(cursor(dto.cursor), &reply.nextPageToken) }
    }
    static func listProto(_ dto: DaemonSourceDerivedChainsReply) throws -> AppDaemonSourceDerivedChainsReply {
        .with { reply in reply.entries = dto.entries.map { entry in .with { $0.sourceID = .with { $0.value = entry.sourceID }; $0.chain = entry.chain.map { id in .with { $0.value = id } } } }; setToken(cursor(dto.cursor), &reply.nextPageToken) }
    }
    static func listProto(_ dto: DaemonSourceEditHistoryReply) throws -> AppDaemonSourceEditHistoryReply {
        .with { reply in reply.origins = dto.origins.map(sourceOrigin); setToken(cursor(dto.cursor), &reply.nextPageToken) }
    }
    static func listProto(_ dto: DaemonSourceOriginsBySourceReply) throws -> AppDaemonSourceOriginsBySourceReply {
        .with { reply in reply.entries = dto.entries.map { entry in .with { $0.sourceID = .with { $0.value = entry.sourceID }; $0.origin = sourceOrigin(entry.origin) } }; setToken(cursor(dto.cursor), &reply.nextPageToken) }
    }
    static func listProto(_ dto: DaemonSourcesWithPendingFormatJobsReply) throws -> AppDaemonSourcesWithPendingFormatJobsReply {
        .with { reply in reply.sourceIds = dto.sourceIDs.map { id in .with { $0.value = id } }; setToken(cursor(dto.cursor), &reply.nextPageToken) }
    }
    static func listProto(_ dto: DaemonWorkspaceConflictsReply) throws -> AppDaemonWorkspaceConflictsReply {
        .with { reply in reply.conflicts = dto.conflicts.map(workspaceConflict); setToken(cursor(dto.cursor), &reply.nextPageToken) }
    }
    static func listProto(_ dto: DaemonWorkspaceRefsReply) throws -> AppDaemonWorkspaceRefsReply {
        .with { reply in reply.refs = dto.refs.map(workspaceRef); setToken(cursor(dto.cursor), &reply.nextPageToken) }
    }

    private static func payloadHandle(_ value: DaemonPayloadHandle) -> AppDaemonPayloadHandle { .with { $0.id = value.id } }
    private static func embedDescriptor(_ value: DaemonSourceEmbedDescriptor) -> AppDaemonSourceEmbedDescriptor { .with { $0.id = .with { $0.value = value.id }; if let v = value.mimeType { $0.mimeType = v }; if let v = value.externalIdentity { $0.externalIdentity = v }; if let v = value.agentName { $0.agentName = v }; if let v = value.planURL { $0.planURL = v } } }
    private static func pageVersionSummary(_ value: DaemonPageVersionSummary) -> AppDaemonPageVersionSummary { .with { $0.id = .with { $0.value = value.id }; $0.pageID = .with { $0.value = value.pageID }; if let v = value.parentID { $0.parentID = .with { $0.value = v } }; if let v = value.mergeParentID { $0.mergeParentID = .with { $0.value = v } }; $0.blobHash = value.blobHash; $0.title = value.title; if let v = value.activityID { $0.activityID = v }; $0.savedAt = .init(date: value.savedAt) } }
    private static func citedPage(_ value: DaemonCitedPage) -> AppDaemonCitedPage { .with { $0.pageID = .with { $0.value = value.pageID }; if let v = value.title { $0.title = v } } }
    private static func bookmarkNode(_ value: DaemonBookmarkNode) throws -> AppDaemonBookmarkNode {
        // TODO(step-3-parity): content/url fields beyond identity, position
        // and timestamps still need their proto counterparts verified before
        // the storeList wiring lands.
        .with { $0.id = .with { $0.value = value.id }; if let v = value.parentID { $0.parentID = .with { $0.value = v } }; $0.position = Int64(value.position); $0.createdAt = .init(date: value.createdAt); $0.updatedAt = .init(date: value.updatedAt) }
    }
    private static func logEntry(_ value: DaemonLogEntry) -> AppDaemonLogEntry {
        // TODO(step-3-parity): kind is pinned to unspecified until the DTO's
        // log-entry kind enum gains its proto mapping table.
        .with { $0.id = .with { $0.value = value.id }; $0.timestamp = .init(date: value.timestamp); $0.title = value.title; if let v = value.note { $0.note = v }; $0.kind = .unspecified }
    }
    private static func workspaceRef(_ value: DaemonWorkspaceRef) -> AppDaemonWorkspaceRef { .with { $0.workspaceID = .with { $0.value = value.workspaceID }; $0.ownerID = .with { $0.value = value.ownerID }; if let v = value.baseVersionID { $0.baseVersionID = .with { $0.value = v } }; if let v = value.versionID { $0.versionID = .with { $0.value = v } }; if let v = value.blobHash { $0.blobHash = v }; if let v = value.title { $0.title = v }; $0.updatedAt = .init(date: value.updatedAt) } }
    private static func workspaceConflict(_ value: DaemonWorkspaceConflict) -> AppDaemonWorkspaceConflict { var r = AppDaemonWorkspaceConflict(); r.workspaceID = .with { $0.value = value.workspaceID }; r.pageID = .with { $0.value = value.pageID }; if let v = value.baseVersionID { r.baseVersionID = .with { $0.value = v } }; if let v = value.mainVersionID { r.mainVersionID = .with { $0.value = v } }; r.createdAt = .init(date: value.createdAt); return r }
    private static func deletionImpact(_ value: DaemonDeletionImpact) throws -> AppDaemonDeletionImpact { var result = AppDaemonDeletionImpact(); result.incomingLinkCount = try int32(value.incomingLinkCount, "incoming link count"); return result }
    private static func extractionAlternative(_ value: DaemonExtractionAlternative) throws -> AppDaemonExtractionAlternative {
        // The alternatives reply carries header metadata only; the full
        // version's content and origin ride through payloadHandle reads.
        // TODO(step-3-parity): verify whether content/origin should round-
        // trip here once parity fixtures drive this reply.
        var version = AppDaemonSourceMarkdownVersion()
        version.id = .with { $0.rawValue = value.version.id }
        version.sourceID = .with { $0.value = value.version.sourceID }
        if let v = value.version.parentID { version.parentID = .with { $0.rawValue = v } }
        version.note = value.version.note ?? ""
        version.createdAt = .init(date: value.version.createdAt)
        var reply = AppDaemonExtractionAlternative()
        reply.version = version
        reply.backendDisplayName = value.backendDisplayName
        reply.agentName = value.agentName
        if let v = value.modelVersion { reply.modelVersion = v }
        reply.charCount = try int32(value.charCount, "alternative char count")
        reply.isActive = value.isActive
        return reply
    }
    private static func sourceMarkdownVersionHeader(_ value: DaemonSourceMarkdownVersionHeader) -> AppDaemonSourceMarkdownVersionHeader { .with { $0.id = value.id; $0.sourceID = value.sourceID; if let v = value.parentID { $0.parentID = v }; $0.mimeType = value.mimeType; if let v = value.note { $0.note = v }; $0.createdAt = .init(date: value.createdAt); if let v = value.activityID { $0.activityID = v }; if let v = value.sourceVersionID { $0.sourceVersionID = v }; if let v = value.blobHash { $0.blobHash = v }; if let v = value.technique { $0.technique = v } } }
    private static func transcriptPage(_ value: DaemonChatTranscriptPage) throws -> AppDaemonChatTranscriptPage {
        // TODO(step-3-parity): the transcript item oneof (four item structs)
        // is not mapped yet. A non-empty page would silently lose durable
        // history, so it fails loudly instead; genuinely empty pages pass.
        guard value.items.isEmpty else {
            throw AppDaemonFailure(
                code: .storeUnexpected,
                message: "transcript item mapping is not implemented")
        }
        return .with { $0.items = []; $0.checkpoint = .with { $0.rawValue = value.checkpoint.rawValue }; if let v = value.nextCursor { $0.nextCursor = .with { $0.rawValue = v.rawValue } } }
    }
    private static func persistedChatTurn(_ value: DaemonPersistedChatTurn) throws -> AppDaemonPersistedChatTurn {
        // TODO(step-3-parity): verify submission/usage fields against the
        // generated turn message before the storeList wiring lands.
        var turn = AppDaemonPersistedChatTurn()
        turn.chatID = .with { $0.value = value.chatID }
        turn.ordinal = try int32(value.ordinal, "persisted chat turn ordinal")
        if let v = value.editedAt { turn.editedAt = .init(date: v) }
        if let v = value.claimID { turn.claimID = .with { $0.value = v } }
        if let v = value.claimedAt { turn.claimedAt = .init(date: v) }
        if let v = value.providerSubmittedAt { turn.providerSubmittedAt = .init(date: v) }
        if let v = value.providerSessionID { turn.providerSessionID = .with { $0.value = v } }
        if let v = value.terminalMessage { turn.terminalMessage = v }
        if let v = value.providerID { turn.providerID = .with { $0.value = v } }
        if let v = value.modelID { turn.modelID = .with { $0.value = v } }
        if let v = value.finishedAt { turn.finishedAt = .init(date: v) }
        return turn
    }
    private static func chatMessage(_ value: DaemonChatMessage) throws -> AppDaemonChatMessage {
        var message = AppDaemonChatMessage()
        message.id = .with { $0.value = value.id }
        message.chatID = .with { $0.value = value.chatID }
        message.seq = try int32(value.seq, "chat message seq")
        message.createdAt = .init(date: value.createdAt)
        message.isDraft = value.isDraft
        return message
    }
}
#endif
