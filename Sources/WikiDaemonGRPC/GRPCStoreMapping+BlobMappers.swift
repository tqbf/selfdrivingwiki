#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiDaemonGRPCContract

extension GRPCStoreMapping {
    private static func blobHandle(_ v: DaemonPayloadHandle) -> AppDaemonPayloadHandleRef { .with { $0.id = Data(v.id.utf8) } }
    private static func blobOutcome(_ v: DaemonMutationOutcome) -> AppDaemonMutationOutcome { .with { $0.stamp.requestID = Data(v.stamp.requestID.utf8); $0.stamp.expectedEpoch = v.stamp.expectedEpoch; switch v.status { case .committed: $0.status = .committed; case .joined: $0.status = .joined; case .outcomeUnknown: $0.status = .outcomeUnknown } } }
    /// The DTO carries the core enum's raw strings; the proto enum mirrors
    /// those names as int cases. Unknown future kinds decode as the raw
    /// string per the DTO contract — the typed unspecified case is the
    /// documented lossy fallback.
    private static func blobKind(_ raw: String?) -> AppDaemonResourceKind {
        guard let raw else { return .unspecified }
        switch raw {
        case "page": return .page
        case "source": return .source
        case "systemPrompt": return .systemPrompt
        case "wikiIndex": return .wikiIndex
        case "log": return .log
        case "bookmark": return .bookmark
        case "chat": return .chat
        case "strategy": return .strategy
        default: return .unspecified
        }
    }
    private static func blobChange(_ raw: String) -> AppDaemonChangeKind {
        switch raw {
        case "created": return .created
        case "updated": return .updated
        case "deleted": return .deleted
        default: return .unspecified
        }
    }
    static func blobEvent(_ v: DaemonResourceChangeEvent) -> AppDaemonResourceChangeEvent { var r = AppDaemonResourceChangeEvent(); r.kind = blobKind(v.kind); r.id = v.id; r.change = blobChange(v.change); r.seq = v.seq; return r }
    private static func blobSourceSummary(_ v: DaemonSourceSummary) throws -> AppDaemonSourceSummary { var r = AppDaemonSourceSummary(); r.id = .with { $0.value = v.id }; r.filename = v.filename; r.ext = v.ext; if let x = v.mimeType { r.mimeType = x }; r.byteSize = Int64(v.byteSize); r.createdAt = .init(date: v.createdAt); r.updatedAt = .init(date: v.updatedAt); r.version = Int32(v.version); if let x = v.externalItemKey { r.externalItemKey = x }; if let x = v.externalItemTitle { r.externalItemTitle = x }; if let x = v.displayName { r.displayName = x }; switch v.role { case "primary": r.role = .primary; case "media": r.role = .media; default: throw AppDaemonFailure(code: .invalidRequest, message: "Unknown source role: \(v.role)") }; return r }
    private static func blobSourceVersion(_ v: DaemonSourceVersion) -> AppDaemonSourceVersion { .with { $0.id = v.id; $0.sourceID = .with { $0.value = v.sourceID }; if let x = v.parentID { $0.parentID = x }; if let x = v.blobHash { $0.blobHash = x }; if let x = v.mimeType { $0.mimeType = x }; if let x = v.activityID { $0.activityID = x }; if let x = v.externalIdentity { $0.externalIdentity = x }; $0.fetchedAt = .init(date: v.fetchedAt) } }
    private static func blobPage(_ v: DaemonPageMetadata) -> AppDaemonPageMetadata { .with { $0.id = .with { $0.value = v.id }; $0.title = v.title; $0.slug = v.slug; $0.createdAt = .init(date: v.createdAt); $0.updatedAt = .init(date: v.updatedAt); $0.version = Int32(v.version); if let x = v.createdBy { $0.createdBy = x }; if let x = v.lastEditedBy { $0.lastEditedBy = x } } }
    private static func blobMarkdown(_ v: DaemonSourceMarkdownVersionHeader) -> AppDaemonSourceMarkdownVersionHeader { .with { $0.id = v.id; $0.sourceID = v.sourceID; if let x = v.parentID { $0.parentID = x }; switch v.origin { case .extraction: $0.origin = .extraction; case .user: $0.origin = .user; case .revert: $0.origin = .revert; case .source: $0.origin = .source; case .transcript: $0.origin = .transcript }; $0.mimeType = v.mimeType; if let x = v.note { $0.note = x }; $0.createdAt = .init(date: v.createdAt); if let x = v.activityID { $0.activityID = x }; if let x = v.sourceVersionID { $0.sourceVersionID = x }; if let x = v.blobHash { $0.blobHash = x }; if let x = v.technique { $0.technique = x } } }
    private static func blobPageSource(_ v: DaemonPageVersionSourceInput) throws -> AppDaemonPageVersionSourceInput { var r = AppDaemonPageVersionSourceInput(); r.sourceID = .with { $0.value = v.sourceID }; switch v.role { case .primary: r.role = .primary; case .supporting: r.role = .supporting; case .quoted: throw AppDaemonFailure(code: .invalidRequest, message: "The wire format does not support quoted source role.") }; return r }
    private static func blobAgentEvent(_ v: DaemonAgentEvent) throws -> AppDaemonAgentEvent { var r = AppDaemonAgentEvent(); switch v { case .userText(let x): r.userText = x; case .systemInit(let x): r.systemInitModel = x; case .assistantText(let x): r.assistantText = x; case .thinking(let x): r.thinking = x; case .thinkingDelta(let x): r.thinkingDelta = x; case .assistantTextDelta(let x): r.assistantTextDelta = x; case .toolUse(let n, let i): r.toolUse = .with { $0.name = n; $0.inputSummary = i }; case .toolResult(let e, let s): r.toolResult = .with { $0.isError = e; if let s { $0.summary = s } }; case .subagent(let t, let d, let c): r.subagent = .with { $0.subagentType = t; $0.description_p = d; $0.isCompletion = c }; case .result(let e, let t): r.result = .with { $0.isError = e; $0.text = t }; case .messageStop: r.messageStop = true; case .turnFailed(let reason): r.turnFailed.reason = String(describing: reason); case .raw(let x): r.raw = x }; return r }
    
    static func blobMap(_ v: DaemonAddSnapshotImageReply) throws -> AppDaemonAddSnapshotImageReply {
        var r = AppDaemonAddSnapshotImageReply()
        r.source = try blobSourceSummary(v.source)
        r.outcome = blobOutcome(v.outcome)
        if let e = v.event { r.event = blobEvent(e) }
        return r
    }
    static func blobMap(_ v: DaemonAddSourceReply) throws -> AppDaemonAddSourceReply {
        var r = AppDaemonAddSourceReply()
        r.source = try blobSourceSummary(v.source)
        r.outcome = blobOutcome(v.outcome)
        if let e = v.event { r.event = blobEvent(e) }
        return r
    }
    static func blobMap(_ v: DaemonAppendChatMessagesReply) throws -> AppDaemonAppendChatMessagesReply {
        var r = AppDaemonAppendChatMessagesReply()
        r.messages = try v.messages.map(blobChatMessage)
        r.outcome = blobOutcome(v.outcome)
        if let e = v.event { r.event = blobEvent(e) }
        return r
    }
    static func blobMap(_ v: DaemonAppendChatTranscriptItemsReply) throws -> AppDaemonAppendChatTranscriptItemsReply {
        var r = AppDaemonAppendChatTranscriptItemsReply()
        r.items = try v.items.map(blobTranscriptItem)
        r.outcome = blobOutcome(v.outcome)
        if let e = v.event { r.event = blobEvent(e) }
        return r
    }
    static func blobMap(_ v: DaemonAppendContentVersionReply) -> AppDaemonAppendContentVersionReply { .with { $0.version = blobSourceVersion(v.version); $0.outcome = blobOutcome(v.outcome); if let e = v.event { $0.event = blobEvent(e) } } }
    static func blobMap(_ v: DaemonAppendDerivedMarkdownReply) -> AppDaemonAppendDerivedMarkdownReply { .with { $0.version = blobMarkdown(v.version); $0.outcome = blobOutcome(v.outcome); if let e = v.event { $0.event = blobEvent(e) } } }
    static func blobMap(_ v: DaemonAppendFetchMarkdownReply) -> AppDaemonAppendFetchMarkdownReply { .with { $0.version = blobMarkdown(v.version); $0.outcome = blobOutcome(v.outcome); if let e = v.event { $0.event = blobEvent(e) } } }
    static func blobMap(_ v: DaemonAppendHostSpeechTranscriptReply) -> AppDaemonAppendHostSpeechTranscriptReply { .with { $0.version = blobMarkdown(v.version); $0.outcome = blobOutcome(v.outcome); if let e = v.event { $0.event = blobEvent(e) } } }
    static func blobMap(_ v: DaemonAppendInstalledPackageMarkdownReply) -> AppDaemonAppendInstalledPackageMarkdownReply { .with { $0.version = blobMarkdown(v.version); $0.outcome = blobOutcome(v.outcome); if let e = v.event { $0.event = blobEvent(e) } } }
    static func blobMap(_ v: DaemonAppendPageVersionReply) -> AppDaemonAppendPageVersionReply { .with { $0.versionID = .with { $0.value = v.versionID }; $0.outcome = blobOutcome(v.outcome); if let e = v.event { $0.event = blobEvent(e) } } }
    static func blobMap(_ v: DaemonAppendProcessedMarkdownReply) -> AppDaemonAppendProcessedMarkdownReply { .with { $0.version = blobMarkdown(v.version); $0.outcome = blobOutcome(v.outcome); if let e = v.event { $0.event = blobEvent(e) } } }
    static func blobMap(_ v: DaemonDedupProcessedMarkdownReply) -> AppDaemonDedupProcessedMarkdownReply {
        .with {
            $0.beforeVersionCount = v.beforeVersionCount
            $0.afterVersionCount = v.afterVersionCount
            $0.collapsedCount = v.collapsedCount
            $0.keptHeadVersionID = v.keptHeadVersionID
            $0.runs = v.runs.map { run in
                .with { $0.keptVersionID = run.keptVersionID; $0.droppedVersionIds = run.droppedVersionIDs }
            }
            $0.outcome = blobOutcome(v.outcome)
        }
    }

    static func blobMap(_ v: DaemonAppendUserProcessedMarkdownReply) -> AppDaemonAppendUserProcessedMarkdownReply { .with { $0.version = blobMarkdown(v.version); $0.outcome = blobOutcome(v.outcome); if let e = v.event { $0.event = blobEvent(e) } } }
    static func blobMap(_ v: DaemonAttachAcquiredBytesReply) -> AppDaemonAttachAcquiredBytesReply { .with { $0.version = blobSourceVersion(v.version); $0.outcome = blobOutcome(v.outcome); if let e = v.event { $0.event = blobEvent(e) } } }
    static func blobMap(_ v: DaemonCheckpointStreamingMessageReply) -> AppDaemonCheckpointStreamingMessageReply { .with { $0.outcome = blobOutcome(v.outcome); if let e = v.event { $0.event = blobEvent(e) } } }
    static func blobMap(_ v: DaemonClaimNextPersistedChatTurnReply) throws -> AppDaemonClaimNextPersistedChatTurnReply {
        var r = AppDaemonClaimNextPersistedChatTurnReply()
        if let t = v.turn { r.turn = try blobTurn(t) }
        r.outcome = blobOutcome(v.outcome)
        if let e = v.event { r.event = blobEvent(e) }
        return r
    }
    static func blobMap(_ v: DaemonCreatePageReply) -> AppDaemonCreatePageReply { .with { $0.page = blobPage(v.page); $0.body = blobHandle(v.body); $0.bodyByteCount = Int64(v.bodyByteCount); $0.outcome = blobOutcome(v.outcome); if let e = v.event { $0.event = blobEvent(e) } } }
    static func blobMap(_ v: DaemonEnqueuePersistedChatTurnReply) throws -> AppDaemonEnqueuePersistedChatTurnReply {
        var r = AppDaemonEnqueuePersistedChatTurnReply()
        r.turn = try blobTurn(v.turn)
        r.outcome = blobOutcome(v.outcome)
        if let e = v.event { r.event = blobEvent(e) }
        return r
    }
    static func blobMap(_ v: DaemonFinishPersistedChatTurnReply) throws -> AppDaemonFinishPersistedChatTurnReply {
        var r = AppDaemonFinishPersistedChatTurnReply()
        r.turn = try blobTurn(v.turn)
        r.outcome = blobOutcome(v.outcome)
        if let e = v.event { r.event = blobEvent(e) }
        return r
    }
    static func blobMap(_ v: DaemonGetWikiIndexReply) -> AppDaemonGetWikiIndexReply { .with { $0.body = blobHandle(v.body); $0.bodyByteCount = Int64(v.bodyByteCount) } }
    static func blobMap(_ v: DaemonGetWikiStrategyReply) throws -> AppDaemonGetWikiStrategyReply {
        var r = AppDaemonGetWikiStrategyReply()
        if let s = v.strategy { r.strategy = try blobStrategy(s) }
        return r
    }
    static func blobMap(_ v: DaemonMissingChatEmbeddingWorkReply) -> AppDaemonMissingChatEmbeddingWorkReply { .with { $0.work = blobHandle(v.work); $0.itemCount = Int64(v.itemCount) } }
    static func blobMap(_ v: DaemonMissingPageEmbeddingWorkReply) -> AppDaemonMissingPageEmbeddingWorkReply { .with { $0.work = blobHandle(v.work); $0.itemCount = Int64(v.itemCount) } }
    static func blobMap(_ v: DaemonMissingSourceEmbeddingWorkReply) -> AppDaemonMissingSourceEmbeddingWorkReply { .with { $0.work = blobHandle(v.work); $0.itemCount = Int64(v.itemCount) } }
    static func blobMap(_ v: DaemonPageVersionBodyReply) -> AppDaemonPageVersionBodyReply { .with { if let b = v.body { $0.body = blobHandle(b) }; $0.bodyByteCount = Int64(v.bodyByteCount) } }
    static func blobMap(_ v: DaemonProcessedMarkdownHeadReply) -> AppDaemonProcessedMarkdownHeadReply { .with { if let x = v.version { $0.version = blobMarkdown(x) }; if let x = v.content { $0.content = blobHandle(x) }; $0.contentByteCount = Int64(v.contentByteCount) } }
    static func blobMap(_ v: DaemonProcessedMarkdownVersionReply) -> AppDaemonProcessedMarkdownVersionReply { .with { if let x = v.version { $0.version = blobMarkdown(x) }; if let x = v.content { $0.content = blobHandle(x) }; $0.contentByteCount = Int64(v.contentByteCount) } }
    static func blobMap(_ v: DaemonRecordMarkdownExtractionReply) -> AppDaemonRecordMarkdownExtractionReply { .with { $0.version = blobMarkdown(v.version); $0.outcome = blobOutcome(v.outcome); if let e = v.event { $0.event = blobEvent(e) } } }
    static func blobMap(_ v: DaemonSaveWikiStrategyReply) throws -> AppDaemonSaveWikiStrategyReply { var r = AppDaemonSaveWikiStrategyReply(); r.result = try blobSave(v.result); r.outcome = blobOutcome(v.outcome); if let e = v.event { r.event = blobEvent(e) }; return r }
    static func blobMap(_ v: DaemonSetWorkspaceIndexBodyReply) -> AppDaemonSetWorkspaceIndexBodyReply { .with { $0.outcome = blobOutcome(v.outcome); if let e = v.event { $0.event = blobEvent(e) } } }
    static func blobMap(_ v: DaemonSourceContentReply) -> AppDaemonSourceContentReply { .with { if let x = v.bytes { $0.bytes = blobHandle(x) }; $0.byteCount = Int64(v.byteCount) } }
    static func blobMap(_ v: DaemonStoreChatChunksReply) -> AppDaemonStoreChatChunksReply { .with { $0.outcome = blobOutcome(v.outcome) } }
    static func blobMap(_ v: DaemonStorePageChunksReply) -> AppDaemonStorePageChunksReply { .with { $0.outcome = blobOutcome(v.outcome) } }
    static func blobMap(_ v: DaemonStoreSourceChunksReply) -> AppDaemonStoreSourceChunksReply { .with { $0.outcome = blobOutcome(v.outcome) } }
    static func blobMap(_ v: DaemonUpdatePageReply) -> AppDaemonUpdatePageReply { .with { $0.outcome = blobOutcome(v.outcome); if let e = v.event { $0.event = blobEvent(e) } } }
    static func blobMap(_ v: DaemonUpdateWikiIndexReply) -> AppDaemonUpdateWikiIndexReply { .with { $0.outcome = blobOutcome(v.outcome); if let e = v.event { $0.event = blobEvent(e) } } }
    static func blobMap(_ v: DaemonWorkspacePageBodyReply) -> AppDaemonWorkspacePageBodyReply { .with { if let x = v.body { $0.body = blobHandle(x) }; $0.bodyByteCount = Int64(v.bodyByteCount) } }
    static func blobMap(_ v: DaemonWorkspaceWritePageReply) -> AppDaemonWorkspaceWritePageReply { .with { if let x = v.versionID { $0.versionID = .with { $0.value = x } }; $0.outcome = blobOutcome(v.outcome); if let e = v.event { $0.event = blobEvent(e) } } }

    private static func blobChatMessage(_ v: DaemonChatMessage) throws -> AppDaemonChatMessage {
        var r = AppDaemonChatMessage()
        r.id = .with { $0.value = v.id }
        r.chatID = .with { $0.value = v.chatID }
        r.seq = Int32(v.seq)
        r.event = try blobAgentEvent(v.event)
        r.createdAt = .init(date: v.createdAt)
        r.isDraft = v.isDraft
        return r
    }
    private static func blobTranscriptItem(_ v: DaemonPersistedChatTranscriptItem) throws -> AppDaemonPersistedChatTranscriptItem {
        var r = AppDaemonPersistedChatTranscriptItem()
        r.cursor.rawValue = v.cursor.rawValue
        switch v.item {
        case .message(let x):
            r.item.item = .message(.with { $0.messageID = x.messageID; $0.turnID = .with { $0.value = x.turnID }; $0.text = x.text; $0.createdAt = .init(date: x.createdAt); switch x.role { case .user: $0.role = .user; case .assistant: $0.role = .assistant; case .reasoning: $0.role = .reasoning } })
        case .toolCall(let x):
            r.item.item = .toolCall(.with { $0.toolCallID = x.toolCallID; $0.turnID = .with { $0.value = x.turnID }; $0.toolName = x.toolName; if let z = x.detail { $0.detail = z }; if let z = x.output { $0.output = z }; if let z = x.permissionRequestID { $0.permissionRequestID = z }; $0.updatedAt = .init(date: x.updatedAt); switch x.status { case .pending: $0.status = .pending; case .running: $0.status = .running; case .completed: $0.status = .completed; case .failed: $0.status = .failed; case .cancelled: $0.status = .cancelled } })
        case .systemNotice(let x):
            r.item.item = .systemNotice(.with { $0.noticeID = x.noticeID; if let z = x.turnID { $0.turnID = .with { $0.value = z } }; $0.title = x.title; $0.message = x.message; $0.createdAt = .init(date: x.createdAt); switch x.kind { case .session: $0.kind = .session; case .recovery: $0.kind = .recovery; case .queue: $0.kind = .queue; case .diagnostics: $0.kind = .diagnostics } })
        case .turnFailure(let x):
            r.item.item = .turnFailure(.with { $0.failureID = x.failureID; $0.turnID = .with { $0.value = x.turnID }; $0.message = x.message; $0.createdAt = .init(date: x.createdAt); switch x.category { case .cancelled: $0.category = .cancelled; case .interrupted: $0.category = .interrupted; case .runtimeError: $0.category = .runtimeError; case .permissionDenied: $0.category = .permissionDenied; case .transportError: $0.category = .transportError } })
        }
        if let x = v.projectedEventJSON { r.projectedEventJson = x }
        r.projectedPlainText = v.projectedPlainText
        r.createdAt = .init(date: v.createdAt)
        if let x = v.summary { r.summary = x }
        return r
    }
    private static func blobTurn(_ v: DaemonPersistedChatTurn) throws -> AppDaemonPersistedChatTurn { .with { $0.chatID = .with { $0.value = v.chatID }; $0.ordinal = Int32(v.ordinal); if let x = v.editedAt { $0.editedAt = .init(date: x) }; if let x = v.claimID { $0.claimID = .with { $0.value = x } }; if let x = v.claimedAt { $0.claimedAt = .init(date: x) }; if let x = v.providerSubmittedAt { $0.providerSubmittedAt = .init(date: x) }; if let x = v.providerSessionID { $0.providerSessionID = .with { $0.value = x } }; if let x = v.terminalMessage { $0.terminalMessage = x }; if let x = v.providerID { $0.providerID = .with { $0.value = x } }; if let x = v.modelID { $0.modelID = .with { $0.value = x } }; if let x = v.finishedAt { $0.finishedAt = .init(date: x) } } }
    private static func blobStrategy(_ v: DaemonStrategySnapshot) throws -> AppDaemonStrategySnapshot { .with { $0.strategy = .with { $0.name = v.name; $0.instructions = v.instructions; $0.revision = .with { $0.rawValue = v.revision }; $0.updatedAt = .init(date: v.updatedAt) }; $0.revision = .with { $0.rawValue = v.revision } } }
    private static func blobSave(_ v: DaemonWikiStrategySaveOutcome) throws -> AppDaemonWikiStrategySaveOutcome { var r = AppDaemonWikiStrategySaveOutcome(); switch v { case .unchanged: r.kind = .unchanged; case .saved(let rev, let s): r.kind = .saved; r.revision = .with { $0.rawValue = rev }; if let s { r.strategy = .with { $0.name = s.name; $0.instructions = s.instructions; $0.revision = .with { $0.rawValue = s.revision }; $0.updatedAt = .init(date: s.updatedAt) } }; }; return r }
}
#endif
