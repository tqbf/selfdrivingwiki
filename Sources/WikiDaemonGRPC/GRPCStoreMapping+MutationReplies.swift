#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiDaemonGRPCContract

extension GRPCStoreMapping {
    public static func mutationReply(operation: String, resultJSON: Data) throws -> AppDaemonStoreMutationReply.OneOf_Operation {
        func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
            do { return try JSONDecoder().decode(type, from: data) }
            catch { throw AppDaemonFailure(code: .storeUnexpected, message: "Could not decode mutation reply: \(error)") }
        }
        guard let operation = DaemonStoreOperation(rawValue: operation), operation.family == .eventProducer else {
            throw AppDaemonFailure(code: .invalidRequest, message: "Unknown store mutation operation")
        }
        switch operation {
        case .abandonWorkspace:
            let d = try decode(DaemonAbandonWorkspaceReply.self, from: resultJSON); var r = AppDaemonAbandonWorkspaceReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .abandonWorkspace(r)
        case .addBytelessSource:
            let d = try decode(DaemonAddBytelessSourceReply.self, from: resultJSON); var r = AppDaemonAddBytelessSourceReply(); r.source = try sourceSummary(d.source); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .addBytelessSource(r)
        case .appendLog:
            let d = try decode(DaemonAppendLogReply.self, from: resultJSON); var r = AppDaemonAppendLogReply(); r.entry = try logEntry(d.entry); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .appendLog(r)
        case .cancelUnclaimedPersistedChatTurn:
            let d = try decode(DaemonCancelUnclaimedPersistedChatTurnReply.self, from: resultJSON); var r = AppDaemonCancelUnclaimedPersistedChatTurnReply(); if let turn = d.turn { r.turn = try persistedChatTurn(turn) }; r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .cancelUnclaimedPersistedChatTurn(r)
        case .correctPageOKFVerification:
            let d = try decode(DaemonCorrectPageOKFVerificationReply.self, from: resultJSON); var r = AppDaemonCorrectPageOKFVerificationReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .correctPageOkfVerification(r)
        case .correctSourceMarkdownOKFVerification:
            let d = try decode(DaemonCorrectSourceMarkdownOKFVerificationReply.self, from: resultJSON); var r = AppDaemonCorrectSourceMarkdownOKFVerificationReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .correctSourceMarkdownOkfVerification(r)
        case .createBookmarkNode:
            let d = try decode(DaemonCreateBookmarkNodeReply.self, from: resultJSON); var r = AppDaemonCreateBookmarkNodeReply(); r.node = try bookmarkNode(d.node); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .createBookmarkNode(r)
        case .createChat:
            let d = try decode(DaemonCreateChatReply.self, from: resultJSON); var r = AppDaemonCreateChatReply(); r.chat = try chatSummary(d.chat); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .createChat(r)
        case .createWorkspace:
            let d = try decode(DaemonCreateWorkspaceReply.self, from: resultJSON); var r = AppDaemonCreateWorkspaceReply(); r.workspaceID = .with { $0.value = d.workspaceID }; r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .createWorkspace(r)
        case .deleteBookmarkNode:
            let d = try decode(DaemonDeleteBookmarkNodeReply.self, from: resultJSON); var r = AppDaemonDeleteBookmarkNodeReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .deleteBookmarkNode(r)
        case .deleteChat:
            let d = try decode(DaemonDeleteChatReply.self, from: resultJSON); var r = AppDaemonDeleteChatReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .deleteChat(r)
        case .deleteResources:
            let d = try decode(DaemonDeleteResourcesReply.self, from: resultJSON); var r = AppDaemonDeleteResourcesReply(); r.result = try resourceDeletionResult(d.result); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .deleteResources(r)
        case .ensureFetchActivity:
            let d = try decode(DaemonEnsureFetchActivityReply.self, from: resultJSON); var r = AppDaemonEnsureFetchActivityReply(); r.activityID = .with { $0.value = d.activityID }; r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .ensureFetchActivity(r)
        case .finalizeStaleDrafts:
            let d = try decode(DaemonFinalizeStaleDraftsReply.self, from: resultJSON); var r = AppDaemonFinalizeStaleDraftsReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .finalizeStaleDrafts(r)
        case .markFetchComplete:
            let d = try decode(DaemonMarkFetchCompleteReply.self, from: resultJSON); var r = AppDaemonMarkFetchCompleteReply(); if let value = d.didAdvance { r.didAdvance = value }; r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .markFetchComplete(r)
        case .markPersistedChatTurnProviderSubmitted:
            let d = try decode(DaemonMarkPersistedChatTurnProviderSubmittedReply.self, from: resultJSON); var r = AppDaemonMarkPersistedChatTurnProviderSubmittedReply(); r.turn = try persistedChatTurn(d.turn); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .markPersistedChatTurnProviderSubmitted(r)
        case .markSourceIngested:
            let d = try decode(DaemonMarkSourceIngestedReply.self, from: resultJSON); var r = AppDaemonMarkSourceIngestedReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .markSourceIngested(r)
        case .moveBookmarkNode:
            let d = try decode(DaemonMoveBookmarkNodeReply.self, from: resultJSON); var r = AppDaemonMoveBookmarkNodeReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .moveBookmarkNode(r)
        case .reapStaleWorkspaces:
            let d = try decode(DaemonReapStaleWorkspacesReply.self, from: resultJSON); var r = AppDaemonReapStaleWorkspacesReply(); r.reapedCount = Int64(d.reapedCount); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .reapStaleWorkspaces(r)
        case .recordPageOKFVerification:
            let d = try decode(DaemonRecordPageOKFVerificationReply.self, from: resultJSON); var r = AppDaemonRecordPageOKFVerificationReply(); r.verificationID = .with { $0.value = d.verificationID }; r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .recordPageOkfVerification(r)
        case .recordSourceMarkdownOKFVerification:
            let d = try decode(DaemonRecordSourceMarkdownOKFVerificationReply.self, from: resultJSON); var r = AppDaemonRecordSourceMarkdownOKFVerificationReply(); r.verificationID = .with { $0.value = d.verificationID }; r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .recordSourceMarkdownOkfVerification(r)
        case .removeRendererSourcePresentation:
            let d = try decode(DaemonRemoveRendererSourcePresentationReply.self, from: resultJSON); var r = AppDaemonRemoveRendererSourcePresentationReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .removeRendererSourcePresentation(r)
        case .renameBookmarkFolder:
            let d = try decode(DaemonRenameBookmarkFolderReply.self, from: resultJSON); var r = AppDaemonRenameBookmarkFolderReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .renameBookmarkFolder(r)
        case .renameChat:
            let d = try decode(DaemonRenameChatReply.self, from: resultJSON); var r = AppDaemonRenameChatReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .renameChat(r)
        case .renameSource:
            let d = try decode(DaemonRenameSourceReply.self, from: resultJSON); var r = AppDaemonRenameSourceReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .renameSource(r)
        case .repairMIME:
            let d = try decode(DaemonRepairMIMEReply.self, from: resultJSON); var r = AppDaemonRepairMIMEReply(); r.report = try mimeRepairReport(d.report); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .repairMime(r)
        case .replaceLinks:
            let d = try decode(DaemonReplaceLinksReply.self, from: resultJSON); var r = AppDaemonReplaceLinksReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .replaceLinks(r)
        case .restorePage:
            let d = try decode(DaemonRestorePageReply.self, from: resultJSON); var r = AppDaemonRestorePageReply(); r.versionID = .with { $0.value = d.versionID }; r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .restorePage(r)
        case .retargetBookmarkNode:
            let d = try decode(DaemonRetargetBookmarkNodeReply.self, from: resultJSON); var r = AppDaemonRetargetBookmarkNodeReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .retargetBookmarkNode(r)
        case .revertPage:
            let d = try decode(DaemonRevertPageReply.self, from: resultJSON); var r = AppDaemonRevertPageReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .revertPage(r)
        case .setActiveMarkdown:
            let d = try decode(DaemonSetActiveMarkdownReply.self, from: resultJSON); var r = AppDaemonSetActiveMarkdownReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .setActiveMarkdown(r)
        case .setChatAttachments:
            let d = try decode(DaemonSetChatAttachmentsReply.self, from: resultJSON); var r = AppDaemonSetChatAttachmentsReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .setChatAttachments(r)
        case .setChatTitleIf:
            let d = try decode(DaemonSetChatTitleIfReply.self, from: resultJSON); var r = AppDaemonSetChatTitleIfReply(); r.didWrite = d.didWrite; r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .setChatTitleIf(r)
        case .setChatTitleIfEmpty:
            let d = try decode(DaemonSetChatTitleIfEmptyReply.self, from: resultJSON); var r = AppDaemonSetChatTitleIfEmptyReply(); r.didWrite = d.didWrite; r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .setChatTitleIfEmpty(r)
        case .setPageOKFFreshness:
            let d = try decode(DaemonSetPageOKFFreshnessReply.self, from: resultJSON); var r = AppDaemonSetPageOKFFreshnessReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .setPageOkfFreshness(r)
        case .setPageOKFStatus:
            let d = try decode(DaemonSetPageOKFStatusReply.self, from: resultJSON); var r = AppDaemonSetPageOKFStatusReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .setPageOkfStatus(r)
        case .setRendererSourcePreference:
            let d = try decode(DaemonSetRendererSourcePreferenceReply.self, from: resultJSON); var r = AppDaemonSetRendererSourcePreferenceReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .setRendererSourcePreference(r)
        case .setRendererSourcePresentation:
            let d = try decode(DaemonSetRendererSourcePresentationReply.self, from: resultJSON); var r = AppDaemonSetRendererSourcePresentationReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .setRendererSourcePresentation(r)
        case .setSourceDisplayName:
            let d = try decode(DaemonSetSourceDisplayNameReply.self, from: resultJSON); var r = AppDaemonSetSourceDisplayNameReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .setSourceDisplayName(r)
        case .setSourceMarkdownOKFFreshness:
            let d = try decode(DaemonSetSourceMarkdownOKFFreshnessReply.self, from: resultJSON); var r = AppDaemonSetSourceMarkdownOKFFreshnessReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .setSourceMarkdownOkfFreshness(r)
        case .setSourceMarkdownOKFStatus:
            let d = try decode(DaemonSetSourceMarkdownOKFStatusReply.self, from: resultJSON); var r = AppDaemonSetSourceMarkdownOKFStatusReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .setSourceMarkdownOkfStatus(r)
        case .updateChatAcpSessionId:
            let d = try decode(DaemonUpdateChatAcpSessionIdReply.self, from: resultJSON); var r = AppDaemonUpdateChatAcpSessionIdReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .updateChatAcpSessionID(r)
        case .updateChatModelAndThinkingSelection:
            let d = try decode(DaemonUpdateChatModelAndThinkingSelectionReply.self, from: resultJSON); var r = AppDaemonUpdateChatModelAndThinkingSelectionReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .updateChatModelAndThinkingSelection(r)
        case .updateChatModelOverride:
            let d = try decode(DaemonUpdateChatModelOverrideReply.self, from: resultJSON); var r = AppDaemonUpdateChatModelOverrideReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .updateChatModelOverride(r)
        case .updateMessageSummary:
            let d = try decode(DaemonUpdateMessageSummaryReply.self, from: resultJSON); var r = AppDaemonUpdateMessageSummaryReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .updateMessageSummary(r)
        case .updatePersistedChatTurnUsage:
            let d = try decode(DaemonUpdatePersistedChatTurnUsageReply.self, from: resultJSON); var r = AppDaemonUpdatePersistedChatTurnUsageReply(); r.turn = try persistedChatTurn(d.turn); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .updatePersistedChatTurnUsage(r)
        case .workspaceMerge:
            let d = try decode(DaemonWorkspaceMergeReply.self, from: resultJSON); var r = AppDaemonWorkspaceMergeReply(); r.mergedPageIds = d.mergedPageIDs.map { id in .with { $0.value = id } }; r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .workspaceMerge(r)
        case .workspaceRefresh:
            let d = try decode(DaemonWorkspaceRefreshReply.self, from: resultJSON); var r = AppDaemonWorkspaceRefreshReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .workspaceRefresh(r)
        case .workspaceResolveConflict:
            let d = try decode(DaemonWorkspaceResolveConflictReply.self, from: resultJSON); var r = AppDaemonWorkspaceResolveConflictReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .workspaceResolveConflict(r)
        case .workspaceRetryMerge:
            let d = try decode(DaemonWorkspaceRetryMergeReply.self, from: resultJSON); var r = AppDaemonWorkspaceRetryMergeReply(); r.outcome = mutationOutcome(d.outcome); for e in d.events { r.events.append(try mutationEvent(e)) }; return .workspaceRetryMerge(r)
        default:
            throw AppDaemonFailure(code: .invalidRequest, message: "Not a mutation operation")
        }
    }

    private static func logEntry(_ value: DaemonLogEntry) throws -> AppDaemonLogEntry {
        var result = AppDaemonLogEntry()
        result.id = .with { $0.value = value.id }
        result.timestamp = .init(date: value.timestamp)
        switch value.kind { case .ingest: result.kind = .ingest; case .query: result.kind = .query; case .lint: result.kind = .lint }
        result.title = value.title
        if let note = value.note { result.note = note }
        return result
    }

    private static func bookmarkNode(_ value: DaemonBookmarkNode) throws -> AppDaemonBookmarkNode {
        var result = AppDaemonBookmarkNode()
        result.id = .with { $0.value = value.id }
        if let parentID = value.parentID { result.parentID = .with { $0.value = parentID } }
        guard let position = Int64(exactly: value.position) else { throw AppDaemonFailure(code: .invalidRequest, message: "bookmark position is outside the int64 range") }
        result.position = position
        switch value.content {
        case .folder(let label): result.content = .with { $0.folderLabel = label }
        case .page(let id): result.content = .with { $0.page = .with { $0.value = id } }
        case .source(let id): result.content = .with { $0.source = .with { $0.value = id } }
        case .chat(let id): result.content = .with { $0.chat = .with { $0.value = id } }
        }
        result.createdAt = .init(date: value.createdAt)
        result.updatedAt = .init(date: value.updatedAt)
        return result
    }

    private static func resourceDeletionResult(_ value: DaemonResourceDeletionResult) throws -> AppDaemonResourceDeletionResult {
        var result = AppDaemonResourceDeletionResult()
        result.deletedTargets = value.deletedTargets.map { target in
            switch target { case .page(let id): return .with { $0.page = .with { $0.value = id } }; case .source(let id): return .with { $0.source = .with { $0.value = id } } }
        }
        result.rewrittenPageIds = value.rewrittenPageIDs.map { id in .with { $0.value = id } }
        result.removedBookmarkIds = value.removedBookmarkIDs
        guard let count = Int32(exactly: value.incomingLinkCount) else { throw AppDaemonFailure(code: .invalidRequest, message: "incoming link count is outside the int32 range") }
        result.incomingLinkCount = count
        return result
    }

    private static func mimeRepairReport(_ value: DaemonMIMERepairReport) throws -> AppDaemonMIMERepairReport {
        func count(_ value: Int, _ name: String) throws -> Int32 {
            guard let converted = Int32(exactly: value) else { throw AppDaemonFailure(code: .invalidRequest, message: "\\(name) is outside the int32 range") }
            return converted
        }
        var result = AppDaemonMIMERepairReport()
        result.scannedCount = try count(value.scannedCount, "scanned count")
        result.repairableCount = try count(value.repairableCount, "repairable count")
        result.updatedCount = try count(value.updatedCount, "updated count")
        result.skippedBytelessCount = try count(value.skippedBytelessCount, "skipped byteless count")
        result.skippedInconclusiveCount = try count(value.skippedInconclusiveCount, "skipped inconclusive count")
        result.applied = value.applied
        result.items = try value.items.map { item in
            var mapped = AppDaemonMIMERepairItem()
            mapped.sourceID = .with { $0.value = item.sourceID }
            mapped.sourceVersionID = .with { $0.rawValue = item.sourceVersionID }
            mapped.filename = item.filename
            switch item.nullState { case .sourceOnly: mapped.nullState = .sourceOnly; case .activeVersionOnly: mapped.nullState = .versionOnly; case .both: mapped.nullState = .both; case .neither: mapped.nullState = .neither }
            if let v = item.oldSourceMIMEType { mapped.oldSourceMimeType = v }
            if let v = item.oldVersionMIMEType { mapped.oldVersionMimeType = v }
            if let v = item.newMIMEType { mapped.newMimeType = v }
            mapped.detection = try contentTypeDetection(item.detection)
            switch item.status { case .detectorRepair: mapped.status = .detectorRepair; case .packageAliasNormalization: mapped.status = .packageAliasNormalization; case .canonicalNoOp: mapped.status = .canonicalNoOp; case .conflict: mapped.status = .conflict; case .ambiguity: mapped.status = .ambiguity; case .byteless: mapped.status = .byteless; case .inconclusive: mapped.status = .inconclusive }
            mapped.updated = item.updated
            return mapped
        }
        return result
    }

    private static func contentTypeDetection(_ value: DaemonContentTypeDetectionResult) throws -> AppDaemonContentTypeDetectionResult {
        var result = AppDaemonContentTypeDetectionResult()
        if let v = value.normalizedMIMEType { result.normalizedMimeType = v }
        result.evidence = value.evidence.map { evidence in .with { item in
            switch evidence.origin { case .binarySignature: item.origin = .binarySignature; case .structuredBytes: item.origin = .structuredBytes; case .utf8Text: item.origin = .utf8Text; case .httpResponse: item.origin = .httpResponse; case .trustedGenerated: item.origin = .trustedGenerated; case .uti: item.origin = .uti; case .filenameExtension: item.origin = .filenameExtension }
            item.mimeType = evidence.mimeType
            switch evidence.confidence { case .fallback: item.confidence = .fallback; case .declared: item.confidence = .declared; case .probable: item.confidence = .probable; case .high: item.confidence = .high }
            if let v = evidence.detail { item.detail = v }
        } }
        if let confidence = value.confidence {
            switch confidence { case .fallback: result.confidence = .fallback; case .declared: result.confidence = .declared; case .probable: result.confidence = .probable; case .high: result.confidence = .high }
        }
        result.conflicts = value.conflicts.map { conflict in .with { item in
            switch conflict.kind { case .disagreement: item.kind = .disagreement; case .trustedGeneratedMismatch: item.kind = .trustedGeneratedMismatch }
            item.chosenMimeType = conflict.chosenMIMEType
            item.conflictingEvidence = .with { evidence in
                switch conflict.conflictingEvidence.origin { case .binarySignature: evidence.origin = .binarySignature; case .structuredBytes: evidence.origin = .structuredBytes; case .utf8Text: evidence.origin = .utf8Text; case .httpResponse: evidence.origin = .httpResponse; case .trustedGenerated: evidence.origin = .trustedGenerated; case .uti: evidence.origin = .uti; case .filenameExtension: evidence.origin = .filenameExtension }
                evidence.mimeType = conflict.conflictingEvidence.mimeType
                switch conflict.conflictingEvidence.confidence { case .fallback: evidence.confidence = .fallback; case .declared: evidence.confidence = .declared; case .probable: evidence.confidence = .probable; case .high: evidence.confidence = .high }
                if let v = conflict.conflictingEvidence.detail { evidence.detail = v }
            }
        } }
        if let kind = value.structuredArtifactKind { result.structuredArtifactKind = kind.rawValue }
        return result
    }

    private static func mutationOutcome(_ value: DaemonMutationOutcome) -> AppDaemonMutationOutcome {
        .with { $0.stamp.requestID = Data(value.stamp.requestID.utf8); $0.stamp.expectedEpoch = value.stamp.expectedEpoch; switch value.status { case .committed: $0.status = .committed; case .joined: $0.status = .joined; case .outcomeUnknown: $0.status = .outcomeUnknown } }
    }

    private static func mutationEvent(_ value: DaemonResourceChangeEvent) throws -> AppDaemonResourceChange {
        var event = AppDaemonResourceChange()
        event.seq = value.seq
        switch value.change {
        case "created": event.kind = .created
        case "updated": event.kind = .updated
        case "deleted": event.kind = .deleted
        default: throw AppDaemonFailure(code: .storeUnexpected, message: "Unknown store change kind")
        }
        switch value.kind {
        case "page": event.page.id.value = value.id
        case "source": event.source.id.value = value.id
        case "chat": event.chat.id.value = value.id
        case "bookmark": event.bookmark.id.value = value.id
        case "log": event.log.id.value = value.id
        case "systemPrompt": event.systemPrompt.legacyID = value.id
        case "wikiIndex": event.wikiIndex.legacyID = value.id
        case "strategy": event.strategy.legacyID = value.id
        case nil: event.legacyUnclassified.id = value.id
        default: throw AppDaemonFailure(code: .storeUnexpected, message: "Unknown store event target")
        }
        return event
    }
}
#endif
