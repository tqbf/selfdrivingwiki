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
        var reply = AppDaemonRecentLogEntriesReply()
        reply.entries = try dto.entries.map(logEntry)
        setToken(cursor(dto.cursor), &reply.nextPageToken)
        return reply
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
        // Pinned parity gap (review): content/url fields beyond identity,
        // position and timestamps are not on the wire yet, so a reply would
        // silently lose data. The operation refuses until the schema gains
        // the fields — loud refusal, never silent loss.
        throw AppDaemonFailure(
            code: .operationFailed,
            message: "bookmark node mapping pending wire fields (step-3 parity)")
    }
    private static func logEntry(_ value: DaemonLogEntry) throws -> AppDaemonLogEntry {
        .with {
            $0.id = .with { $0.value = value.id }
            $0.timestamp = .init(date: value.timestamp)
            switch value.kind {
            case .ingest: $0.kind = .ingest
            case .query: $0.kind = .query
            case .lint: $0.kind = .lint
            }
            $0.title = value.title
            if let note = value.note { $0.note = note }
        }
    }
    private static func workspaceRef(_ value: DaemonWorkspaceRef) -> AppDaemonWorkspaceRef { .with { $0.workspaceID = .with { $0.value = value.workspaceID }; $0.ownerID = .with { $0.value = value.ownerID }; if let v = value.baseVersionID { $0.baseVersionID = .with { $0.value = v } }; if let v = value.versionID { $0.versionID = .with { $0.value = v } }; if let v = value.blobHash { $0.blobHash = v }; if let v = value.title { $0.title = v }; $0.updatedAt = .init(date: value.updatedAt) } }
    private static func workspaceConflict(_ value: DaemonWorkspaceConflict) -> AppDaemonWorkspaceConflict { var r = AppDaemonWorkspaceConflict(); r.workspaceID = .with { $0.value = value.workspaceID }; r.pageID = .with { $0.value = value.pageID }; if let v = value.baseVersionID { r.baseVersionID = .with { $0.value = v } }; if let v = value.mainVersionID { r.mainVersionID = .with { $0.value = v } }; r.createdAt = .init(date: value.createdAt); return r }
    private static func deletionImpact(_ value: DaemonDeletionImpact) throws -> AppDaemonDeletionImpact { var result = AppDaemonDeletionImpact(); result.incomingLinkCount = try int32(value.incomingLinkCount, "incoming link count"); return result }
    private static func extractionAlternative(_ value: DaemonExtractionAlternative) throws -> AppDaemonExtractionAlternative {
        // Pinned parity gap (review): the alternatives reply's full-version
        // content and origin cannot round-trip from the header-only DTO.
        // Refuse until parity fixtures drive the mapping — loud, never lossy.
        throw AppDaemonFailure(
            code: .operationFailed,
            message: "extraction alternative mapping pending wire fields (step-3 parity)")
    }
    private static func sourceMarkdownVersionHeader(_ value: DaemonSourceMarkdownVersionHeader) -> AppDaemonSourceMarkdownVersionHeader { .with { $0.id = value.id; $0.sourceID = value.sourceID; if let v = value.parentID { $0.parentID = v }; switch value.origin { case .extraction: $0.origin = .extraction; case .user: $0.origin = .user; case .revert: $0.origin = .revert; case .source: $0.origin = .source; case .transcript: $0.origin = .transcript }; $0.mimeType = value.mimeType; if let v = value.note { $0.note = v }; $0.createdAt = .init(date: value.createdAt); if let v = value.activityID { $0.activityID = v }; if let v = value.sourceVersionID { $0.sourceVersionID = v }; if let v = value.blobHash { $0.blobHash = v }; if let v = value.technique { $0.technique = v } } }
    private static func transcriptPage(_ value: DaemonChatTranscriptPage) throws -> AppDaemonChatTranscriptPage {
        var page = AppDaemonChatTranscriptPage()
        page.items = try value.items.map(persistedTranscriptItem)
        page.checkpoint = .with { $0.rawValue = value.checkpoint.rawValue }
        if let nextCursor = value.nextCursor {
            page.nextCursor = .with { $0.rawValue = nextCursor.rawValue }
        }
        return page
    }

    private static func persistedTranscriptItem(
        _ value: DaemonPersistedChatTranscriptItem
    ) throws -> AppDaemonPersistedChatTranscriptItem {
        var item = AppDaemonPersistedChatTranscriptItem()
        item.cursor = .with { $0.rawValue = value.cursor.rawValue }
        item.item = try transcriptItem(value.item)
        if let projectedEventJSON = value.projectedEventJSON {
            item.projectedEventJson = projectedEventJSON
        }
        item.projectedPlainText = value.projectedPlainText
        item.createdAt = .init(date: value.createdAt)
        if let summary = value.summary { item.summary = summary }
        return item
    }

    private static func transcriptItem(
        _ value: DaemonChatTranscriptItem
    ) throws -> AppDaemonChatTranscriptItem {
        var item = AppDaemonChatTranscriptItem()
        switch value {
        case .message(let message):
            item.message = .with {
                $0.messageID = message.messageID
                $0.turnID.value = message.turnID
                $0.role = switch message.role {
                case .user: .user
                case .assistant: .assistant
                case .reasoning: .reasoning
                }
                $0.text = message.text
                $0.createdAt = .init(date: message.createdAt)
            }
        case .toolCall(let toolCall):
            item.toolCall = .with {
                $0.toolCallID = toolCall.toolCallID
                $0.turnID.value = toolCall.turnID
                $0.toolName = toolCall.toolName
                $0.status = switch toolCall.status {
                case .pending: .pending
                case .running: .running
                case .completed: .completed
                case .failed: .failed
                case .cancelled: .cancelled
                }
                if let detail = toolCall.detail { $0.detail = detail }
                if let output = toolCall.output { $0.output = output }
                if let permissionRequestID = toolCall.permissionRequestID {
                    $0.permissionRequestID = permissionRequestID
                }
                $0.updatedAt = .init(date: toolCall.updatedAt)
            }
        case .systemNotice(let notice):
            item.systemNotice = .with {
                $0.noticeID = notice.noticeID
                if let turnID = notice.turnID { $0.turnID.value = turnID }
                $0.kind = switch notice.kind {
                case .session: .session
                case .recovery: .recovery
                case .queue: .queue
                case .diagnostics: .diagnostics
                }
                $0.title = notice.title
                $0.message = notice.message
                $0.createdAt = .init(date: notice.createdAt)
            }
        case .turnFailure(let failure):
            item.turnFailure = .with {
                $0.failureID = failure.failureID
                $0.turnID.value = failure.turnID
                $0.category = switch failure.category {
                case .cancelled: .cancelled
                case .interrupted: .interrupted
                case .runtimeError: .runtimeError
                case .permissionDenied: .permissionDenied
                case .transportError: .transportError
                }
                $0.message = failure.message
                $0.createdAt = .init(date: failure.createdAt)
            }
        }
        return item
    }
    static func persistedChatTurn(_ value: DaemonPersistedChatTurn) throws -> AppDaemonPersistedChatTurn {
        var turn = AppDaemonPersistedChatTurn()
        turn.chatID = .with { $0.value = value.chatID }
        turn.ordinal = try int32(value.ordinal, "persisted chat turn ordinal")
        turn.submission = chatTurnSubmission(value.submission)
        turn.state = switch value.state {
        case .queued: .queued
        case .claimed: .claimed
        case .providerSubmitted: .providerSubmitted
        case .completed: .completed
        case .cancelled: .cancelled
        case .failed: .failed
        }
        turn.usage = try chatTurnUsageValues(value.usage)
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
    private static func chatTurnSubmission(_ value: DaemonChatTurnSubmission) -> AppDaemonStoreChatTurnSubmission {
        .with { submission in
            submission.commandID = .with { $0.value = value.commandID }
            submission.turnID = .with { $0.value = value.turnID }
            submission.userText = value.userText
            submission.contextReferences = value.contextReferences.map { reference in
                .with { context in
                    switch reference {
                    case .page(let id): context.page = .with { $0.value = id }
                    case .source(let id): context.source = .with { $0.value = id }
                    case .chat(let id): context.chat = .with { $0.value = id }
                    }
                }
            }
            submission.submittedAt = .init(date: value.submittedAt)
        }
    }

    private static func chatTurnUsageValues(_ value: DaemonChatTurnUsageValues) throws -> AppDaemonChatTurnUsageValues {
        var usage = AppDaemonChatTurnUsageValues()
        if let v = value.inputTokens { usage.inputTokens = try int32(v, "input tokens") }
        if let v = value.outputTokens { usage.outputTokens = try int32(v, "output tokens") }
        if let v = value.thoughtTokens { usage.thoughtTokens = try int32(v, "thought tokens") }
        if let v = value.cacheReadTokens { usage.cacheReadTokens = try int32(v, "cache read tokens") }
        if let v = value.cacheWriteTokens { usage.cacheWriteTokens = try int32(v, "cache write tokens") }
        if let cost = value.cost {
            let number = NSDecimalNumber(decimal: cost)
            usage.costDecimal = number.stringValue
            usage.cost = number.doubleValue
        }
        if let currency = value.currency { usage.currency = currency }
        return usage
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
