#if os(macOS)
import CryptoKit
import Foundation
import WikiDaemonContract
import WikiDaemonGRPC
import WikiDaemonGRPCContract

extension GRPCStoreTransport {
    private static var blobFailure: AppDaemonFailure {
        .init(code: .storeUnexpected, message: "Invalid StoreBlob reply")
    }

    /// The write arm with the caller's stamp set on its operation message.
    /// Each blob write message carries its own stamp field. A blob read has
    /// no stamp field, so a stamp on a read is a client bug and fails here.
    private static func stampedBlobArm(
        _ arm: AppDaemonStoreBlobRequest.OneOf_Operation, stamp: AppDaemonMutationStamp
    ) throws -> AppDaemonStoreBlobRequest.OneOf_Operation {
        switch arm {
        case .addSnapshotImage(var request):
            request.stamp = stamp
            return .addSnapshotImage(request)
        case .addSource(var request):
            request.stamp = stamp
            return .addSource(request)
        case .appendChatMessages(var request):
            request.stamp = stamp
            return .appendChatMessages(request)
        case .appendChatTranscriptItems(var request):
            request.stamp = stamp
            return .appendChatTranscriptItems(request)
        case .appendContentVersion(var request):
            request.stamp = stamp
            return .appendContentVersion(request)
        case .appendDerivedMarkdown(var request):
            request.stamp = stamp
            return .appendDerivedMarkdown(request)
        case .appendFetchMarkdown(var request):
            request.stamp = stamp
            return .appendFetchMarkdown(request)
        case .appendHostSpeechTranscript(var request):
            request.stamp = stamp
            return .appendHostSpeechTranscript(request)
        case .appendInstalledPackageMarkdown(var request):
            request.stamp = stamp
            return .appendInstalledPackageMarkdown(request)
        case .appendPageVersion(var request):
            request.stamp = stamp
            return .appendPageVersion(request)
        case .appendProcessedMarkdown(var request):
            request.stamp = stamp
            return .appendProcessedMarkdown(request)
        case .dedupProcessedMarkdown(var request):
            request.stamp = stamp
            return .dedupProcessedMarkdown(request)
        case .appendUserProcessedMarkdown(var request):
            request.stamp = stamp
            return .appendUserProcessedMarkdown(request)
        case .attachAcquiredBytes(var request):
            request.stamp = stamp
            return .attachAcquiredBytes(request)
        case .checkpointStreamingMessage(var request):
            request.stamp = stamp
            return .checkpointStreamingMessage(request)
        case .claimNextPersistedChatTurn(var request):
            request.stamp = stamp
            return .claimNextPersistedChatTurn(request)
        case .createPage(var request):
            request.stamp = stamp
            return .createPage(request)
        case .enqueuePersistedChatTurn(var request):
            request.stamp = stamp
            return .enqueuePersistedChatTurn(request)
        case .finishPersistedChatTurn(var request):
            request.stamp = stamp
            return .finishPersistedChatTurn(request)
        case .recordMarkdownExtraction(var request):
            request.stamp = stamp
            return .recordMarkdownExtraction(request)
        case .saveWikiStrategy(var request):
            request.stamp = stamp
            return .saveWikiStrategy(request)
        case .setWorkspaceIndexBody(var request):
            request.stamp = stamp
            return .setWorkspaceIndexBody(request)
        case .storeChatChunks(var request):
            request.stamp = stamp
            return .storeChatChunks(request)
        case .storePageChunks(var request):
            request.stamp = stamp
            return .storePageChunks(request)
        case .storeSourceChunks(var request):
            request.stamp = stamp
            return .storeSourceChunks(request)
        case .updatePage(var request):
            request.stamp = stamp
            return .updatePage(request)
        case .updateWikiIndex(var request):
            request.stamp = stamp
            return .updateWikiIndex(request)
        case .workspaceWritePage(var request):
            request.stamp = stamp
            return .workspaceWritePage(request)
        case .getWikiIndex, .getWikiStrategy, .missingChatEmbeddingWork, .missingPageEmbeddingWork,
             .missingSourceEmbeddingWork, .pageVersionBody, .processedMarkdownHead,
             .processedMarkdownVersion, .sourceContent, .workspacePageBody:
            throw AppDaemonFailure(code: .invalidRequest, message: "Blob reads cannot carry a mutation stamp")
        }
    }

    static func sendBlob(_ session: AppDaemonSessionClient, operation: DaemonStoreOperation,
                         store: DaemonStoreRequest) async throws -> Data {
        let wikiID = store.wikiID
        let payload = store.payload
        // A write sends the caller's stamp. A request without a stamp is sent
        // unstamped, and the daemon rejects an unstamped write.
        let wireStamp = try store.stamp.map(Self.mutationWireStamp(for:))
        func decode<T: Decodable>(_ type: T.Type) throws -> T {
            do { return try JSONDecoder().decode(type, from: payload ?? Data("{}".utf8)) }
            catch { throw AppDaemonFailure(code: .invalidRequest, message: "Invalid request for \(operation.rawValue)") }
        }
        func call(_ arm: AppDaemonStoreBlobRequest.OneOf_Operation) async throws -> AppDaemonStoreBlobReply.OneOf_Operation {
            let requestArm = try wireStamp.map { try stampedBlobArm(arm, stamp: $0) } ?? arm
            let reply = try await session.storeBlob(.with { $0.wikiID.value = wikiID; $0.operation = requestArm })
            guard reply.hasWikiID, reply.wikiID.value == wikiID, let result = reply.operation else { throw blobFailure }
            return result
        }
        func encode<T: Encodable>(_ result: T) throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(result)
        }
        func read(_ ref: AppDaemonPayloadHandleRef, count: Int64? = nil) async throws -> DaemonPayloadHandle {
            try await storeReadHandle(session, id: ref.id, expectedCount: count)
        }
        switch operation {
        case .addSnapshotImage:
            let d = try decode(DaemonAddSnapshotImageRequest.self)
            let data = try blobReference(d.data)
            let hints = try blobHints(d.detectionHints)
            guard case .addSnapshotImage(let r) = try await call(.addSnapshotImage(.with {
                $0.filename = d.filename; $0.data = data; $0.detectionHints = hints
                $0.originalPath = d.originalPath; $0.sourceURL = d.sourceURL; $0.activityID.value = d.activityID
                $0.role = d.role == .primary ? .primary : .media
            })), r.hasSource else { throw blobFailure }
            return try encode(DaemonAddSnapshotImageReply(source: storeSourceSummary(r.source), outcome: blobOutcome(r.outcome), event: blobEvent(r.hasEvent ? r.event : nil)))
        case .addSource:
            let d = try decode(DaemonAddSourceRequest.self)
            let data = try blobReference(d.data)
            let hints = try blobHints(d.detectionHints)
            guard case .addSource(let r) = try await call(.addSource(.with {
                $0.filename = d.filename; $0.data = data; $0.detectionHints = hints
                if let m = d.ingestMetadata { $0.ingestMetadata = .with {
                    if let v = m.externalItemID { $0.externalItemID = v }
                    if let v = m.externalItemTitle { $0.externalItemTitle = v }
                } }
                if let v = d.provenance { $0.provenance = blobProvenance(v) }
                $0.role = d.role == .primary ? .primary : .media
                if let v = d.originalPath { $0.originalPath = v }
                if let v = d.activityID { $0.activityID.value = v }
                if let v = d.resolvedDisplayName { $0.resolvedDisplayName = v }
            })), r.hasSource else { throw blobFailure }
            return try encode(DaemonAddSourceReply(source: storeSourceSummary(r.source), outcome: blobOutcome(r.outcome), event: blobEvent(r.hasEvent ? r.event : nil)))
        case .appendChatMessages:
            let d = try decode(DaemonAppendChatMessagesRequest.self)
            let events = try blobReference(d.events)
            let count: Int64 = try blobCount(d.eventCount)
            guard case .appendChatMessages(let r) = try await call(.appendChatMessages(.with {
                $0.chatID.value = d.chatID; $0.events = events; $0.eventCount = count
            })) else { throw blobFailure }
            return try encode(DaemonAppendChatMessagesReply(messages: r.messages.map { try storeChatMessage($0) }, outcome: blobOutcome(r.outcome), event: blobEvent(r.hasEvent ? r.event : nil)))
        case .appendChatTranscriptItems:
            let d = try decode(DaemonAppendChatTranscriptItemsRequest.self)
            let items = try blobReference(d.items)
            let count: Int64 = try blobCount(d.itemCount)
            guard case .appendChatTranscriptItems(let r) = try await call(.appendChatTranscriptItems(.with {
                $0.chatID.value = d.chatID; $0.items = items; $0.itemCount = count
            })) else { throw blobFailure }
            return try encode(DaemonAppendChatTranscriptItemsReply(items: r.items.map(blobTranscriptItem), outcome: blobOutcome(r.outcome), event: blobEvent(r.hasEvent ? r.event : nil)))
        case .appendContentVersion:
            let d = try decode(DaemonAppendContentVersionRequest.self)
            let data = try blobReference(d.data)
            let hints = try blobHints(d.detectionHints)
            guard case .appendContentVersion(let r) = try await call(.appendContentVersion(.with {
                $0.sourceID.value = d.sourceID; $0.data = data; $0.detectionHints = hints
                if let v = d.provenance { $0.provenance = blobProvenance(v) }
            })), r.hasVersion else { throw blobFailure }
            return try encode(DaemonAppendContentVersionReply(version: blobSourceVersion(r.version), outcome: blobOutcome(r.outcome), event: blobEvent(r.hasEvent ? r.event : nil)))
        case .appendDerivedMarkdown:
            let d = try decode(DaemonAppendDerivedMarkdownRequest.self)
            let content = try blobReference(d.content)
            let producer = try d.producer.map(blobProducer)
            guard case .appendDerivedMarkdown(let r) = try await call(.appendDerivedMarkdown(.with {
                $0.sourceID.value = d.sourceID; $0.content = content; $0.origin = blobOrigin(d.origin)
                if let producer { $0.producer = producer }
                if let v = d.providerID { $0.providerID.value = v }
                if let v = d.modelID { $0.modelID.value = v }
                if let v = d.toolVersion { $0.toolVersion = v }
                if let v = d.sourceVersionID { $0.sourceVersionID.value = v }
                if let v = d.note { $0.note = v }
            })), r.hasVersion else { throw blobFailure }
            return try encode(DaemonAppendDerivedMarkdownReply(version: storeMarkdownHeader(r.version), outcome: blobOutcome(r.outcome), event: blobEvent(r.hasEvent ? r.event : nil)))
        case .appendFetchMarkdown:
            let d = try decode(DaemonAppendFetchMarkdownRequest.self)
            let content = try blobReference(d.content)
            let package = try blobPackage(d.package)
            guard case .appendFetchMarkdown(let r) = try await call(.appendFetchMarkdown(.with {
                $0.sourceID.value = d.sourceID; $0.content = content; $0.package = package
                if let v = d.externalItemKey { $0.externalItemKey = v }
                if let v = d.externalItemTitle { $0.externalItemTitle = v }
                $0.sourceVersionID.value = d.sourceVersionID
            })), r.hasVersion else { throw blobFailure }
            return try encode(DaemonAppendFetchMarkdownReply(version: storeMarkdownHeader(r.version), outcome: blobOutcome(r.outcome), event: blobEvent(r.hasEvent ? r.event : nil)))
        case .appendHostSpeechTranscript:
            let d = try decode(DaemonAppendHostSpeechTranscriptRequest.self)
            let content = try blobReference(d.content)
            guard case .appendHostSpeechTranscript(let r) = try await call(.appendHostSpeechTranscript(.with {
                $0.sourceID.value = d.sourceID; $0.content = content; $0.producer = blobSpeech(d.producer)
                $0.sourceVersionID.value = d.sourceVersionID
            })), r.hasVersion else { throw blobFailure }
            return try encode(DaemonAppendHostSpeechTranscriptReply(version: storeMarkdownHeader(r.version), outcome: blobOutcome(r.outcome), event: blobEvent(r.hasEvent ? r.event : nil)))
        case .appendInstalledPackageMarkdown:
            let d = try decode(DaemonAppendInstalledPackageMarkdownRequest.self)
            let content = try blobReference(d.content)
            let package = try blobPackage(d.package)
            guard case .appendInstalledPackageMarkdown(let r) = try await call(.appendInstalledPackageMarkdown(.with {
                $0.sourceID.value = d.sourceID; $0.content = content; $0.package = package; $0.origin = blobOrigin(d.origin)
                if let v = d.toolVersion { $0.toolVersion = v }
                if let v = d.sourceVersionID { $0.sourceVersionID.value = v }
                if let v = d.note { $0.note = v }
            })), r.hasVersion else { throw blobFailure }
            return try encode(DaemonAppendInstalledPackageMarkdownReply(version: storeMarkdownHeader(r.version), outcome: blobOutcome(r.outcome), event: blobEvent(r.hasEvent ? r.event : nil)))
        case .appendPageVersion:
            let d = try decode(DaemonAppendPageVersionRequest.self)
            let body = try d.body.map(blobReference)
            let provenance = try d.provenance.map(blobPageSource)
            guard case .appendPageVersion(let r) = try await call(.appendPageVersion(.with {
                $0.pageID.value = d.pageID; $0.title = d.title; $0.provenance = provenance
                if let body { $0.body = body }
                if let v = d.expectedHeadVersionID { $0.expectedHeadVersionID.value = v }
                if let v = d.lastEditedBy { $0.lastEditedBy = v }
            })), r.hasVersionID else { throw blobFailure }
            return try encode(DaemonAppendPageVersionReply(versionID: r.versionID.value, outcome: blobOutcome(r.outcome), event: blobEvent(r.hasEvent ? r.event : nil)))
        case .appendProcessedMarkdown:
            let d = try decode(DaemonAppendProcessedMarkdownRequest.self)
            let content = try blobReference(d.content)
            guard case .appendProcessedMarkdown(let r) = try await call(.appendProcessedMarkdown(.with {
                $0.sourceID.value = d.sourceID; $0.content = content; $0.origin = blobOrigin(d.origin)
                if let v = d.note { $0.note = v }
                if let v = d.technique { $0.technique = v }
            })), r.hasVersion else { throw blobFailure }
            return try encode(DaemonAppendProcessedMarkdownReply(version: storeMarkdownHeader(r.version), outcome: blobOutcome(r.outcome), event: blobEvent(r.hasEvent ? r.event : nil)))
        case .dedupProcessedMarkdown:
            let request = try decode(DaemonDedupProcessedMarkdownRequest.self)
            guard case .dedupProcessedMarkdown(let reply) = try await call(.dedupProcessedMarkdown(.with {
                $0.sourceID = request.sourceID
                $0.dryRun = request.dryRun
            })) else { throw blobFailure }
            return try encode(DaemonDedupProcessedMarkdownReply(
                beforeVersionCount: reply.beforeVersionCount, afterVersionCount: reply.afterVersionCount,
                collapsedCount: reply.collapsedCount, keptHeadVersionID: reply.keptHeadVersionID,
                runs: reply.runs.map { .init(keptVersionID: $0.keptVersionID, droppedVersionIDs: $0.droppedVersionIds) },
                outcome: blobOutcome(reply.outcome)))
        case .appendUserProcessedMarkdown:
            let d = try decode(DaemonAppendUserProcessedMarkdownRequest.self)
            let content = try blobReference(d.content)
            guard case .appendUserProcessedMarkdown(let r) = try await call(.appendUserProcessedMarkdown(.with {
                $0.sourceID.value = d.sourceID; $0.content = content; $0.expectedHead.value = d.expectedHead
            })), r.hasVersion else { throw blobFailure }
            return try encode(DaemonAppendUserProcessedMarkdownReply(version: storeMarkdownHeader(r.version), outcome: blobOutcome(r.outcome), event: blobEvent(r.hasEvent ? r.event : nil)))
        case .attachAcquiredBytes:
            let d = try decode(DaemonAttachAcquiredBytesRequest.self)
            let bytes = try blobReference(d.bytes)
            let producer = try d.producer.map(blobPackage)
            guard case .attachAcquiredBytes(let r) = try await call(.attachAcquiredBytes(.with {
                $0.sourceID.value = d.sourceID; $0.bytes = bytes; $0.mimeType = d.mimeType
                if let v = d.originalFilename { $0.originalFilename = v }
                if let v = d.externalItemKey { $0.externalItemKey = v }
                if let v = d.externalItemTitle { $0.externalItemTitle = v }
                if let producer { $0.producer = producer }
            })), r.hasVersion else { throw blobFailure }
            return try encode(DaemonAttachAcquiredBytesReply(version: blobSourceVersion(r.version), outcome: blobOutcome(r.outcome), event: blobEvent(r.hasEvent ? r.event : nil)))
        case .checkpointStreamingMessage:
            let d = try decode(DaemonCheckpointStreamingMessageRequest.self)
            let event = try blobReference(d.event)
            guard case .checkpointStreamingMessage(let r) = try await call(.checkpointStreamingMessage(.with {
                $0.chatID.value = d.chatID; $0.handle = d.handle; $0.event = event; $0.isDraft = d.isDraft
            })) else { throw blobFailure }
            return try encode(DaemonCheckpointStreamingMessageReply(outcome: blobOutcome(r.outcome), event: blobEvent(r.hasEvent ? r.event : nil)))
        case .claimNextPersistedChatTurn:
            let d = try decode(DaemonClaimNextPersistedChatTurnRequest.self)
            guard case .claimNextPersistedChatTurn(let r) = try await call(.claimNextPersistedChatTurn(.with {
                $0.chatID.value = d.chatID; $0.claimID.value = d.claimID; $0.claimedAt = .init(date: d.claimedAt)
                if let v = d.providerID { $0.providerID.value = v }
                if let v = d.modelID { $0.modelID.value = v }
            })) else { throw blobFailure }
            return try encode(DaemonClaimNextPersistedChatTurnReply(turn: r.hasTurn ? storePersistedTurn(r.turn) : nil, outcome: blobOutcome(r.outcome), event: blobEvent(r.hasEvent ? r.event : nil)))
        case .createPage:
            let d = try decode(DaemonCreatePageRequest.self)
            let body = try d.body.map(blobReference)
            let provenance = try d.provenance.map(blobPageSource)
            guard case .createPage(let r) = try await call(.createPage(.with {
                $0.title = d.title; $0.provenance = provenance
                if let body { $0.body = body }
                if let v = d.createdBy { $0.createdBy = v }
            })), r.hasPage, r.hasBody else { throw blobFailure }
            let handle = try await read(r.body, count: r.bodyByteCount)
            let p = r.page
            guard p.hasID, p.hasCreatedAt, p.hasUpdatedAt else { throw blobFailure }
            return try encode(DaemonCreatePageReply(page: .init(id: p.id.value, title: p.title, slug: p.slug,
                createdAt: p.createdAt.date, updatedAt: p.updatedAt.date, version: Int(p.version),
                createdBy: p.hasCreatedBy ? p.createdBy : nil, lastEditedBy: p.hasLastEditedBy ? p.lastEditedBy : nil),
                body: handle, bodyByteCount: handle.declaredByteCount, outcome: blobOutcome(r.outcome), event: blobEvent(r.hasEvent ? r.event : nil)))
        case .enqueuePersistedChatTurn:
            let d = try decode(DaemonEnqueuePersistedChatTurnRequest.self)
            guard case .enqueuePersistedChatTurn(let r) = try await call(.enqueuePersistedChatTurn(.with {
                $0.chatID.value = d.chatID; $0.submission = blobSubmission(d.submission)
            })), r.hasTurn else { throw blobFailure }
            return try encode(DaemonEnqueuePersistedChatTurnReply(turn: storePersistedTurn(r.turn), outcome: blobOutcome(r.outcome), event: blobEvent(r.hasEvent ? r.event : nil)))
        case .finishPersistedChatTurn:
            let d = try decode(DaemonFinishPersistedChatTurnRequest.self)
            let usage = try d.usage.map(blobUsage)
            guard case .finishPersistedChatTurn(let r) = try await call(.finishPersistedChatTurn(.with {
                $0.chatID.value = d.chatID; $0.turnID.value = d.turnID; $0.claimID.value = d.claimID
                $0.state = blobTurnState(d.state)
                if let v = d.terminalMessage { $0.terminalMessage = v }
                if let v = d.finishedAt { $0.finishedAt = .init(date: v) }
                if let usage { $0.usage = usage }
            })), r.hasTurn else { throw blobFailure }
            return try encode(DaemonFinishPersistedChatTurnReply(turn: storePersistedTurn(r.turn), outcome: blobOutcome(r.outcome), event: blobEvent(r.hasEvent ? r.event : nil)))
        case .getWikiIndex:
            guard case .getWikiIndex(let r) = try await call(.getWikiIndex(.init())), r.hasBody else { throw blobFailure }
            let body = try await read(r.body, count: r.bodyByteCount)
            // The current daemon omits index metadata from the reply.
            guard r.hasMetadata else { throw AppDaemonFailure(code: .storeUnexpected, message: "Wiki index reply is missing metadata") }
            return try encode(DaemonGetWikiIndexReply(metadata: try blobIndexMetadata(r.metadata), body: body, bodyByteCount: body.declaredByteCount))
        case .getWikiStrategy:
            guard case .getWikiStrategy(let r) = try await call(.getWikiStrategy(.init())) else { throw blobFailure }
            guard !r.hasStrategy || r.strategy.hasStrategy else { throw blobFailure }
            return try encode(DaemonGetWikiStrategyReply(strategy: r.hasStrategy ? blobStrategy(r.strategy.strategy) : nil))
        case .missingChatEmbeddingWork:
            guard case .missingChatEmbeddingWork(let r) = try await call(.missingChatEmbeddingWork(.init())), r.hasWork else { throw blobFailure }
            let work = try await read(r.work)
            return try encode(DaemonMissingChatEmbeddingWorkReply(work: work, itemCount: blobReplyCount(r.itemCount)))
        case .missingPageEmbeddingWork:
            guard case .missingPageEmbeddingWork(let r) = try await call(.missingPageEmbeddingWork(.init())), r.hasWork else { throw blobFailure }
            let work = try await read(r.work)
            return try encode(DaemonMissingPageEmbeddingWorkReply(work: work, itemCount: blobReplyCount(r.itemCount)))
        case .missingSourceEmbeddingWork:
            guard case .missingSourceEmbeddingWork(let r) = try await call(.missingSourceEmbeddingWork(.init())), r.hasWork else { throw blobFailure }
            let work = try await read(r.work)
            return try encode(DaemonMissingSourceEmbeddingWorkReply(work: work, itemCount: blobReplyCount(r.itemCount)))
        case .pageVersionBody:
            let d = try decode(DaemonPageVersionBodyRequest.self)
            guard case .pageVersionBody(let r) = try await call(.pageVersionBody(.with { $0.versionID.value = d.versionID })) else { throw blobFailure }
            let body = r.hasBody ? try await read(r.body, count: r.bodyByteCount) : nil
            return try encode(DaemonPageVersionBodyReply(body: body, bodyByteCount: blobReplyCount(r.bodyByteCount)))
        case .processedMarkdownHead:
            let d = try decode(DaemonProcessedMarkdownHeadRequest.self)
            guard case .processedMarkdownHead(let r) = try await call(.processedMarkdownHead(.with { $0.sourceID.value = d.sourceID })) else { throw blobFailure }
            let content = r.hasContent ? try await read(r.content, count: r.contentByteCount) : nil
            return try encode(DaemonProcessedMarkdownHeadReply(version: r.hasVersion ? storeMarkdownHeader(r.version) : nil, content: content, contentByteCount: blobReplyCount(r.contentByteCount)))
        case .processedMarkdownVersion:
            let d = try decode(DaemonProcessedMarkdownVersionRequest.self)
            guard case .processedMarkdownVersion(let r) = try await call(.processedMarkdownVersion(.with { $0.versionID.value = d.versionID })) else { throw blobFailure }
            let content = r.hasContent ? try await read(r.content, count: r.contentByteCount) : nil
            return try encode(DaemonProcessedMarkdownVersionReply(version: r.hasVersion ? storeMarkdownHeader(r.version) : nil, content: content, contentByteCount: blobReplyCount(r.contentByteCount)))
        case .recordMarkdownExtraction:
            let d = try decode(DaemonRecordMarkdownExtractionRequest.self)
            let content = try blobReference(d.content)
            let backend: AppDaemonRecordMarkdownExtractionRequest.Backend
            switch d.backend {
            case "local-pdf2md": backend = .localPdf2Md
            case "acp": backend = .acp
            case "anthropic": backend = .anthropic
            case "gemini": backend = .gemini
            case "docling-serve": backend = .doclingServe
            default: throw blobRequestFailure("Unknown extraction backend")
            }
            guard case .recordMarkdownExtraction(let r) = try await call(.recordMarkdownExtraction(.with {
                $0.sourceID.value = d.sourceID; $0.content = content; $0.backend = backend
                if let v = d.sourceVersionID { $0.sourceVersionID.value = v }
                if let v = d.note { $0.note = v }
                if let v = d.modelVersion { $0.modelVersion = v }
            })), r.hasVersion else { throw blobFailure }
            return try encode(DaemonRecordMarkdownExtractionReply(version: storeMarkdownHeader(r.version), outcome: blobOutcome(r.outcome), event: blobEvent(r.hasEvent ? r.event : nil)))
        case .saveWikiStrategy:
            let d = try decode(DaemonSaveWikiStrategyRequest.self)
            let instructions = try blobReference(d.instructions)
            guard case .saveWikiStrategy(let r) = try await call(.saveWikiStrategy(.with {
                $0.name = d.name; $0.instructions = instructions
                if let v = d.expectedRevision { $0.expectedRevision = v }
            })), r.hasResult else { throw blobFailure }
            let result: DaemonWikiStrategySaveOutcome
            switch r.result.kind {
            case .unchanged: result = .unchanged
            case .saved:
                guard r.result.hasRevision else { throw blobFailure }
                result = try .saved(revision: r.result.revision.rawValue, strategy: r.result.hasStrategy ? blobStrategy(r.result.strategy) : nil)
            default: throw blobFailure
            }
            return try encode(DaemonSaveWikiStrategyReply(result: result, outcome: blobOutcome(r.outcome), event: blobEvent(r.hasEvent ? r.event : nil)))
        case .setWorkspaceIndexBody:
            let d = try decode(DaemonSetWorkspaceIndexBodyRequest.self)
            let body = try blobReference(d.indexBody)
            guard case .setWorkspaceIndexBody(let r) = try await call(.setWorkspaceIndexBody(.with {
                $0.workspaceID.value = d.workspaceID; $0.indexBody = body; $0.indexBaseVersion = d.indexBaseVersion
            })) else { throw blobFailure }
            return try encode(DaemonSetWorkspaceIndexBodyReply(outcome: blobOutcome(r.outcome), event: blobEvent(r.hasEvent ? r.event : nil)))
        case .sourceContent:
            let d = try decode(DaemonSourceContentRequest.self)
            guard case .sourceContent(let r) = try await call(.sourceContent(.with {
                switch d {
                case .active(let id): $0.active.value = id
                case .version(let id): $0.version.value = id
                }
            })) else { throw blobFailure }
            let bytes = r.hasBytes ? try await read(r.bytes, count: r.byteCount) : nil
            return try encode(DaemonSourceContentReply(bytes: bytes, byteCount: blobReplyCount(r.byteCount)))
        case .storeChatChunks:
            let d = try decode(DaemonStoreChatChunksRequest.self)
            let chunks = try blobReference(d.chunks)
            let count: Int64 = try blobCount(d.chunkCount)
            guard case .storeChatChunks(let r) = try await call(.storeChatChunks(.with {
                $0.id.value = d.id; $0.chunks = chunks; $0.chunkCount = count
            })) else { throw blobFailure }
            return try encode(DaemonStoreChatChunksReply(outcome: blobOutcome(r.outcome)))
        case .storePageChunks:
            let d = try decode(DaemonStorePageChunksRequest.self)
            let chunks = try blobReference(d.chunks)
            let count: Int64 = try blobCount(d.chunkCount)
            guard case .storePageChunks(let r) = try await call(.storePageChunks(.with {
                $0.id.value = d.id; $0.chunks = chunks; $0.chunkCount = count
            })) else { throw blobFailure }
            return try encode(DaemonStorePageChunksReply(outcome: blobOutcome(r.outcome)))
        case .storeSourceChunks:
            let d = try decode(DaemonStoreSourceChunksRequest.self)
            let chunks = try blobReference(d.chunks)
            let count: Int64 = try blobCount(d.chunkCount)
            guard case .storeSourceChunks(let r) = try await call(.storeSourceChunks(.with {
                $0.id.value = d.id; $0.chunks = chunks; $0.chunkCount = count
            })) else { throw blobFailure }
            return try encode(DaemonStoreSourceChunksReply(outcome: blobOutcome(r.outcome)))
        case .updatePage:
            let d = try decode(DaemonUpdatePageRequest.self)
            let body = try d.body.map(blobReference)
            let provenance = try d.provenance.map(blobPageSource)
            guard case .updatePage(let r) = try await call(.updatePage(.with {
                $0.id.value = d.id; $0.title = d.title; $0.provenance = provenance
                if let body { $0.body = body }
                if let v = d.lastEditedBy { $0.lastEditedBy = v }
            })) else { throw blobFailure }
            return try encode(DaemonUpdatePageReply(outcome: blobOutcome(r.outcome), event: blobEvent(r.hasEvent ? r.event : nil)))
        case .updateWikiIndex:
            let d = try decode(DaemonUpdateWikiIndexRequest.self)
            let body = try blobReference(d.body)
            guard case .updateWikiIndex(let r) = try await call(.updateWikiIndex(.with { $0.body = body })) else { throw blobFailure }
            return try encode(DaemonUpdateWikiIndexReply(outcome: blobOutcome(r.outcome), event: blobEvent(r.hasEvent ? r.event : nil)))
        case .workspacePageBody:
            let d = try decode(DaemonWorkspacePageBodyRequest.self)
            guard case .workspacePageBody(let r) = try await call(.workspacePageBody(.with {
                $0.workspaceID.value = d.workspaceID; $0.pageID.value = d.pageID
            })) else { throw blobFailure }
            let body = r.hasBody ? try await read(r.body, count: r.bodyByteCount) : nil
            return try encode(DaemonWorkspacePageBodyReply(body: body, bodyByteCount: blobReplyCount(r.bodyByteCount)))
        case .workspaceWritePage:
            let d = try decode(DaemonWorkspaceWritePageRequest.self)
            let body = try d.body.map(blobReference)
            let provenance = try d.provenance.map(blobPageSource)
            guard case .workspaceWritePage(let r) = try await call(.workspaceWritePage(.with {
                $0.workspaceID.value = d.workspaceID; $0.pageID.value = d.pageID; $0.title = d.title; $0.provenance = provenance
                if let body { $0.body = body }
                if let v = d.author { $0.author = v }
            })) else { throw blobFailure }
            return try encode(DaemonWorkspaceWritePageReply(versionID: r.hasVersionID ? r.versionID.value : nil, outcome: blobOutcome(r.outcome), event: blobEvent(r.hasEvent ? r.event : nil)))
        default:
            throw blobRequestFailure("Not a StoreBlob operation: \(operation.rawValue)")
        }
    }

    private static func blobRequestFailure(_ message: String) -> AppDaemonFailure {
        .init(code: .invalidRequest, message: message)
    }

    private static func blobReference(_ handle: DaemonPayloadHandle) throws -> AppDaemonPayloadHandleRef {
        guard !handle.id.isEmpty else { throw blobRequestFailure("A staged payload ID is required") }
        // StoreBlob resolves each reference in this admitted session before invoking the executor.
        return .with { $0.id = Data(handle.id.utf8) }
    }

    private static func blobCount<T: FixedWidthInteger>(_ value: Int) throws -> T {
        guard value >= 0, let count = T(exactly: value) else { throw blobRequestFailure("Invalid StoreBlob count") }
        return count
    }

    private static func blobReplyCount(_ value: Int64) throws -> Int {
        guard value >= 0, let count = Int(exactly: value) else { throw blobFailure }
        return count
    }

    // The wire sends only an ID, not the digest required by the DTO. Read bounded
    // chunks in the same session and hash incrementally without buffering the payload.
    static func storeReadHandle(_ session: AppDaemonSessionClient, id: Data,
                                expectedCount: Int64?) async throws -> DaemonPayloadHandle {
        guard let name = String(data: id, encoding: .utf8), !name.isEmpty else { throw blobFailure }
        var hasher = SHA256()
        var index: UInt64 = 0
        var bytes = 0
        while true {
            let reply = try await session.readPayloadChunk(.with { $0.handle.id = id; $0.chunkIndex = index })
            guard let total = Int(exactly: reply.totalSize), total >= bytes,
                  reply.chunk.count <= total - bytes, index < reply.chunkCount,
                  reply.isFinal == (index == reply.chunkCount - 1),
                  expectedCount == nil || expectedCount == Int64(total) else { throw blobFailure }
            bytes += reply.chunk.count
            hasher.update(data: reply.chunk)
            if reply.isFinal {
                guard bytes == total else { throw blobFailure }
                return .init(id: name, declaredByteCount: bytes,
                    sha256Hex: hasher.finalize().map { String(format: "%02x", $0) }.joined())
            }
            guard !reply.chunk.isEmpty else { throw blobFailure }
            index += 1
        }
    }

    private static func blobHints(_ d: DaemonContentTypeDetectionHints) throws -> AppDaemonContentTypeDetectionHints {
        if let mime = d.declaredMIME, mime.origin != .httpResponse {
            throw blobRequestFailure("The wire cannot preserve this declared MIME origin")
        }
        return .with {
            if let mime = d.declaredMIME { $0.declaredMime.value = mime.value; $0.declaredMime.origin = .httpResponse }
            if let v = d.filenameExtension { $0.filenameExtension = v }
            if let v = d.utiMIME { $0.utiMime = v }
        }
    }

    private static func blobProvenance(_ d: DaemonSourceProvenance) -> AppDaemonSourceProvenance {
        .with {
            $0.agentName = d.agentName; $0.agentKind = d.agentKind; $0.activityKind = d.activityKind
            if let v = d.agentVersion { $0.agentVersion = v }
            if let v = d.plan { $0.plan = v }
            if let v = d.externalRef { $0.externalRef = v }
            if let v = d.externalIdentity { $0.externalIdentity = v }
        }
    }

    private static func blobOrigin(_ d: DaemonSourceMarkdownOrigin) -> AppDaemonSourceMarkdownOrigin {
        switch d {
        case .extraction: .extraction
        case .user: .user
        case .revert: .revert
        case .source: .source
        case .transcript: .transcript
        }
    }

    private static func blobSpeech(_ d: DaemonExtractionHostSpeechProducer) -> AppDaemonExtractionHostSpeechProducer {
        .with { $0.engine = d.engine; $0.localeID = d.localeID; $0.acquisitionFetcher.packageID = d.acquisitionFetcher }
    }

    private static func blobPackage(_ d: DaemonExtractorPackageProducer) throws -> AppDaemonExtractorPackageProducer {
        guard let revision = Int32(d.protocolRevision), String(revision) == d.protocolRevision else {
            throw blobRequestFailure("Invalid extractor protocol revision")
        }
        return .with {
            $0.packageID = d.packageID; $0.version = d.version; $0.digest = d.digestHex
            $0.registrationID = d.registrationID; $0.protocolRevision = revision
            $0.reportedMetadata = .with {
                if let v = d.reportedMetadata.toolName { $0.toolName = v }
                if let v = d.reportedMetadata.toolVersion { $0.toolVersion = v }
                if let v = d.reportedMetadata.modelName { $0.modelName = v }
                if let v = d.reportedMetadata.modelVersion { $0.modelVersion = v }
                if let v = d.reportedMetadata.language { $0.language = v }
                if let v = d.reportedMetadata.transcriptGenerated { $0.transcriptGenerated = v }
            }
        }
    }

    private static func blobProducer(_ d: DaemonExtractionProducer) throws -> AppDaemonExtractionProducer {
        try .with {
            switch d {
            case .backend(let v): $0.kind = .backend; $0.backend = v
            case .tool(let v): $0.kind = .tool; $0.tool = v
            case .legacy(let v): $0.kind = .legacy; if let v { $0.rawTechnique = v }
            case .installedPackage(let v): $0.kind = .installedPackage; $0.installedPackage = try blobPackage(v)
            case .hostSpeech(let v): $0.kind = .hostSpeech; $0.hostSpeech = blobSpeech(v)
            }
        }
    }

    static func blobPageSource(_ d: DaemonPageVersionSourceInput) throws -> AppDaemonPageVersionSourceInput {
        try .with {
            $0.sourceID.value = d.sourceID
            switch d.role {
            case .primary: $0.role = .primary
            case .supporting: $0.role = .supporting
            case .quoted: throw blobRequestFailure("The wire does not support quoted source roles")
            }
        }
    }

    private static func blobTurnState(_ d: DaemonChatTurnPersistenceState) -> AppDaemonChatTurnPersistenceState {
        switch d {
        case .queued: .queued
        case .claimed: .claimed
        case .providerSubmitted: .providerSubmitted
        case .completed: .completed
        case .cancelled: .cancelled
        case .failed: .failed
        }
    }

    private static func blobUsage(_ d: DaemonChatTurnUsageValues) throws -> AppDaemonChatTurnUsageValues {
        try .with {
            if let v = d.inputTokens { $0.inputTokens = try blobCount(v) }
            if let v = d.outputTokens { $0.outputTokens = try blobCount(v) }
            if let v = d.thoughtTokens { $0.thoughtTokens = try blobCount(v) }
            if let v = d.cacheReadTokens { $0.cacheReadTokens = try blobCount(v) }
            if let v = d.cacheWriteTokens { $0.cacheWriteTokens = try blobCount(v) }
            if let v = d.cost {
                let n = NSDecimalNumber(decimal: v)
                guard n.doubleValue.isFinite else { throw blobRequestFailure("Invalid turn cost") }
                $0.cost = n.doubleValue; $0.costDecimal = n.stringValue
            }
            if let v = d.currency { $0.currency = v }
        }
    }

    private static func blobSubmission(_ d: DaemonChatTurnSubmission) -> AppDaemonStoreChatTurnSubmission {
        .with {
            $0.commandID.value = d.commandID; $0.turnID.value = d.turnID; $0.userText = d.userText
            $0.submittedAt = .init(date: d.submittedAt)
            $0.contextReferences = d.contextReferences.map { reference in .with {
                switch reference {
                case .page(let id): $0.page.value = id
                case .source(let id): $0.source.value = id
                case .chat(let id): $0.chat.value = id
                }
            } }
        }
    }

    static func blobEvent(_ r: AppDaemonResourceChangeEvent?) throws -> DaemonResourceChangeEvent? {
        guard let r else { return nil }
        let kind: String?
        switch r.kind {
        case .unspecified: kind = nil
        case .page: kind = "page"
        case .source: kind = "source"
        case .systemPrompt: kind = "systemPrompt"
        case .wikiIndex: kind = "wikiIndex"
        case .log: kind = "log"
        case .bookmark: kind = "bookmark"
        case .chat: kind = "chat"
        case .strategy: kind = "strategy"
        default: throw blobFailure
        }
        let change: String
        switch r.change {
        case .created: change = "created"
        case .updated: change = "updated"
        case .deleted: change = "deleted"
        default: throw blobFailure
        }
        return .init(kind: kind, id: r.id, change: change, seq: r.seq)
    }

    private static func blobSourceVersion(_ r: AppDaemonSourceVersion) throws -> DaemonSourceVersion {
        guard r.hasSourceID, r.hasFetchedAt else { throw blobFailure }
        return .init(id: r.id, sourceID: r.sourceID.value, parentID: r.hasParentID ? r.parentID : nil,
            blobHash: r.hasBlobHash ? r.blobHash : nil, mimeType: r.hasMimeType ? r.mimeType : nil,
            activityID: r.hasActivityID ? r.activityID : nil, externalIdentity: r.hasExternalIdentity ? r.externalIdentity : nil,
            fetchedAt: r.fetchedAt.date)
    }

    private static func blobStrategy(_ r: AppDaemonWikiStrategy) throws -> DaemonStrategySnapshot {
        guard r.hasRevision, r.hasUpdatedAt else { throw blobFailure }
        return .init(name: r.name, instructions: r.instructions, revision: r.revision.rawValue, updatedAt: r.updatedAt.date)
    }

    static func storeChatMessage(_ r: AppDaemonChatMessage) throws -> DaemonChatMessage {
        guard r.hasID, r.hasChatID, r.hasCreatedAt else { throw blobFailure }
        let event: DaemonAgentEvent
        switch r.event.event {
        case .userText(let v): event = .userText(text: v)
        case .systemInitModel(let v): event = .systemInit(model: v)
        case .assistantText(let v): event = .assistantText(text: v)
        case .thinking(let v): event = .thinking(text: v)
        case .thinkingDelta(let v): event = .thinkingDelta(text: v)
        case .assistantTextDelta(let v): event = .assistantTextDelta(text: v)
        case .toolUse(let v): event = .toolUse(name: v.name, inputSummary: v.inputSummary)
        case .toolResult(let v): event = .toolResult(isError: v.isError, summary: v.hasSummary ? v.summary : nil)
        case .subagent(let v): event = .subagent(subagentType: v.subagentType, description: v.description_p, isCompletion: v.isCompletion)
        case .result(let v): event = .result(isError: v.isError, text: v.text)
        case .messageStop(true): event = .messageStop
        case .raw(let v): event = .raw(line: v)
        // The Blob mapper sends only a debug description of the failure reason.
        case .turnFailed, .messageStop(false), nil:
            throw AppDaemonFailure(code: .storeUnexpected, message: "Chat message reply does not contain a round-trippable event")
        }
        return .init(id: r.id.value, chatID: r.chatID.value, seq: Int(r.seq), event: event,
            createdAt: r.createdAt.date, isDraft: r.isDraft)
    }

    static func storePersistedTurn(_ r: AppDaemonPersistedChatTurn) throws -> DaemonPersistedChatTurn {
        // Blob replies currently omit the submission, state, and usage. Do not
        // invent those fields for a mutation whose outcome may be committed.
        guard r.hasChatID, r.hasSubmission, r.hasUsage else {
            throw AppDaemonFailure(code: .storeUnexpected, message: "Persisted turn reply is missing required fields")
        }
        let state: DaemonChatTurnPersistenceState
        switch r.state {
        case .queued: state = .queued
        case .claimed: state = .claimed
        case .providerSubmitted: state = .providerSubmitted
        case .completed: state = .completed
        case .cancelled: state = .cancelled
        case .failed: state = .failed
        default: throw blobFailure
        }
        let s = r.submission
        guard s.hasCommandID, s.hasTurnID, s.hasSubmittedAt else { throw blobFailure }
        let references: [DaemonChatContextReference] = try s.contextReferences.map {
            switch $0.reference {
            case .page(let v): .page(id: v.value)
            case .source(let v): .source(id: v.value)
            case .chat(let v): .chat(id: v.value)
            case nil: throw blobFailure
            }
        }
        let u = r.usage
        let cost: Decimal?
        if u.hasCostDecimal {
            guard let value = Decimal(string: u.costDecimal, locale: Locale(identifier: "en_US_POSIX")), !value.isNaN else { throw blobFailure }
            cost = value
        } else if u.hasCost {
            guard u.cost.isFinite, let value = Decimal(string: String(u.cost), locale: Locale(identifier: "en_US_POSIX")) else { throw blobFailure }
            cost = value
        } else { cost = nil }
        return .init(chatID: r.chatID.value, ordinal: Int(r.ordinal), submission: .init(commandID: s.commandID.value,
            turnID: s.turnID.value, userText: s.userText, contextReferences: references, submittedAt: s.submittedAt.date),
            editedAt: r.hasEditedAt ? r.editedAt.date : nil, state: state, claimID: r.hasClaimID ? r.claimID.value : nil,
            claimedAt: r.hasClaimedAt ? r.claimedAt.date : nil,
            providerSubmittedAt: r.hasProviderSubmittedAt ? r.providerSubmittedAt.date : nil,
            providerSessionID: r.hasProviderSessionID ? r.providerSessionID.value : nil,
            terminalMessage: r.hasTerminalMessage ? r.terminalMessage : nil, providerID: r.hasProviderID ? r.providerID.value : nil,
            modelID: r.hasModelID ? r.modelID.value : nil, finishedAt: r.hasFinishedAt ? r.finishedAt.date : nil,
            usage: .init(inputTokens: u.hasInputTokens ? Int(u.inputTokens) : nil, outputTokens: u.hasOutputTokens ? Int(u.outputTokens) : nil,
                thoughtTokens: u.hasThoughtTokens ? Int(u.thoughtTokens) : nil, cacheReadTokens: u.hasCacheReadTokens ? Int(u.cacheReadTokens) : nil,
                cacheWriteTokens: u.hasCacheWriteTokens ? Int(u.cacheWriteTokens) : nil, cost: cost, currency: u.hasCurrency ? u.currency : nil))
    }

    static func storeSourceSummary(_ v: AppDaemonSourceSummary) throws -> DaemonSourceSummary {
        guard v.hasID, v.hasCreatedAt, v.hasUpdatedAt, let bytes = Int(exactly: v.byteSize) else { throw blobFailure }
        let role: String
        switch v.role {
        case .primary: role = "primary"
        case .media: role = "media"
        default: throw blobFailure
        }
        return .init(id: v.id.value, filename: v.filename, ext: v.ext, mimeType: v.hasMimeType ? v.mimeType : nil,
            byteSize: bytes, createdAt: v.createdAt.date, updatedAt: v.updatedAt.date, version: Int(v.version),
            externalItemKey: v.hasExternalItemKey ? v.externalItemKey : nil, externalItemTitle: v.hasExternalItemTitle ? v.externalItemTitle : nil,
            displayName: v.hasDisplayName ? v.displayName : nil, role: role)
    }

    static func blobOutcome(_ v: AppDaemonMutationOutcome) throws -> DaemonMutationOutcome {
        guard v.hasStamp, let id = String(data: v.stamp.requestID, encoding: .utf8), !id.isEmpty else { throw blobFailure }
        let status: DaemonOutcomeStatus
        switch v.status {
        case .committed: status = .committed
        case .joined: status = .joined
        case .outcomeUnknown: status = .outcomeUnknown
        default: throw blobFailure
        }
        return .init(stamp: .init(requestID: id, expectedEpoch: v.stamp.expectedEpoch), status: status)
    }

    private static func blobIndexMetadata(_ r: AppDaemonWikiIndexMetadata) throws -> DaemonWikiIndexMetadata {
        guard r.hasUpdatedAt, let version = Int(exactly: r.version) else { throw blobFailure }
        return .init(updatedAt: r.updatedAt.date, version: version)
    }

    private static func blobTranscriptItem(_ r: AppDaemonPersistedChatTranscriptItem) throws -> DaemonPersistedChatTranscriptItem {
        guard r.hasCursor, r.hasItem, r.hasCreatedAt else { throw blobFailure }
        let item: DaemonChatTranscriptItem
        do { item = RemoteStoreMirrorMapping.wireTranscriptItem(try GRPCTranscript.decode(r.item)) }
        catch { throw blobFailure }
        return .init(cursor: .init(rawValue: r.cursor.rawValue), item: item,
            projectedEventJSON: r.hasProjectedEventJson ? r.projectedEventJson : nil,
            projectedPlainText: r.projectedPlainText, createdAt: r.createdAt.date,
            summary: r.hasSummary ? r.summary : nil)
    }

    static func storeMarkdownHeader(_ v: AppDaemonSourceMarkdownVersionHeader) throws -> DaemonSourceMarkdownVersionHeader {
        guard v.hasCreatedAt else { throw blobFailure }
        let origin: DaemonSourceMarkdownOrigin
        switch v.origin {
        case .extraction: origin = .extraction
        case .user: origin = .user
        case .revert: origin = .revert
        case .source: origin = .source
        case .transcript: origin = .transcript
        // Keep the fallback below as a loud check for an invalid or future wire value.
        default: throw AppDaemonFailure(code: .storeUnexpected, message: "Markdown version reply is missing its origin")
        }
        return .init(id: v.id, sourceID: v.sourceID, parentID: v.hasParentID ? v.parentID : nil,
            origin: origin, note: v.hasNote ? v.note : nil, createdAt: v.createdAt.date,
            activityID: v.hasActivityID ? v.activityID : nil, sourceVersionID: v.hasSourceVersionID ? v.sourceVersionID : nil,
            blobHash: v.hasBlobHash ? v.blobHash : nil, mimeType: v.mimeType, technique: v.hasTechnique ? v.technique : nil)
    }
}
#endif
