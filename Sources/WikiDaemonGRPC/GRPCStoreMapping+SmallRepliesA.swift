#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiDaemonGRPCContract

extension GRPCStoreMapping {
    static func smallReplyActiveContentVersion(_ dto: DaemonActiveContentVersionReply) throws -> AppDaemonActiveContentVersionReply {
        .with { if let version = dto.version { $0.version = smallSourceVersion(version) } }
    }

    static func smallReplyActiveExtractionProvenance(_ dto: DaemonActiveExtractionProvenanceReply) throws -> AppDaemonActiveExtractionProvenanceReply {
        var reply = AppDaemonActiveExtractionProvenanceReply()
        if let provenance = dto.provenance { reply.provenance = try smallExtractionProvenance(provenance) }
        return reply
    }

    static func smallReplyChatAttachments(_ dto: DaemonChatAttachmentsReply) throws -> AppDaemonChatAttachmentsReply {
        .with { reply in
            reply.targets = dto.targets.map { target in
                .with {
                    switch target {
                    case .page(let id): $0.page = .with { $0.value = id }
                    case .source(let id): $0.source = .with { $0.value = id }
                    case .chat(let id): $0.chat = .with { $0.value = id }
                    }
                }
            }
        }
    }

    static func smallReplyChatTranscriptCheckpoint(_ dto: DaemonChatTranscriptCheckpointReply) throws -> AppDaemonChatTranscriptCheckpointReply {
        .with { $0.checkpoint = .with { $0.rawValue = dto.checkpoint.rawValue } }
    }

    static func smallReplyChatUsageSummary(_ dto: DaemonChatUsageSummaryReply) throws -> AppDaemonChatUsageSummaryReply {
        let value = dto.summary
        var summary = AppDaemonChatUsageSummary()
        if let turn = value.latestTurn { summary.latestTurn = try smallChatTurnUsage(turn) }
        summary.inputTokens = try smallInt32(value.inputTokens)
        summary.outputTokens = try smallInt32(value.outputTokens)
        summary.thoughtTokens = try smallInt32(value.thoughtTokens)
        summary.cacheReadTokens = try smallInt32(value.cacheReadTokens)
        summary.cacheWriteTokens = try smallInt32(value.cacheWriteTokens)
        if let cost = value.cost { summary.cost = NSDecimalNumber(decimal: cost).doubleValue }
        if let currency = value.currency { summary.currency = currency }
        return .with { $0.summary = summary }
    }

    static func smallReplyFetchState(_ dto: DaemonFetchStateReply) throws -> AppDaemonFetchStateReply {
        .with {
            switch dto.state {
            case nil: break
            case .pending?: $0.state = .pending
            case .formatJobPending?: $0.state = .formatJobPending
            case .complete?: $0.state = .complete
            }
        }
    }

    static func smallReplyGetChat(_ dto: DaemonGetChatReply) throws -> AppDaemonGetChatReply {
        let value = dto.chat
        let messageCount = try smallInt32(value.messageCount)
        return .with { reply in
            reply.chat = .with {
                $0.id = .with { $0.value = value.id }
                switch value.kind {
                case .edit: $0.kind = .edit
                }
                $0.title = value.title
                $0.createdAt = .init(date: value.createdAt)
                $0.updatedAt = .init(date: value.updatedAt)
                $0.messageCount = messageCount
                if let id = value.acpSessionId { $0.acpSessionID = .with { $0.value = id } }
                if let id = value.modelProviderId { $0.modelProviderID = .with { $0.value = id } }
                if let id = value.modelId { $0.modelID = .with { $0.value = id } }
                if let id = value.configuredThinkingOptionID { $0.configuredThinkingOptionID = .with { $0.value = id } }
                if let id = value.effectiveThinkingOptionID { $0.effectiveThinkingOptionID = .with { $0.value = id } }
            }
        }
    }

    static func smallReplyGetMetadata(_ dto: DaemonGetMetadataReply) throws -> AppDaemonGetMetadataReply {
        .with { if let value = dto.value { $0.value = value } }
    }

    static func smallReplyGetWikiStrategyState(_ dto: DaemonGetWikiStrategyStateReply) throws -> AppDaemonGetWikiStrategyStateReply {
        .with { reply in
            reply.state = .with { state in
                if let value = dto.state.strategy {
                    state.strategy = .with {
                        $0.name = value.name
                        $0.instructions = value.instructions
                        $0.revision = .with { $0.rawValue = value.revision }
                        $0.updatedAt = .init(date: value.updatedAt)
                    }
                }
                if let revision = dto.state.revision { state.revision = .with { $0.rawValue = revision } }
            }
        }
    }

    static func smallReplyHasImageSiblings(_ dto: DaemonHasImageSiblingsReply) throws -> AppDaemonHasImageSiblingsReply {
        .with { $0.hasSiblings_p = dto.hasSiblings }
    }

    static func smallReplyHasProcessedMarkdown(_ dto: DaemonHasProcessedMarkdownReply) throws -> AppDaemonHasProcessedMarkdownReply {
        .with { $0.hasAny_p = dto.hasAny }
    }

    static func smallReplyInitialContentVersion(_ dto: DaemonInitialContentVersionReply) throws -> AppDaemonInitialContentVersionReply {
        .with { if let version = dto.version { $0.version = smallSourceVersion(version) } }
    }

    static func smallReplyPageHeadSources(_ dto: DaemonPageHeadSourcesReply) throws -> AppDaemonPageHeadSourcesReply {
        let sources: [AppDaemonPageVersionSource] = try dto.sources.map { value in
            let role: AppDaemonPageVersionSourceRole
            switch value.role {
            case .primary: role = .primary
            case .supporting: role = .supporting
            case .quoted: throw AppDaemonFailure(code: .invalidRequest, message: "The protobuf schema has no quoted source role.")
            }
            return .with {
                $0.pageVersionID = .with { $0.value = value.pageVersionID }
                $0.sourceID = .with { $0.value = value.sourceID }
                $0.role = role
            }
        }
        return .with { $0.sources = sources }
    }

    private static func smallSourceVersion(_ value: DaemonSourceVersion) -> AppDaemonSourceVersion {
        .with {
            $0.id = value.id
            $0.sourceID = .with { $0.value = value.sourceID }
            if let parentID = value.parentID { $0.parentID = parentID }
            if let blobHash = value.blobHash { $0.blobHash = blobHash }
            if let mimeType = value.mimeType { $0.mimeType = mimeType }
            if let activityID = value.activityID { $0.activityID = activityID }
            if let externalIdentity = value.externalIdentity { $0.externalIdentity = externalIdentity }
            $0.fetchedAt = .init(date: value.fetchedAt)
        }
    }

    private static func smallChatTurnUsage(_ value: DaemonChatTurnUsage) throws -> AppDaemonChatTurnUsage {
        var turn = AppDaemonChatTurnUsage()
        turn.turnID = .with { $0.value = value.turnID }
        if let id = value.providerID { turn.providerID = .with { $0.value = id } }
        if let id = value.modelID { turn.modelID = .with { $0.value = id } }
        if let date = value.startedAt { turn.startedAt = .init(date: date) }
        if let date = value.finishedAt { turn.finishedAt = .init(date: date) }
        switch value.state {
        case .queued: turn.state = .queued
        case .claimed: turn.state = .claimed
        case .providerSubmitted: turn.state = .providerSubmitted
        case .completed: turn.state = .completed
        case .cancelled: turn.state = .cancelled
        case .failed: turn.state = .failed
        }
        if let count = value.inputTokens { turn.inputTokens = try smallInt32(count) }
        if let count = value.outputTokens { turn.outputTokens = try smallInt32(count) }
        if let count = value.thoughtTokens { turn.thoughtTokens = try smallInt32(count) }
        if let count = value.cacheReadTokens { turn.cacheReadTokens = try smallInt32(count) }
        if let count = value.cacheWriteTokens { turn.cacheWriteTokens = try smallInt32(count) }
        if let cost = value.cost { turn.cost = NSDecimalNumber(decimal: cost).doubleValue }
        if let currency = value.currency { turn.currency = currency }
        return turn
    }

    private static func smallInt32(_ value: Int) throws -> Int32 {
        guard let result = Int32(exactly: value) else {
            throw AppDaemonFailure(code: .invalidRequest, message: "Count is outside the protobuf int32 range.")
        }
        return result
    }

    private static func smallExtractionProvenance(_ value: DaemonExtractionProvenance) throws -> AppDaemonExtractionProvenance {
        var provenance = AppDaemonExtractionProvenance()
        provenance.markdownVersionID = .with { $0.rawValue = value.markdownVersionID }
        provenance.sourceID = .with { $0.value = value.sourceID }
        switch value.origin {
        case .extraction: provenance.origin = .extraction
        case .user: provenance.origin = .user
        case .revert: provenance.origin = .revert
        case .source: provenance.origin = .source
        case .transcript: provenance.origin = .transcript
        }
        if let producer = value.producer { provenance.producer = try smallExtractionProducer(producer) }
        if let id = value.providerID { provenance.providerID = .with { $0.value = id } }
        if let id = value.modelID { provenance.modelID = .with { $0.value = id } }
        if let version = value.toolVersion { provenance.toolVersion = version }
        provenance.createdAt = .init(date: value.createdAt)
        if let id = value.sourceVersionID { provenance.sourceVersionID = .with { $0.rawValue = id } }
        return provenance
    }

    private static func smallExtractionProducer(_ value: DaemonExtractionProducer) throws -> AppDaemonExtractionProducer {
        var producer = AppDaemonExtractionProducer()
        switch value {
        case .backend(let backend):
            producer.kind = .backend
            producer.backend = backend
        case .tool(let tool):
            producer.kind = .tool
            producer.tool = tool
        case .legacy(let technique):
            producer.kind = .legacy
            if let technique { producer.rawTechnique = technique }
        case .installedPackage(let package):
            guard let revision = Int32(package.protocolRevision) else {
                throw AppDaemonFailure(code: .invalidRequest, message: "Invalid extractor protocol revision.")
            }
            producer.kind = .installedPackage
            producer.installedPackage = .with {
                $0.packageID = package.packageID
                $0.version = package.version
                $0.digest = package.digestHex
                $0.registrationID = package.registrationID
                $0.protocolRevision = revision
                $0.reportedMetadata = .with { metadata in
                    let value = package.reportedMetadata
                    if let field = value.toolName { metadata.toolName = field }
                    if let field = value.toolVersion { metadata.toolVersion = field }
                    if let field = value.modelName { metadata.modelName = field }
                    if let field = value.modelVersion { metadata.modelVersion = field }
                    if let field = value.language { metadata.language = field }
                    if let field = value.transcriptGenerated { metadata.transcriptGenerated = field }
                }
            }
        case .hostSpeech(let speech):
            producer.kind = .hostSpeech
            producer.hostSpeech = .with {
                $0.engine = speech.engine
                $0.localeID = speech.localeID
                // The DTO carries only the fetcher's registration ID.
                $0.acquisitionFetcher = .with { $0.registrationID = speech.acquisitionFetcher }
            }
        }
        return producer
    }
}
#endif
