#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiDaemonGRPCContract

extension GRPCStoreMapping {
    public static func blobRequest(
        from arm: AppDaemonStoreBlobRequest.OneOf_Operation
    ) throws -> (operation: String, stamp: DaemonMutationStamp?, payload: Data?) {
        try blobRequest(from: arm) { _ in
            throw invalidBlob("A staged payload reference requires a handle lookup.")
        }
    }

    private static func blobMutationStamp(
        from arm: AppDaemonStoreBlobRequest.OneOf_Operation
    ) throws -> DaemonMutationStamp? {
        let stamp: AppDaemonMutationStamp? = switch arm {
        case .addSnapshotImage(let r): r.hasStamp ? r.stamp : nil
        case .addSource(let r): r.hasStamp ? r.stamp : nil
        case .appendChatMessages(let r): r.hasStamp ? r.stamp : nil
        case .appendChatTranscriptItems(let r): r.hasStamp ? r.stamp : nil
        case .appendContentVersion(let r): r.hasStamp ? r.stamp : nil
        case .appendDerivedMarkdown(let r): r.hasStamp ? r.stamp : nil
        case .appendFetchMarkdown(let r): r.hasStamp ? r.stamp : nil
        case .appendHostSpeechTranscript(let r): r.hasStamp ? r.stamp : nil
        case .appendInstalledPackageMarkdown(let r): r.hasStamp ? r.stamp : nil
        case .appendPageVersion(let r): r.hasStamp ? r.stamp : nil
        case .appendProcessedMarkdown(let r): r.hasStamp ? r.stamp : nil
        case .dedupProcessedMarkdown(let r): r.hasStamp ? r.stamp : nil
        case .appendUserProcessedMarkdown(let r): r.hasStamp ? r.stamp : nil
        case .attachAcquiredBytes(let r): r.hasStamp ? r.stamp : nil
        case .checkpointStreamingMessage(let r): r.hasStamp ? r.stamp : nil
        case .claimNextPersistedChatTurn(let r): r.hasStamp ? r.stamp : nil
        case .createPage(let r): r.hasStamp ? r.stamp : nil
        case .enqueuePersistedChatTurn(let r): r.hasStamp ? r.stamp : nil
        case .finishPersistedChatTurn(let r): r.hasStamp ? r.stamp : nil
        case .recordMarkdownExtraction(let r): r.hasStamp ? r.stamp : nil
        case .saveWikiStrategy(let r): r.hasStamp ? r.stamp : nil
        case .setWorkspaceIndexBody(let r): r.hasStamp ? r.stamp : nil
        case .storeChatChunks(let r): r.hasStamp ? r.stamp : nil
        case .storePageChunks(let r): r.hasStamp ? r.stamp : nil
        case .storeSourceChunks(let r): r.hasStamp ? r.stamp : nil
        case .updatePage(let r): r.hasStamp ? r.stamp : nil
        case .updateWikiIndex(let r): r.hasStamp ? r.stamp : nil
        case .workspaceWritePage(let r): r.hasStamp ? r.stamp : nil
        case .getWikiIndex, .getWikiStrategy, .missingChatEmbeddingWork, .missingPageEmbeddingWork,
             .missingSourceEmbeddingWork, .pageVersionBody, .processedMarkdownHead,
             .processedMarkdownVersion, .sourceContent, .workspacePageBody: nil
        }
        guard let stamp else { return nil }
        guard let requestID = String(bytes: stamp.requestID, encoding: .utf8),
              isCanonicalMutationRequestID(requestID) else {
            throw invalidBlob("Invalid mutation stamp request ID.")
        }
        return DaemonMutationStamp(requestID: requestID, expectedEpoch: stamp.expectedEpoch)
    }

    public static func blobRequestWikiID(
        from request: AppDaemonStoreBlobRequest
    ) -> String { request.wikiID.value }

    /// Resolve each ID in the caller's authenticated staging scope. The wire reference
    /// does not carry the byte count or digest required by the executor DTO.
    public static func blobRequest(
        from arm: AppDaemonStoreBlobRequest.OneOf_Operation,
        resolveHandle: (Data) throws -> DaemonPayloadHandle
    ) throws -> (operation: String, stamp: DaemonMutationStamp?, payload: Data?) {
        let stamp = try blobMutationStamp(from: arm)
        func encode<T: Encodable>(_ operation: DaemonStoreOperation, _ dto: T) throws -> (String, DaemonMutationStamp?, Data?) {
            (operation.rawValue, stamp, try encodeLegacyRequest(dto))
        }
        func handle(_ ref: AppDaemonPayloadHandleRef) throws -> DaemonPayloadHandle {
            guard !ref.id.isEmpty else { throw invalidBlob("A staged payload ID is required.") }
            return try resolveHandle(ref.id)
        }
        switch arm {
        case .addSnapshotImage(let r):
            return try encode(.addSnapshotImage, DaemonAddSnapshotImageRequest(
                filename: r.filename, data: handle(r.data), detectionHints: blobHints(r.detectionHints),
                originalPath: r.originalPath, sourceURL: r.sourceURL, activityID: r.activityID.value,
                role: blobRole(r.role)))
        case .addSource(let r):
            let metadata = r.ingestMetadata
            return try encode(.addSource, DaemonAddSourceRequest(
                filename: r.filename, data: handle(r.data), detectionHints: blobHints(r.detectionHints),
                ingestMetadata: r.hasIngestMetadata ? DaemonSourceIngestMetadata(
                    externalItemID: metadata.hasExternalItemID ? metadata.externalItemID : nil,
                    externalItemTitle: metadata.hasExternalItemTitle ? metadata.externalItemTitle : nil) : nil,
                provenance: r.hasProvenance ? blobProvenance(r.provenance) : nil, role: blobRole(r.role),
                originalPath: r.hasOriginalPath ? r.originalPath : nil,
                activityID: r.hasActivityID ? r.activityID.value : nil,
                resolvedDisplayName: r.hasResolvedDisplayName ? r.resolvedDisplayName : nil))
        case .appendChatMessages(let r):
            return try encode(.appendChatMessages, DaemonAppendChatMessagesRequest(
                chatID: r.chatID.value, events: handle(r.events), eventCount: Int(r.eventCount)))
        case .appendChatTranscriptItems(let r):
            return try encode(.appendChatTranscriptItems, DaemonAppendChatTranscriptItemsRequest(
                chatID: r.chatID.value, items: handle(r.items), itemCount: Int(r.itemCount)))
        case .appendContentVersion(let r):
            return try encode(.appendContentVersion, DaemonAppendContentVersionRequest(
                sourceID: r.sourceID.value, data: handle(r.data), detectionHints: blobHints(r.detectionHints),
                provenance: r.hasProvenance ? blobProvenance(r.provenance) : nil))
        case .appendDerivedMarkdown(let r):
            return try encode(.appendDerivedMarkdown, DaemonAppendDerivedMarkdownRequest(
                sourceID: r.sourceID.value, content: handle(r.content), origin: blobOrigin(r.origin),
                producer: r.hasProducer ? blobProducer(r.producer) : nil,
                providerID: r.hasProviderID ? r.providerID.value : nil,
                modelID: r.hasModelID ? r.modelID.value : nil,
                toolVersion: r.hasToolVersion ? r.toolVersion : nil,
                sourceVersionID: r.hasSourceVersionID ? r.sourceVersionID.value : nil,
                note: r.hasNote ? r.note : nil))
        case .appendFetchMarkdown(let r):
            return try encode(.appendFetchMarkdown, DaemonAppendFetchMarkdownRequest(
                sourceID: r.sourceID.value, content: handle(r.content), package: blobPackage(r.package),
                externalItemKey: r.hasExternalItemKey ? r.externalItemKey : nil,
                externalItemTitle: r.hasExternalItemTitle ? r.externalItemTitle : nil,
                sourceVersionID: r.sourceVersionID.value))
        case .appendHostSpeechTranscript(let r):
            return try encode(.appendHostSpeechTranscript, DaemonAppendHostSpeechTranscriptRequest(
                sourceID: r.sourceID.value, content: handle(r.content), producer: blobSpeech(r.producer),
                sourceVersionID: r.sourceVersionID.value))
        case .appendInstalledPackageMarkdown(let r):
            return try encode(.appendInstalledPackageMarkdown, DaemonAppendInstalledPackageMarkdownRequest(
                sourceID: r.sourceID.value, content: handle(r.content), package: blobPackage(r.package),
                origin: blobOrigin(r.origin), toolVersion: r.hasToolVersion ? r.toolVersion : nil,
                sourceVersionID: r.hasSourceVersionID ? r.sourceVersionID.value : nil,
                note: r.hasNote ? r.note : nil))
        case .appendPageVersion(let r):
            return try encode(.appendPageVersion, DaemonAppendPageVersionRequest(
                pageID: r.pageID.value, title: r.title, body: r.hasBody ? handle(r.body) : nil,
                expectedHeadVersionID: r.hasExpectedHeadVersionID ? r.expectedHeadVersionID.value : nil,
                lastEditedBy: r.hasLastEditedBy ? r.lastEditedBy : nil,
                provenance: r.provenance.map(blobPageSource)))
        case .appendProcessedMarkdown(let r):
            return try encode(.appendProcessedMarkdown, DaemonAppendProcessedMarkdownRequest(
                sourceID: r.sourceID.value, content: handle(r.content), origin: blobOrigin(r.origin),
                note: r.hasNote ? r.note : nil, technique: r.hasTechnique ? r.technique : nil))
        case .dedupProcessedMarkdown(let r):
            guard let stamp else { throw invalidBlob("A mutation stamp is required.") }
            return try encode(.dedupProcessedMarkdown, DaemonDedupProcessedMarkdownRequest(
                sourceID: r.sourceID, dryRun: r.dryRun, stamp: stamp))
        case .appendUserProcessedMarkdown(let r):
            return try encode(.appendUserProcessedMarkdown, DaemonAppendUserProcessedMarkdownRequest(
                sourceID: r.sourceID.value, content: handle(r.content), expectedHead: r.expectedHead.value))
        case .attachAcquiredBytes(let r):
            return try encode(.attachAcquiredBytes, DaemonAttachAcquiredBytesRequest(
                sourceID: r.sourceID.value, bytes: handle(r.bytes), mimeType: r.mimeType,
                originalFilename: r.hasOriginalFilename ? r.originalFilename : nil,
                externalItemKey: r.hasExternalItemKey ? r.externalItemKey : nil,
                externalItemTitle: r.hasExternalItemTitle ? r.externalItemTitle : nil,
                producer: r.hasProducer ? blobPackage(r.producer) : nil))
        case .checkpointStreamingMessage(let r):
            return try encode(.checkpointStreamingMessage, DaemonCheckpointStreamingMessageRequest(
                chatID: r.chatID.value, handle: r.handle, event: handle(r.event), isDraft: r.isDraft))
        case .claimNextPersistedChatTurn(let r):
            return try encode(.claimNextPersistedChatTurn, DaemonClaimNextPersistedChatTurnRequest(
                chatID: r.chatID.value, claimID: r.claimID.value, claimedAt: r.claimedAt.date,
                providerID: r.hasProviderID ? r.providerID.value : nil,
                modelID: r.hasModelID ? r.modelID.value : nil))
        case .createPage(let r):
            return try encode(.createPage, DaemonCreatePageRequest(
                title: r.title, body: r.hasBody ? handle(r.body) : nil,
                createdBy: r.hasCreatedBy ? r.createdBy : nil, provenance: r.provenance.map(blobPageSource)))
        case .enqueuePersistedChatTurn(let r):
            let s = r.submission
            let references: [DaemonChatContextReference] = try s.contextReferences.map { reference in
                switch reference.reference {
                case .page(let id): return .page(id: id.value)
                case .source(let id): return .source(id: id.value)
                case .chat(let id): return .chat(id: id.value)
                case nil: throw invalidBlob("A chat context target is required.")
                }
            }
            return try encode(.enqueuePersistedChatTurn, DaemonEnqueuePersistedChatTurnRequest(
                chatID: r.chatID.value, submission: DaemonChatTurnSubmission(
                    commandID: s.commandID.value, turnID: s.turnID.value, userText: s.userText,
                    contextReferences: references, submittedAt: s.submittedAt.date)))
        case .finishPersistedChatTurn(let r):
            return try encode(.finishPersistedChatTurn, DaemonFinishPersistedChatTurnRequest(
                chatID: r.chatID.value, turnID: r.turnID.value, claimID: r.claimID.value,
                state: blobTurnState(r.state), terminalMessage: r.hasTerminalMessage ? r.terminalMessage : nil,
                finishedAt: r.hasFinishedAt ? r.finishedAt.date : nil,
                usage: r.hasUsage ? blobUsage(r.usage) : nil))
        case .getWikiIndex:
            return try encode(.getWikiIndex, DaemonGetWikiIndexRequest())
        case .getWikiStrategy:
            return try encode(.getWikiStrategy, DaemonGetWikiStrategyRequest())
        case .missingChatEmbeddingWork:
            return try encode(.missingChatEmbeddingWork, DaemonMissingChatEmbeddingWorkRequest())
        case .missingPageEmbeddingWork:
            return try encode(.missingPageEmbeddingWork, DaemonMissingPageEmbeddingWorkRequest())
        case .missingSourceEmbeddingWork:
            return try encode(.missingSourceEmbeddingWork, DaemonMissingSourceEmbeddingWorkRequest())
        case .pageVersionBody(let r):
            return try encode(.pageVersionBody, DaemonPageVersionBodyRequest(versionID: r.versionID.value))
        case .processedMarkdownHead(let r):
            return try encode(.processedMarkdownHead, DaemonProcessedMarkdownHeadRequest(sourceID: r.sourceID.value))
        case .processedMarkdownVersion(let r):
            return try encode(.processedMarkdownVersion, DaemonProcessedMarkdownVersionRequest(versionID: r.versionID.value))
        case .recordMarkdownExtraction(let r):
            let backend: String
            switch r.backend {
            case .localPdf2Md: backend = "local-pdf2md"
            case .acp: backend = "acp"
            case .anthropic: backend = "anthropic"
            case .gemini: backend = "gemini"
            case .doclingServe: backend = "docling-serve"
            case .unspecified, .UNRECOGNIZED: throw invalidBlob("Invalid extraction backend.")
            }
            return try encode(.recordMarkdownExtraction, DaemonRecordMarkdownExtractionRequest(
                sourceID: r.sourceID.value, content: handle(r.content), backend: backend,
                sourceVersionID: r.hasSourceVersionID ? r.sourceVersionID.value : nil,
                note: r.hasNote ? r.note : nil, modelVersion: r.hasModelVersion ? r.modelVersion : nil))
        case .saveWikiStrategy(let r):
            return try encode(.saveWikiStrategy, DaemonSaveWikiStrategyRequest(
                name: r.name, instructions: handle(r.instructions),
                expectedRevision: r.hasExpectedRevision ? r.expectedRevision : nil))
        case .setWorkspaceIndexBody(let r):
            return try encode(.setWorkspaceIndexBody, DaemonSetWorkspaceIndexBodyRequest(
                workspaceID: r.workspaceID.value, indexBody: handle(r.indexBody), indexBaseVersion: r.indexBaseVersion))
        case .sourceContent(let r):
            let target: DaemonSourceContentRequest
            switch r.target {
            case .active(let id): target = .active(sourceID: id.value)
            case .version(let id): target = .version(versionID: id.value)
            case nil: throw invalidBlob("A source content target is required.")
            }
            return try encode(.sourceContent, target)
        case .storeChatChunks(let r):
            return try encode(.storeChatChunks, DaemonStoreChatChunksRequest(
                id: r.id.value, chunks: handle(r.chunks), chunkCount: Int(r.chunkCount)))
        case .storePageChunks(let r):
            return try encode(.storePageChunks, DaemonStorePageChunksRequest(
                id: r.id.value, chunks: handle(r.chunks), chunkCount: Int(r.chunkCount)))
        case .storeSourceChunks(let r):
            return try encode(.storeSourceChunks, DaemonStoreSourceChunksRequest(
                id: r.id.value, chunks: handle(r.chunks), chunkCount: Int(r.chunkCount)))
        case .updatePage(let r):
            return try encode(.updatePage, DaemonUpdatePageRequest(
                id: r.id.value, title: r.title, body: r.hasBody ? handle(r.body) : nil,
                lastEditedBy: r.hasLastEditedBy ? r.lastEditedBy : nil, provenance: r.provenance.map(blobPageSource)))
        case .updateWikiIndex(let r):
            return try encode(.updateWikiIndex, DaemonUpdateWikiIndexRequest(body: handle(r.body)))
        case .workspacePageBody(let r):
            return try encode(.workspacePageBody, DaemonWorkspacePageBodyRequest(
                workspaceID: r.workspaceID.value, pageID: r.pageID.value))
        case .workspaceWritePage(let r):
            return try encode(.workspaceWritePage, DaemonWorkspaceWritePageRequest(
                workspaceID: r.workspaceID.value, pageID: r.pageID.value, title: r.title,
                body: r.hasBody ? handle(r.body) : nil, author: r.hasAuthor ? r.author : nil,
                provenance: r.provenance.map(blobPageSource)))
        }
    }

    private static func invalidBlob(_ message: String) -> AppDaemonFailure {
        AppDaemonFailure(code: .invalidRequest, message: message)
    }

    private static func blobRole(_ role: AppDaemonSourceRole) throws -> DaemonSourceRole {
        switch role {
        case .primary: return .primary
        case .media: return .media
        case .unspecified, .UNRECOGNIZED: throw invalidBlob("Invalid source role.")
        }
    }

    private static func blobOrigin(_ origin: AppDaemonSourceMarkdownOrigin) throws -> DaemonSourceMarkdownOrigin {
        switch origin {
        case .extraction: return .extraction
        case .user: return .user
        case .revert: return .revert
        case .source: return .source
        case .transcript: return .transcript
        case .unspecified, .UNRECOGNIZED: throw invalidBlob("Invalid Markdown origin.")
        }
    }

    private static func blobHints(_ hints: AppDaemonContentTypeDetectionHints) throws -> DaemonContentTypeDetectionHints {
        let declared: DaemonDeclaredMIME?
        if hints.hasDeclaredMime {
            let mime = hints.declaredMime
            let origin: DaemonDeclaredMIMEOrigin
            switch mime.origin {
            case .httpResponse: origin = .httpResponse
            case .sourceMetadata:
                // Schema gap: the wire enum collapses the DTO's localUTI and
                // trustedGenerated origins into one value and cannot be
                // inverted without guessing. Reject until the schema carries
                // the distinction (plans/app-daemon-wire-contract.md parity).
                throw invalidBlob(
                    "declared MIME origin lost the localUTI/trustedGenerated "
                        + "distinction on the wire; narrow the request or fix "
                        + "the schema")
            case .unspecified, .UNRECOGNIZED: throw invalidBlob("Invalid declared MIME origin.")
            }
            declared = DaemonDeclaredMIME(value: mime.value, origin: origin)
        } else {
            declared = nil
        }
        return DaemonContentTypeDetectionHints(
            declaredMIME: declared, filenameExtension: hints.hasFilenameExtension ? hints.filenameExtension : nil,
            utiMIME: hints.hasUtiMime ? hints.utiMime : nil)
    }

    private static func blobProvenance(_ p: AppDaemonSourceProvenance) -> DaemonSourceProvenance {
        DaemonSourceProvenance(
            agentName: p.agentName, agentKind: p.agentKind, agentVersion: p.hasAgentVersion ? p.agentVersion : nil,
            activityKind: p.activityKind, plan: p.hasPlan ? p.plan : nil,
            externalRef: p.hasExternalRef ? p.externalRef : nil,
            externalIdentity: p.hasExternalIdentity ? p.externalIdentity : nil)
    }

    private static func blobPackage(_ p: AppDaemonExtractorPackageProducer) -> DaemonExtractorPackageProducer {
        let m = p.reportedMetadata
        return DaemonExtractorPackageProducer(
            packageID: p.packageID, version: p.version, digestHex: p.digest,
            registrationID: p.registrationID, protocolRevision: String(p.protocolRevision),
            reportedMetadata: DaemonExtractorReportedMetadata(
                toolName: m.hasToolName ? m.toolName : nil, toolVersion: m.hasToolVersion ? m.toolVersion : nil,
                modelName: m.hasModelName ? m.modelName : nil, modelVersion: m.hasModelVersion ? m.modelVersion : nil,
                language: m.hasLanguage ? m.language : nil,
                transcriptGenerated: m.hasTranscriptGenerated ? m.transcriptGenerated : nil))
    }

    private static func blobSpeech(_ p: AppDaemonExtractionHostSpeechProducer) -> DaemonExtractionHostSpeechProducer {
        DaemonExtractionHostSpeechProducer(engine: p.engine, localeID: p.localeID, acquisitionFetcher: p.acquisitionFetcher.packageID)
    }

    private static func blobProducer(_ p: AppDaemonExtractionProducer) throws -> DaemonExtractionProducer {
        switch p.kind {
        case .backend:
            guard p.hasBackend else { throw invalidBlob("Extraction backend is required.") }
            return .backend(rawBackend: p.backend)
        case .tool:
            guard p.hasTool else { throw invalidBlob("Extraction tool is required.") }
            return .tool(rawTool: p.tool)
        case .legacy: return .legacy(rawTechnique: p.hasRawTechnique ? p.rawTechnique : nil)
        case .installedPackage:
            guard p.hasInstalledPackage else { throw invalidBlob("Extractor package is required.") }
            return .installedPackage(blobPackage(p.installedPackage))
        case .hostSpeech:
            guard p.hasHostSpeech else { throw invalidBlob("Host speech producer is required.") }
            return .hostSpeech(blobSpeech(p.hostSpeech))
        case .unspecified, .UNRECOGNIZED: throw invalidBlob("Invalid extraction producer kind.")
        }
    }

    static func blobPageSource(_ p: AppDaemonPageVersionSourceInput) throws -> DaemonPageVersionSourceInput {
        let role: DaemonPageVersionSourceRole
        switch p.role {
        case .primary: role = .primary
        case .supporting: role = .supporting
        case .unspecified, .UNRECOGNIZED: throw invalidBlob("Invalid page source role.")
        }
        return DaemonPageVersionSourceInput(sourceID: p.sourceID.value, role: role)
    }

    private static func blobTurnState(_ state: AppDaemonChatTurnPersistenceState) throws -> DaemonChatTurnPersistenceState {
        switch state {
        case .queued: return .queued
        case .claimed: return .claimed
        case .providerSubmitted: return .providerSubmitted
        case .completed: return .completed
        case .cancelled: return .cancelled
        case .failed: return .failed
        case .unspecified, .UNRECOGNIZED: throw invalidBlob("Invalid chat turn state.")
        }
    }

    private static func blobUsage(_ u: AppDaemonChatTurnUsageValues) throws -> DaemonChatTurnUsageValues {
        let cost: Decimal?
        if u.hasCost {
            guard u.cost.isFinite, let value = Decimal(string: String(u.cost), locale: Locale(identifier: "en_US_POSIX")) else {
                throw invalidBlob("Chat turn cost cannot be represented as a decimal.")
            }
            cost = value
        } else {
            cost = nil
        }
        return DaemonChatTurnUsageValues(
            inputTokens: u.hasInputTokens ? Int(u.inputTokens) : nil,
            outputTokens: u.hasOutputTokens ? Int(u.outputTokens) : nil,
            thoughtTokens: u.hasThoughtTokens ? Int(u.thoughtTokens) : nil,
            cacheReadTokens: u.hasCacheReadTokens ? Int(u.cacheReadTokens) : nil,
            cacheWriteTokens: u.hasCacheWriteTokens ? Int(u.cacheWriteTokens) : nil,
            cost: cost, currency: u.hasCurrency ? u.currency : nil)
    }
}
#endif
