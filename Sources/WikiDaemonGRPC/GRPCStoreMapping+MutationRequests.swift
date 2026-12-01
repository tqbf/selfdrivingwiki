#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiDaemonGRPCContract

extension GRPCStoreMapping {
    public static func mutationRequest(
        from request: AppDaemonStoreMutationRequest
    ) throws -> (operation: String, stamp: DaemonMutationStamp, payload: Data?) {
        guard request.hasStamp else {
            throw AppDaemonFailure(code: .invalidRequest, message: "StoreMutation requires a mutation stamp")
        }
        guard let arm = request.operation else { throw invalidMutationValue("operation") }
        guard let requestID = String(bytes: request.stamp.requestID, encoding: .utf8),
              isCanonicalMutationRequestID(requestID) else {
            throw invalidMutationValue("mutation stamp request ID")
        }
        let stamp = DaemonMutationStamp(
            requestID: requestID,
            expectedEpoch: request.stamp.expectedEpoch
        )
        let (operation, payload) = try mutationPayload(arm)
        return (operation.rawValue, stamp, payload)
    }

    public static func mutationRequestWikiID(
        from request: AppDaemonStoreMutationRequest
    ) -> String { request.wikiID.value }

    private static func mutationPayload(
        _ arm: AppDaemonStoreMutationRequest.OneOf_Operation
    ) throws -> (DaemonStoreOperation, Data) {
        let encoder = JSONEncoder()
        func encode(_ operation: DaemonStoreOperation, _ dto: some Encodable) throws -> (DaemonStoreOperation, Data) {
            (operation, try encoder.encode(dto))
        }
        switch arm {
        case .abandonWorkspace(let r):
            return try encode(.abandonWorkspace, DaemonAbandonWorkspaceRequest(id: r.id.value))
        case .addBytelessSource(let r):
            guard r.hasProvenance else { throw invalidMutationValue("source provenance") }
            let role: DaemonSourceRole
            switch r.role {
            case .primary: role = .primary
            case .media: role = .media
            case .unspecified, .UNRECOGNIZED: throw invalidMutationValue("source role")
            }
            return try encode(.addBytelessSource, DaemonAddBytelessSourceRequest(
                filename: r.filename, mimeType: r.hasMimeType ? r.mimeType : nil,
                provenance: mutationProvenance(r.provenance), role: role
            ))
        case .appendLog(let r):
            let kind: DaemonLogEntry.Kind
            switch r.kind {
            case .ingest: kind = .ingest
            case .query: kind = .query
            case .lint: kind = .lint
            case .unspecified, .UNRECOGNIZED: throw invalidMutationValue("log kind")
            }
            return try encode(.appendLog, DaemonAppendLogRequest(kind: kind, title: r.title, note: r.hasNote ? r.note : nil))
        case .cancelUnclaimedPersistedChatTurn(let r):
            return try encode(.cancelUnclaimedPersistedChatTurn, DaemonCancelUnclaimedPersistedChatTurnRequest(
                chatID: r.chatID.value, turnID: r.turnID.value
            ))
        case .correctPageOkfVerification(let r):
            guard r.hasCorrectedAt else { throw invalidMutationValue("corrected timestamp") }
            return try encode(.correctPageOKFVerification, DaemonCorrectPageOKFVerificationRequest(
                versionID: r.versionID.value, verificationID: r.verificationID.value,
                correctingVerifier: mutationVerifier(r.correctingVerifier), correctedAt: r.correctedAt.date,
                reason: r.hasReason ? mutationReason(r.reason) : nil
            ))
        case .correctSourceMarkdownOkfVerification(let r):
            guard r.hasCorrectedAt else { throw invalidMutationValue("corrected timestamp") }
            return try encode(.correctSourceMarkdownOKFVerification, DaemonCorrectSourceMarkdownOKFVerificationRequest(
                versionID: r.versionID.value, verificationID: r.verificationID.value,
                correctingVerifier: mutationVerifier(r.correctingVerifier), correctedAt: r.correctedAt.date,
                reason: r.hasReason ? mutationReason(r.reason) : nil
            ))
        case .createBookmarkNode(let r):
            return try encode(.createBookmarkNode, DaemonCreateBookmarkNodeRequest(
                parentID: r.hasParentID ? r.parentID.value : nil, position: Int(r.position),
                content: mutationBookmark(r.content)
            ))
        case .createChat(let r):
            let kind: DaemonChatKind
            switch r.kind {
            case .edit: kind = .edit
            case .unspecified, .UNRECOGNIZED: throw invalidMutationValue("chat kind")
            }
            return try encode(.createChat, DaemonCreateChatRequest(
                kind: kind, title: r.title,
                modelProviderId: r.hasModelProviderID ? r.modelProviderID.value : nil,
                modelId: r.hasModelID ? r.modelID.value : nil,
                configuredThinkingOptionID: r.hasConfiguredThinkingOptionID ? r.configuredThinkingOptionID.value : nil,
                effectiveThinkingOptionID: r.hasEffectiveThinkingOptionID ? r.effectiveThinkingOptionID.value : nil,
                attachments: r.attachments.map(mutationAttachment)
            ))
        case .createWorkspace(let r):
            return try encode(.createWorkspace, DaemonCreateWorkspaceRequest(
                name: r.hasName ? r.name : nil, activityID: r.hasActivityID ? r.activityID.value : nil
            ))
        case .deleteBookmarkNode(let r):
            return try encode(.deleteBookmarkNode, DaemonDeleteBookmarkNodeRequest(id: r.id.value))
        case .deleteChat(let r):
            return try encode(.deleteChat, DaemonDeleteChatRequest(id: r.id.value))
        case .deleteResources(let r):
            return try encode(.deleteResources, DaemonDeleteResourcesRequest(request: mutationDeletion(r.request)))
        case .ensureFetchActivity(let r):
            guard r.hasProvenance else { throw invalidMutationValue("source provenance") }
            return try encode(.ensureFetchActivity, DaemonEnsureFetchActivityRequest(provenance: mutationProvenance(r.provenance)))
        case .finalizeStaleDrafts(let r):
            return try encode(.finalizeStaleDrafts, DaemonFinalizeStaleDraftsRequest(chatID: r.chatID.value))
        case .markFetchComplete(let r):
            return try encode(.markFetchComplete, DaemonMarkFetchCompleteRequest(
                sourceID: r.sourceID.value,
                expectedContentVersionID: r.hasExpectedContentVersionID ? r.expectedContentVersionID.value : nil
            ))
        case .markPersistedChatTurnProviderSubmitted(let r):
            guard r.hasSubmittedAt else { throw invalidMutationValue("submitted timestamp") }
            return try encode(.markPersistedChatTurnProviderSubmitted, DaemonMarkPersistedChatTurnProviderSubmittedRequest(
                chatID: r.chatID.value, turnID: r.turnID.value, claimID: r.claimID.value,
                providerSessionID: r.hasProviderSessionID ? r.providerSessionID.value : nil,
                submittedAt: r.submittedAt.date
            ))
        case .markSourceIngested(let r):
            return try encode(.markSourceIngested, DaemonMarkSourceIngestedRequest(id: r.id.value))
        case .moveBookmarkNode(let r):
            return try encode(.moveBookmarkNode, DaemonMoveBookmarkNodeRequest(
                id: r.id.value, toParentID: r.hasToParentID ? r.toParentID.value : nil, position: Int(r.position)
            ))
        case .reapStaleWorkspaces(let r):
            guard r.hasTtl else { throw invalidMutationValue("stale workspace TTL") }
            guard (-315_576_000_000...315_576_000_000).contains(r.ttl.seconds),
                  (-999_999_999...999_999_999).contains(r.ttl.nanos),
                  !(r.ttl.seconds > 0 && r.ttl.nanos < 0),
                  !(r.ttl.seconds < 0 && r.ttl.nanos > 0) else {
                throw invalidMutationValue("stale workspace TTL")
            }
            let seconds = Double(r.ttl.seconds) + Double(r.ttl.nanos) / 1_000_000_000
            return try encode(.reapStaleWorkspaces, DaemonReapStaleWorkspacesRequest(ttl: seconds))
        case .recordPageOkfVerification(let r):
            guard r.hasVerifiedAt else { throw invalidMutationValue("verified timestamp") }
            return try encode(.recordPageOKFVerification, DaemonRecordPageOKFVerificationRequest(
                versionID: r.versionID.value, verifier: mutationVerifier(r.verifier), verifiedAt: r.verifiedAt.date,
                basis: mutationBasis(r.basis), freshnessPolicy: r.hasFreshnessPolicy ? mutationFreshness(r.freshnessPolicy) : nil
            ))
        case .recordSourceMarkdownOkfVerification(let r):
            guard r.hasVerifiedAt else { throw invalidMutationValue("verified timestamp") }
            return try encode(.recordSourceMarkdownOKFVerification, DaemonRecordSourceMarkdownOKFVerificationRequest(
                versionID: r.versionID.value, verifier: mutationVerifier(r.verifier), verifiedAt: r.verifiedAt.date,
                basis: mutationBasis(r.basis), freshnessPolicy: r.hasFreshnessPolicy ? mutationFreshness(r.freshnessPolicy) : nil
            ))
        case .removeRendererSourcePresentation(let r):
            return try encode(.removeRendererSourcePresentation, DaemonRemoveRendererSourcePresentationRequest(sourceID: r.sourceID.value))
        case .renameBookmarkFolder(let r):
            return try encode(.renameBookmarkFolder, DaemonRenameBookmarkFolderRequest(id: r.id.value, to: r.to))
        case .renameChat(let r):
            return try encode(.renameChat, DaemonRenameChatRequest(id: r.id.value, to: r.to))
        case .renameSource(let r):
            return try encode(.renameSource, DaemonRenameSourceRequest(id: r.id.value, to: r.to))
        case .repairMime(let r):
            return try encode(.repairMIME, DaemonRepairMIMERequest(dryRun: r.dryRun))
        case .replaceLinks(let r):
            return try encode(.replaceLinks, DaemonReplaceLinksRequest(pageID: r.pageID.value, parsedLinks: r.parsedLinks.map(mutationLink)))
        case .restorePage(let r):
            return try encode(.restorePage, DaemonRestorePageRequest(pageID: r.pageID.value, to: r.to.value))
        case .retargetBookmarkNode(let r):
            return try encode(.retargetBookmarkNode, DaemonRetargetBookmarkNodeRequest(id: r.id.value, to: mutationBookmark(r.to)))
        case .revertPage(let r):
            return try encode(.revertPage, DaemonRevertPageRequest(pageID: r.pageID.value, to: r.to.value))
        case .setActiveMarkdown(let r):
            return try encode(.setActiveMarkdown, DaemonSetActiveMarkdownRequest(sourceID: r.sourceID.value, to: r.to.value))
        case .setChatAttachments(let r):
            return try encode(.setChatAttachments, DaemonSetChatAttachmentsRequest(chatID: r.chatID.value, targets: r.targets.map(mutationAttachment)))
        case .setChatTitleIf(let r):
            return try encode(.setChatTitleIf, DaemonSetChatTitleIfRequest(chatID: r.chatID.value, expectedTitle: r.expectedTitle, title: r.title))
        case .setChatTitleIfEmpty(let r):
            return try encode(.setChatTitleIfEmpty, DaemonSetChatTitleIfEmptyRequest(chatID: r.chatID.value, title: r.title))
        case .setPageOkfFreshness(let r):
            return try encode(.setPageOKFFreshness, DaemonSetPageOKFFreshnessRequest(
                versionID: r.versionID.value, policy: r.hasPolicy ? mutationFreshness(r.policy) : nil
            ))
        case .setPageOkfStatus(let r):
            return try encode(.setPageOKFStatus, DaemonSetPageOKFStatusRequest(
                versionID: r.versionID.value, status: r.hasStatus ? mutationStatus(r.status) : nil
            ))
        case .setRendererSourcePreference(let r):
            return try encode(.setRendererSourcePreference, DaemonSetRendererSourcePreferenceRequest(
                sourceID: r.sourceID.value, preference: mutationPreference(r.preference)
            ))
        case .setRendererSourcePresentation(let r):
            let presentation: DaemonRendererSourcePresentationMode
            switch r.presentation {
            case .source: presentation = .source
            case .rendered: presentation = .rendered
            case .split: presentation = .split
            case .unspecified, .UNRECOGNIZED: throw invalidMutationValue("renderer presentation")
            }
            return try encode(.setRendererSourcePresentation, DaemonSetRendererSourcePresentationRequest(
                sourceID: r.sourceID.value, presentation: presentation
            ))
        case .setSourceDisplayName(let r):
            return try encode(.setSourceDisplayName, DaemonSetSourceDisplayNameRequest(id: r.id.value, displayName: r.displayName))
        case .setSourceMarkdownOkfFreshness(let r):
            return try encode(.setSourceMarkdownOKFFreshness, DaemonSetSourceMarkdownOKFFreshnessRequest(
                versionID: r.versionID.value, policy: r.hasPolicy ? mutationFreshness(r.policy) : nil
            ))
        case .setSourceMarkdownOkfStatus(let r):
            return try encode(.setSourceMarkdownOKFStatus, DaemonSetSourceMarkdownOKFStatusRequest(
                versionID: r.versionID.value, status: r.hasStatus ? mutationStatus(r.status) : nil
            ))
        case .updateChatAcpSessionID(let r):
            return try encode(.updateChatAcpSessionId, DaemonUpdateChatAcpSessionIdRequest(
                chatID: r.chatID.value, acpSessionId: r.hasAcpSessionID ? r.acpSessionID.value : nil
            ))
        case .updateChatModelAndThinkingSelection(let r):
            return try encode(.updateChatModelAndThinkingSelection, DaemonUpdateChatModelAndThinkingSelectionRequest(
                chatID: r.chatID.value, providerID: r.hasProviderID ? r.providerID.value : nil,
                modelID: r.hasModelID ? r.modelID.value : nil,
                configuredThinkingID: r.hasConfiguredThinkingID ? r.configuredThinkingID.value : nil,
                effectiveThinkingID: r.hasEffectiveThinkingID ? r.effectiveThinkingID.value : nil
            ))
        case .updateChatModelOverride(let r):
            return try encode(.updateChatModelOverride, DaemonUpdateChatModelOverrideRequest(
                id: r.id.value, providerId: r.hasProviderID ? r.providerID.value : nil,
                modelId: r.hasModelID ? r.modelID.value : nil
            ))
        case .updateMessageSummary(let r):
            guard r.hasCursor else { throw invalidMutationValue("message summary cursor") }
            let kind: DaemonChatMessageSummaryKind
            switch r.kind {
            case .default: kind = .defaultTruncation
            case .model: kind = .model
            case .unspecified, .UNRECOGNIZED: throw invalidMutationValue("message summary kind")
            }
            return try encode(.updateMessageSummary, DaemonUpdateMessageSummaryRequest(
                chatID: r.chatID.value, cursor: DaemonChatTranscriptCursor(rawValue: r.cursor.rawValue), summary: r.summary, kind: kind
            ))
        case .updatePersistedChatTurnUsage(let r):
            return try encode(.updatePersistedChatTurnUsage, DaemonUpdatePersistedChatTurnUsageRequest(
                chatID: r.chatID.value, turnID: r.turnID.value, claimID: r.claimID.value, usage: mutationUsage(r.usage)
            ))
        case .workspaceMerge(let r):
            return try encode(.workspaceMerge, DaemonWorkspaceMergeRequest(workspaceID: r.workspaceID.value))
        case .workspaceRefresh(let r):
            return try encode(.workspaceRefresh, DaemonWorkspaceRefreshRequest(workspaceID: r.workspaceID.value))
        case .workspaceResolveConflict(let r):
            return try encode(.workspaceResolveConflict, DaemonWorkspaceResolveConflictRequest(
                workspaceID: r.workspaceID.value, pageID: r.pageID.value, body: r.body
            ))
        case .workspaceRetryMerge(let r):
            return try encode(.workspaceRetryMerge, DaemonWorkspaceRetryMergeRequest(workspaceID: r.workspaceID.value))
        }
    }

    private static func isCanonicalMutationRequestID(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 26, bytes[0] <= UInt8(ascii: "7") else { return false }
        let alphabet = Set("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8)
        return bytes.allSatisfy(alphabet.contains)
    }

    private static func invalidMutationValue(_ field: String) -> AppDaemonFailure {
        AppDaemonFailure(code: .invalidRequest, message: "Missing or invalid mutation \(field)")
    }

    private static func mutationProvenance(_ p: AppDaemonSourceProvenance) -> DaemonSourceProvenance {
        DaemonSourceProvenance(
            agentName: p.agentName, agentKind: p.agentKind, agentVersion: p.hasAgentVersion ? p.agentVersion : nil,
            activityKind: p.activityKind, plan: p.hasPlan ? p.plan : nil,
            externalRef: p.hasExternalRef ? p.externalRef : nil,
            externalIdentity: p.hasExternalIdentity ? p.externalIdentity : nil
        )
    }

    private static func mutationBookmark(_ p: AppDaemonBookmarkContent) throws -> DaemonBookmarkContent {
        switch p.content {
        case .folderLabel(let label): return .folder(label: label)
        case .page(let id): return .page(id: id.value)
        case .source(let id): return .source(id: id.value)
        case .chat(let id): return .chat(id: id.value)
        case nil: throw invalidMutationValue("bookmark content")
        }
    }

    private static func mutationAttachment(_ p: AppDaemonChatAttachmentTarget) throws -> DaemonChatAttachmentTarget {
        switch p.target {
        case .page(let id): return .page(id: id.value)
        case .source(let id): return .source(id: id.value)
        case .chat(let id): return .chat(id: id.value)
        case nil: throw invalidMutationValue("chat attachment target")
        }
    }

    private static func mutationDeletion(_ p: AppDaemonResourceDeletionRequest) throws -> DaemonResourceDeletionRequest {
        let policy: DaemonResourceDeletionLinkPolicy
        switch p.linkPolicy {
        case .preserve: policy = .preserve
        case .unlink: policy = .unlink
        case .unspecified, .UNRECOGNIZED: throw invalidMutationValue("deletion link policy")
        }
        let targets: [DaemonResourceDeletionTarget] = try p.targets.map {
            switch $0.target {
            case .page(let id): return .page(id: id.value)
            case .source(let id): return .source(id: id.value)
            case nil: throw invalidMutationValue("deletion target")
            }
        }
        return DaemonResourceDeletionRequest(targets: targets, linkPolicy: policy)
    }

    private static func mutationLink(_ p: AppDaemonParsedLink) throws -> DaemonParsedLink {
        let type: DaemonParsedLinkType
        switch p.linkType {
        case .page: type = .page
        case .source: type = .source
        case .chat: type = .chat
        case .unspecified, .UNRECOGNIZED: throw invalidMutationValue("parsed link type")
        }
        return DaemonParsedLink(
            linkType: type, target: p.target, fragment: p.hasFragment ? p.fragment : nil,
            linkText: p.linkText, isEmbed: p.isEmbed, versionPin: p.hasVersionPin ? p.versionPin : nil
        )
    }

    private static func mutationVerifier(_ p: AppDaemonOKFVerifierIdentity) throws -> DaemonOKFVerifierIdentity {
        let kind: DaemonOKFVerifierKind
        switch p.kind {
        case .human: kind = .human
        case .process: kind = .process
        case .producer: kind = .producer
        case .unspecified, .UNRECOGNIZED: throw invalidMutationValue("OKF verifier kind")
        }
        return DaemonOKFVerifierIdentity(rawValue: p.rawValue, kind: kind, name: p.name, version: p.hasVersion ? p.version : nil)
    }

    private static func mutationReason(_ p: AppDaemonOKFVerificationCorrectionReason) -> DaemonOKFVerificationCorrectionReason {
        DaemonOKFVerificationCorrectionReason(version: Int(p.version), reason: p.reason)
    }

    private static func mutationBasis(_ p: AppDaemonOKFVerificationBasis) throws -> DaemonOKFVerificationBasis {
        let kind: DaemonOKFVerificationBasisKind
        switch p.kind {
        case .humanReview: kind = .humanReview
        case .sourceChecked: kind = .sourceChecked
        case .externalRevalidation: kind = .externalRevalidation
        case .unspecified, .UNRECOGNIZED: throw invalidMutationValue("OKF verification basis kind")
        }
        let evidence: [DaemonOKFEvidenceReference] = try p.evidence.map {
            switch $0.reference {
            case .source(let id): return .source(id: id.value)
            case .externalURL(let url): return .external(url: url)
            case nil: throw invalidMutationValue("OKF evidence reference")
            }
        }
        return DaemonOKFVerificationBasis(version: Int(p.version), kind: kind, evidence: evidence, note: p.hasNote ? p.note : nil)
    }

    private static func mutationFreshness(_ p: AppDaemonOKFFreshnessPolicy) throws -> DaemonOKFFreshnessPolicy {
        switch p.policy {
        case .fixed(let date): return .fixed(date: date.date)
        case .ttl(let ttl):
            let anchor: DaemonOKFFreshnessAnchor
            switch ttl.anchor.value {
            case .generated: anchor = .generated
            case .verification(let id): anchor = .verification(id: id.value)
            case .recordedVerification: anchor = .recordedVerification
            case nil: throw invalidMutationValue("OKF freshness anchor")
            }
            return .ttl(seconds: ttl.seconds, anchor: anchor)
        case nil: throw invalidMutationValue("OKF freshness policy")
        }
    }

    private static func mutationStatus(_ p: AppDaemonOKFConceptStatus) throws -> DaemonOKFConceptStatus {
        switch p {
        case .draft: return .draft
        case .stable: return .stable
        case .deprecated: return .deprecated
        case .unspecified, .UNRECOGNIZED: throw invalidMutationValue("OKF concept status")
        }
    }

    private static func mutationPreference(_ p: AppDaemonRendererPreferenceReference) throws -> DaemonRendererPreferenceReference {
        switch p.reference {
        case .exact(let r):
            return .exact(DaemonRendererReference(packageID: r.packageID, version: r.version, registrationID: r.registrationID))
        case .logical(let r):
            return .logical(DaemonLogicalRendererReference(packageID: r.packageID, registrationID: r.registrationID))
        case nil: throw invalidMutationValue("renderer preference reference")
        }
    }

    private static func hasRepresentableDecimalPrecision(_ value: String) -> Bool {
        let characters = Array(value)
        var index = 0
        if characters.first == "+" || characters.first == "-" { index += 1 }

        var significandDigits = 0
        while index < characters.count, characters[index].isNumber {
            significandDigits += 1
            index += 1
        }
        if index < characters.count, characters[index] == "." {
            index += 1
            while index < characters.count, characters[index].isNumber {
                significandDigits += 1
                index += 1
            }
        }
        guard significandDigits > 0 else { return false }

        let significandEnd = index
        if index < characters.count, characters[index] == "e" || characters[index] == "E" {
            index += 1
            if index < characters.count, characters[index] == "+" || characters[index] == "-" { index += 1 }
            let exponentStart = index
            while index < characters.count, characters[index].isNumber { index += 1 }
            guard index > exponentStart else { return false }
        }
        guard index == characters.count else { return false }

        let digits = characters[..<significandEnd].filter(\.isNumber)
        let significantDigits = digits.drop(while: { $0 == "0" }).reversed().drop(while: { $0 == "0" })
        return significantDigits.count <= 38
    }

    private static func mutationUsage(_ p: AppDaemonChatTurnUsageValues) throws -> DaemonChatTurnUsageValues {
        let cost: Decimal?
        if p.hasCostDecimal {
            guard hasRepresentableDecimalPrecision(p.costDecimal),
                  let exactCost = Decimal(string: p.costDecimal, locale: Locale(identifier: "en_US_POSIX")),
                  !exactCost.isNaN else {
                throw invalidMutationValue("usage cost")
            }
            cost = exactCost
        } else if p.hasCost {
            guard p.cost.isFinite else { throw invalidMutationValue("usage cost") }
            cost = Decimal(p.cost)
            guard let cost, !cost.isNaN else { throw invalidMutationValue("usage cost") }
        } else {
            cost = nil
        }
        return DaemonChatTurnUsageValues(
            inputTokens: p.hasInputTokens ? Int(p.inputTokens) : nil,
            outputTokens: p.hasOutputTokens ? Int(p.outputTokens) : nil,
            thoughtTokens: p.hasThoughtTokens ? Int(p.thoughtTokens) : nil,
            cacheReadTokens: p.hasCacheReadTokens ? Int(p.cacheReadTokens) : nil,
            cacheWriteTokens: p.hasCacheWriteTokens ? Int(p.cacheWriteTokens) : nil,
            cost: cost, currency: p.hasCurrency ? p.currency : nil
        )
    }
}
#endif
