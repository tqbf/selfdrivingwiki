#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiDaemonGRPC
import WikiDaemonGRPCContract

extension GRPCStoreTransport {
    /// The caller supplies its original ULID and expected epoch. Do not mint a
    /// new stamp, retry, or fall back to another transport after submission.
    /// The daemon re-encodes the legacy DTO: its ledger payload digest can
    /// differ from the caller's digest of the original JSON bytes.
    static func sendMutation(
        _ operation: DaemonStoreOperation, store: DaemonStoreRequest, session: AppDaemonSessionClient
    ) async throws -> Data {
        guard store.operation == operation.rawValue, !store.wikiID.isEmpty, let stamp = store.stamp else {
            throw mutationInvalidRequest
        }
        let bytes = Data(stamp.requestID.utf8)
        let alphabet = Set("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8)
        guard bytes.count == 26, let first = bytes.first, first <= UInt8(ascii: "7"),
              bytes.allSatisfy(alphabet.contains) else { throw mutationInvalidRequest }
        let arm = try mutationRequest(operation, payload: store.payload)
        let reply = try await session.storeMutation(.with {
            $0.wikiID.value = store.wikiID
            $0.stamp.requestID = bytes
            $0.stamp.expectedEpoch = stamp.expectedEpoch
            $0.operation = arm
        })
        // StoreMutationReply has no wiki ID. The unary call scopes the reply
        // to the requested wiki; validate its arm and echoed stamp instead.
        return try mutationReply(operation, reply: reply, stamp: stamp)
    }

    private static var mutationInvalidRequest: AppDaemonFailure {
        .init(code: .invalidRequest, message: "Invalid StoreMutation request")
    }

    private static var mutationInvalidReply: AppDaemonFailure {
        .init(code: .storeUnexpected, message: "Invalid StoreMutation reply")
    }

    static func mutationRequest(
        _ operation: DaemonStoreOperation, payload: Data?
    ) throws -> AppDaemonStoreMutationRequest.OneOf_Operation {
        func decode<T: Decodable>(_ type: T.Type) throws -> T {
            guard let payload else { throw mutationInvalidRequest }
            do { return try JSONDecoder().decode(type, from: payload) }
            catch { throw mutationInvalidRequest }
        }
        switch operation {
        case .abandonWorkspace:
            let d = try decode(DaemonAbandonWorkspaceRequest.self)
            return .abandonWorkspace(.with { $0.id.value = d.id })
        case .addBytelessSource:
            let d = try decode(DaemonAddBytelessSourceRequest.self)
            return .addBytelessSource(.with {
                $0.filename = d.filename
                if let v = d.mimeType { $0.mimeType = v }
                $0.provenance = mutationProvenance(d.provenance)
                switch d.role { case .primary: $0.role = .primary; case .media: $0.role = .media }
            })
        case .appendLog:
            let d = try decode(DaemonAppendLogRequest.self)
            return .appendLog(.with {
                switch d.kind { case .ingest: $0.kind = .ingest; case .query: $0.kind = .query; case .lint: $0.kind = .lint }
                $0.title = d.title
                if let v = d.note { $0.note = v }
            })
        case .cancelUnclaimedPersistedChatTurn:
            let d = try decode(DaemonCancelUnclaimedPersistedChatTurnRequest.self)
            return .cancelUnclaimedPersistedChatTurn(.with { $0.chatID.value = d.chatID; $0.turnID.value = d.turnID })
        case .correctPageOKFVerification:
            let d = try decode(DaemonCorrectPageOKFVerificationRequest.self)
            return .correctPageOkfVerification(try .with {
                $0.versionID.value = d.versionID; $0.verificationID.value = d.verificationID
                $0.correctingVerifier = mutationVerifier(d.correctingVerifier)
                $0.correctedAt = .init(date: d.correctedAt)
                if let v = d.reason { $0.reason = try mutationReason(v) }
            })
        case .correctSourceMarkdownOKFVerification:
            let d = try decode(DaemonCorrectSourceMarkdownOKFVerificationRequest.self)
            return .correctSourceMarkdownOkfVerification(try .with {
                $0.versionID.value = d.versionID; $0.verificationID.value = d.verificationID
                $0.correctingVerifier = mutationVerifier(d.correctingVerifier)
                $0.correctedAt = .init(date: d.correctedAt)
                if let v = d.reason { $0.reason = try mutationReason(v) }
            })
        case .createBookmarkNode:
            let d = try decode(DaemonCreateBookmarkNodeRequest.self)
            return .createBookmarkNode(try .with {
                if let v = d.parentID { $0.parentID.value = v }
                $0.position = try mutationInteger(d.position)
                $0.content = mutationBookmark(d.content)
            })
        case .createChat:
            let d = try decode(DaemonCreateChatRequest.self)
            return .createChat(.with {
                switch d.kind { case .edit: $0.kind = .edit }
                $0.title = d.title
                if let v = d.modelProviderId { $0.modelProviderID.value = v }
                if let v = d.modelId { $0.modelID.value = v }
                if let v = d.configuredThinkingOptionID { $0.configuredThinkingOptionID.value = v }
                if let v = d.effectiveThinkingOptionID { $0.effectiveThinkingOptionID.value = v }
                $0.attachments = d.attachments.map(mutationAttachment)
            })
        case .createWorkspace:
            let d = try decode(DaemonCreateWorkspaceRequest.self)
            return .createWorkspace(.with {
                if let v = d.name { $0.name = v }
                if let v = d.activityID { $0.activityID.value = v }
            })
        case .deleteBookmarkNode:
            let d = try decode(DaemonDeleteBookmarkNodeRequest.self)
            return .deleteBookmarkNode(.with { $0.id.value = d.id })
        case .deleteChat:
            let d = try decode(DaemonDeleteChatRequest.self)
            return .deleteChat(.with { $0.id.value = d.id })
        case .deleteResources:
            let d = try decode(DaemonDeleteResourcesRequest.self)
            return .deleteResources(.with {
                $0.request.targets = d.request.targets.map(mutationDeletionTarget)
                switch d.request.linkPolicy { case .preserve: $0.request.linkPolicy = .preserve; case .unlink: $0.request.linkPolicy = .unlink }
            })
        case .ensureFetchActivity:
            let d = try decode(DaemonEnsureFetchActivityRequest.self)
            return .ensureFetchActivity(.with { $0.provenance = mutationProvenance(d.provenance) })
        case .finalizeStaleDrafts:
            let d = try decode(DaemonFinalizeStaleDraftsRequest.self)
            return .finalizeStaleDrafts(.with { $0.chatID.value = d.chatID })
        case .markFetchComplete:
            let d = try decode(DaemonMarkFetchCompleteRequest.self)
            return .markFetchComplete(.with {
                $0.sourceID.value = d.sourceID
                if let v = d.expectedContentVersionID { $0.expectedContentVersionID.value = v }
            })
        case .markPersistedChatTurnProviderSubmitted:
            let d = try decode(DaemonMarkPersistedChatTurnProviderSubmittedRequest.self)
            return .markPersistedChatTurnProviderSubmitted(.with {
                $0.chatID.value = d.chatID; $0.turnID.value = d.turnID; $0.claimID.value = d.claimID
                if let v = d.providerSessionID { $0.providerSessionID.value = v }
                $0.submittedAt = .init(date: d.submittedAt)
            })
        case .markSourceIngested:
            let d = try decode(DaemonMarkSourceIngestedRequest.self)
            return .markSourceIngested(.with { $0.id.value = d.id })
        case .moveBookmarkNode:
            let d = try decode(DaemonMoveBookmarkNodeRequest.self)
            return .moveBookmarkNode(try .with {
                $0.id.value = d.id
                if let v = d.toParentID { $0.toParentID.value = v }
                $0.position = try mutationInteger(d.position)
            })
        case .reapStaleWorkspaces:
            let d = try decode(DaemonReapStaleWorkspacesRequest.self)
            // Protobuf Duration permits at most 10,000 years in either direction.
            guard d.ttl.isFinite, abs(d.ttl) <= 315_576_000_000 else { throw mutationInvalidRequest }
            let seconds = d.ttl.rounded(.towardZero)
            let nanosPerSecond = 1_000_000_000.0
            let nanos = ((d.ttl - seconds) * nanosPerSecond).rounded(.towardZero)
            guard let s = Int64(exactly: seconds), let n = Int32(exactly: nanos) else { throw mutationInvalidRequest }
            return .reapStaleWorkspaces(.with { $0.ttl.seconds = s; $0.ttl.nanos = n })
        case .recordPageOKFVerification:
            let d = try decode(DaemonRecordPageOKFVerificationRequest.self)
            return .recordPageOkfVerification(try .with {
                $0.versionID.value = d.versionID; $0.verifier = mutationVerifier(d.verifier)
                $0.verifiedAt = .init(date: d.verifiedAt); $0.basis = try mutationBasis(d.basis)
                if let v = d.freshnessPolicy { $0.freshnessPolicy = mutationFreshness(v) }
            })
        case .recordSourceMarkdownOKFVerification:
            let d = try decode(DaemonRecordSourceMarkdownOKFVerificationRequest.self)
            return .recordSourceMarkdownOkfVerification(try .with {
                $0.versionID.value = d.versionID; $0.verifier = mutationVerifier(d.verifier)
                $0.verifiedAt = .init(date: d.verifiedAt); $0.basis = try mutationBasis(d.basis)
                if let v = d.freshnessPolicy { $0.freshnessPolicy = mutationFreshness(v) }
            })
        case .removeRendererSourcePresentation:
            let d = try decode(DaemonRemoveRendererSourcePresentationRequest.self)
            return .removeRendererSourcePresentation(.with { $0.sourceID.value = d.sourceID })
        case .renameBookmarkFolder:
            let d = try decode(DaemonRenameBookmarkFolderRequest.self)
            return .renameBookmarkFolder(.with { $0.id.value = d.id; $0.to = d.to })
        case .renameChat:
            let d = try decode(DaemonRenameChatRequest.self)
            return .renameChat(.with { $0.id.value = d.id; $0.to = d.to })
        case .renameSource:
            let d = try decode(DaemonRenameSourceRequest.self)
            return .renameSource(.with { $0.id.value = d.id; $0.to = d.to })
        case .repairMIME:
            let d = try decode(DaemonRepairMIMERequest.self)
            return .repairMime(.with { $0.dryRun = d.dryRun })
        case .replaceLinks:
            let d = try decode(DaemonReplaceLinksRequest.self)
            return .replaceLinks(.with { $0.pageID.value = d.pageID; $0.parsedLinks = d.parsedLinks.map(mutationLink) })
        case .restorePage:
            let d = try decode(DaemonRestorePageRequest.self)
            return .restorePage(.with { $0.pageID.value = d.pageID; $0.to.value = d.to })
        case .retargetBookmarkNode:
            let d = try decode(DaemonRetargetBookmarkNodeRequest.self)
            return .retargetBookmarkNode(.with { $0.id.value = d.id; $0.to = mutationBookmark(d.to) })
        case .revertPage:
            let d = try decode(DaemonRevertPageRequest.self)
            return .revertPage(.with { $0.pageID.value = d.pageID; $0.to.value = d.to })
        case .setActiveMarkdown:
            let d = try decode(DaemonSetActiveMarkdownRequest.self)
            return .setActiveMarkdown(.with { $0.sourceID.value = d.sourceID; $0.to.value = d.to })
        case .setChatAttachments:
            let d = try decode(DaemonSetChatAttachmentsRequest.self)
            return .setChatAttachments(.with { $0.chatID.value = d.chatID; $0.targets = d.targets.map(mutationAttachment) })
        case .setChatTitleIf:
            let d = try decode(DaemonSetChatTitleIfRequest.self)
            return .setChatTitleIf(.with { $0.chatID.value = d.chatID; $0.expectedTitle = d.expectedTitle; $0.title = d.title })
        case .setChatTitleIfEmpty:
            let d = try decode(DaemonSetChatTitleIfEmptyRequest.self)
            return .setChatTitleIfEmpty(.with { $0.chatID.value = d.chatID; $0.title = d.title })
        case .setPageOKFFreshness:
            let d = try decode(DaemonSetPageOKFFreshnessRequest.self)
            return .setPageOkfFreshness(.with {
                $0.versionID.value = d.versionID
                if let v = d.policy { $0.policy = mutationFreshness(v) }
            })
        case .setPageOKFStatus:
            let d = try decode(DaemonSetPageOKFStatusRequest.self)
            return .setPageOkfStatus(.with {
                $0.versionID.value = d.versionID
                if let v = d.status { $0.status = mutationStatus(v) }
            })
        case .setRendererSourcePreference:
            let d = try decode(DaemonSetRendererSourcePreferenceRequest.self)
            return .setRendererSourcePreference(.with {
                $0.sourceID.value = d.sourceID
                switch d.preference {
                case .exact(let v):
                    $0.preference.exact = .with { $0.packageID = v.packageID; $0.version = v.version; $0.registrationID = v.registrationID }
                case .logical(let v):
                    $0.preference.logical = .with { $0.packageID = v.packageID; $0.registrationID = v.registrationID }
                }
            })
        case .setRendererSourcePresentation:
            let d = try decode(DaemonSetRendererSourcePresentationRequest.self)
            return .setRendererSourcePresentation(.with {
                $0.sourceID.value = d.sourceID
                switch d.presentation { case .source: $0.presentation = .source; case .rendered: $0.presentation = .rendered; case .split: $0.presentation = .split }
            })
        case .setSourceDisplayName:
            let d = try decode(DaemonSetSourceDisplayNameRequest.self)
            return .setSourceDisplayName(.with { $0.id.value = d.id; $0.displayName = d.displayName })
        case .setSourceMarkdownOKFFreshness:
            let d = try decode(DaemonSetSourceMarkdownOKFFreshnessRequest.self)
            return .setSourceMarkdownOkfFreshness(.with {
                $0.versionID.value = d.versionID
                if let v = d.policy { $0.policy = mutationFreshness(v) }
            })
        case .setSourceMarkdownOKFStatus:
            let d = try decode(DaemonSetSourceMarkdownOKFStatusRequest.self)
            return .setSourceMarkdownOkfStatus(.with {
                $0.versionID.value = d.versionID
                if let v = d.status { $0.status = mutationStatus(v) }
            })
        case .updateChatAcpSessionId:
            let d = try decode(DaemonUpdateChatAcpSessionIdRequest.self)
            return .updateChatAcpSessionID(.with {
                $0.chatID.value = d.chatID
                if let v = d.acpSessionId { $0.acpSessionID.value = v }
            })
        case .updateChatModelAndThinkingSelection:
            let d = try decode(DaemonUpdateChatModelAndThinkingSelectionRequest.self)
            return .updateChatModelAndThinkingSelection(.with {
                $0.chatID.value = d.chatID
                if let v = d.providerID { $0.providerID.value = v }
                if let v = d.modelID { $0.modelID.value = v }
                if let v = d.configuredThinkingID { $0.configuredThinkingID.value = v }
                if let v = d.effectiveThinkingID { $0.effectiveThinkingID.value = v }
            })
        case .updateChatModelOverride:
            let d = try decode(DaemonUpdateChatModelOverrideRequest.self)
            return .updateChatModelOverride(.with {
                $0.id.value = d.id
                if let v = d.providerId { $0.providerID.value = v }
                if let v = d.modelId { $0.modelID.value = v }
            })
        case .updateMessageSummary:
            let d = try decode(DaemonUpdateMessageSummaryRequest.self)
            return .updateMessageSummary(.with {
                $0.chatID.value = d.chatID; $0.cursor.rawValue = d.cursor.rawValue; $0.summary = d.summary
                switch d.kind { case .defaultTruncation: $0.kind = .default; case .model: $0.kind = .model }
            })
        case .updatePersistedChatTurnUsage:
            let d = try decode(DaemonUpdatePersistedChatTurnUsageRequest.self)
            return .updatePersistedChatTurnUsage(try .with {
                $0.chatID.value = d.chatID; $0.turnID.value = d.turnID; $0.claimID.value = d.claimID
                $0.usage = try mutationUsage(d.usage)
            })
        case .workspaceMerge:
            let d = try decode(DaemonWorkspaceMergeRequest.self)
            return .workspaceMerge(.with { $0.workspaceID.value = d.workspaceID })
        case .workspaceRefresh:
            let d = try decode(DaemonWorkspaceRefreshRequest.self)
            return .workspaceRefresh(.with { $0.workspaceID.value = d.workspaceID })
        case .workspaceResolveConflict:
            let d = try decode(DaemonWorkspaceResolveConflictRequest.self)
            return .workspaceResolveConflict(.with { $0.workspaceID.value = d.workspaceID; $0.pageID.value = d.pageID; $0.body = d.body })
        case .workspaceRetryMerge:
            let d = try decode(DaemonWorkspaceRetryMergeRequest.self)
            return .workspaceRetryMerge(.with { $0.workspaceID.value = d.workspaceID })
        default: throw mutationInvalidRequest
        }
    }

    private static func mutationInteger<T: FixedWidthInteger, U: BinaryInteger>(_ value: U) throws -> T {
        guard let result = T(exactly: value) else { throw mutationInvalidRequest }
        return result
    }

    private static func mutationProvenance(_ d: DaemonSourceProvenance) -> AppDaemonSourceProvenance {
        .with {
            $0.agentName = d.agentName; $0.agentKind = d.agentKind; $0.activityKind = d.activityKind
            if let v = d.agentVersion { $0.agentVersion = v }
            if let v = d.plan { $0.plan = v }
            if let v = d.externalRef { $0.externalRef = v }
            if let v = d.externalIdentity { $0.externalIdentity = v }
        }
    }

    private static func mutationBookmark(_ d: DaemonBookmarkContent) -> AppDaemonBookmarkContent {
        .with {
            switch d {
            case .folder(let label): $0.folderLabel = label
            case .page(let id): $0.page.value = id
            case .source(let id): $0.source.value = id
            case .chat(let id): $0.chat.value = id
            }
        }
    }

    private static func mutationAttachment(_ d: DaemonChatAttachmentTarget) -> AppDaemonChatAttachmentTarget {
        .with {
            switch d {
            case .page(let id): $0.page.value = id
            case .source(let id): $0.source.value = id
            case .chat(let id): $0.chat.value = id
            }
        }
    }

    private static func mutationDeletionTarget(_ d: DaemonResourceDeletionTarget) -> AppDaemonResourceDeletionTarget {
        .with {
            switch d {
            case .page(let id): $0.page.value = id
            case .source(let id): $0.source.value = id
            }
        }
    }

    private static func mutationLink(_ d: DaemonParsedLink) -> AppDaemonParsedLink {
        .with {
            switch d.linkType { case .page: $0.linkType = .page; case .source: $0.linkType = .source; case .chat: $0.linkType = .chat }
            $0.target = d.target; $0.linkText = d.linkText; $0.isEmbed = d.isEmbed
            if let v = d.fragment { $0.fragment = v }
            if let v = d.versionPin { $0.versionPin = v }
        }
    }

    private static func mutationVerifier(_ d: DaemonOKFVerifierIdentity) -> AppDaemonOKFVerifierIdentity {
        .with {
            switch d.kind { case .human: $0.kind = .human; case .process: $0.kind = .process; case .producer: $0.kind = .producer }
            $0.rawValue = d.rawValue; $0.name = d.name
            if let v = d.version { $0.version = v }
        }
    }

    private static func mutationReason(_ d: DaemonOKFVerificationCorrectionReason) throws -> AppDaemonOKFVerificationCorrectionReason {
        try .with { $0.version = try mutationInteger(d.version); $0.reason = d.reason }
    }

    private static func mutationBasis(_ d: DaemonOKFVerificationBasis) throws -> AppDaemonOKFVerificationBasis {
        try .with {
            $0.version = try mutationInteger(d.version)
            switch d.kind {
            case .humanReview: $0.kind = .humanReview
            case .sourceChecked: $0.kind = .sourceChecked
            case .externalRevalidation: $0.kind = .externalRevalidation
            }
            $0.evidence = d.evidence.map { reference in
                .with {
                    switch reference {
                    case .source(let id): $0.source.value = id
                    case .external(let url): $0.externalURL = url
                    }
                }
            }
            if let v = d.note { $0.note = v }
        }
    }

    private static func mutationFreshness(_ d: DaemonOKFFreshnessPolicy) -> AppDaemonOKFFreshnessPolicy {
        .with {
            switch d {
            case .fixed(let date): $0.fixed = .init(date: date)
            case .ttl(let seconds, let anchor):
                $0.ttl.seconds = seconds
                switch anchor {
                case .generated: $0.ttl.anchor.generated = .init()
                case .verification(let id): $0.ttl.anchor.verification.value = id
                case .recordedVerification: $0.ttl.anchor.recordedVerification = .init()
                }
            }
        }
    }

    private static func mutationStatus(_ d: DaemonOKFConceptStatus) -> AppDaemonOKFConceptStatus {
        switch d { case .draft: .draft; case .stable: .stable; case .deprecated: .deprecated }
    }

    private static func mutationUsage(_ d: DaemonChatTurnUsageValues) throws -> AppDaemonChatTurnUsageValues {
        try .with {
            if let v = d.inputTokens { $0.inputTokens = try mutationInteger(v) }
            if let v = d.outputTokens { $0.outputTokens = try mutationInteger(v) }
            if let v = d.thoughtTokens { $0.thoughtTokens = try mutationInteger(v) }
            if let v = d.cacheReadTokens { $0.cacheReadTokens = try mutationInteger(v) }
            if let v = d.cacheWriteTokens { $0.cacheWriteTokens = try mutationInteger(v) }
            if let v = d.cost {
                guard !v.isNaN else { throw mutationInvalidRequest }
                $0.costDecimal = NSDecimalNumber(decimal: v).stringValue
            }
            if let v = d.currency { $0.currency = v }
        }
    }

    static func mutationReply(
        _ operation: DaemonStoreOperation, reply: AppDaemonStoreMutationReply, stamp: DaemonMutationStamp
    ) throws -> Data {
        func encode<T: Encodable>(
            _ wire: AppDaemonMutationOutcome?, _ changes: [AppDaemonResourceChange],
            _ make: (DaemonMutationOutcome, [DaemonResourceChangeEvent]) throws -> T
        ) throws -> Data {
            guard let wire, wire.hasStamp, wire.stamp.requestID == Data(stamp.requestID.utf8),
                  wire.stamp.expectedEpoch == stamp.expectedEpoch else { throw mutationInvalidReply }
            let status: DaemonOutcomeStatus
            switch wire.status {
            case .committed: status = .committed
            case .joined: status = .joined
            case .outcomeUnknown:
                // A reply may not contain a result when the commit is unknown.
                // Surface the typed failure before inspecting result fields.
                throw AppDaemonFailure(code: .outcomeUnknown, message: "Store mutation outcome is unknown; do not replay")
            default: throw mutationInvalidReply
            }
            let value = try make(.init(stamp: stamp, status: status), changes.map(mutationEvent))
            do { return try JSONEncoder().encode(value) }
            catch { throw mutationInvalidReply }
        }
        switch (operation, reply.operation) {
        case (.abandonWorkspace, .abandonWorkspace(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonAbandonWorkspaceReply.init)
        case (.addBytelessSource, .addBytelessSource(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events) { outcome, events in
                guard r.hasSource else { throw mutationInvalidReply }
                return DaemonAddBytelessSourceReply(source: try mutationSource(r.source), outcome: outcome, events: events)
            }
        case (.appendLog, .appendLog(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events) { outcome, events in
                guard r.hasEntry else { throw mutationInvalidReply }
                return DaemonAppendLogReply(entry: try mutationLog(r.entry), outcome: outcome, events: events)
            }
        case (.cancelUnclaimedPersistedChatTurn, .cancelUnclaimedPersistedChatTurn(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events) { outcome, events in
                DaemonCancelUnclaimedPersistedChatTurnReply(turn: r.hasTurn ? try mutationTurn(r.turn) : nil, outcome: outcome, events: events)
            }
        case (.correctPageOKFVerification, .correctPageOkfVerification(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonCorrectPageOKFVerificationReply.init)
        case (.correctSourceMarkdownOKFVerification, .correctSourceMarkdownOkfVerification(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonCorrectSourceMarkdownOKFVerificationReply.init)
        case (.createBookmarkNode, .createBookmarkNode(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events) { outcome, events in
                guard r.hasNode else { throw mutationInvalidReply }
                return DaemonCreateBookmarkNodeReply(node: try mutationNode(r.node), outcome: outcome, events: events)
            }
        case (.createChat, .createChat(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events) { outcome, events in
                guard r.hasChat else { throw mutationInvalidReply }
                return DaemonCreateChatReply(chat: try mutationChat(r.chat), outcome: outcome, events: events)
            }
        case (.createWorkspace, .createWorkspace(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events) { outcome, events in
                guard r.hasWorkspaceID else { throw mutationInvalidReply }
                return DaemonCreateWorkspaceReply(workspaceID: r.workspaceID.value, outcome: outcome, events: events)
            }
        case (.deleteBookmarkNode, .deleteBookmarkNode(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonDeleteBookmarkNodeReply.init)
        case (.deleteChat, .deleteChat(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonDeleteChatReply.init)
        case (.deleteResources, .deleteResources(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events) { outcome, events in
                guard r.hasResult else { throw mutationInvalidReply }
                return DaemonDeleteResourcesReply(result: try mutationDeletion(r.result), outcome: outcome, events: events)
            }
        case (.ensureFetchActivity, .ensureFetchActivity(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events) { outcome, events in
                guard r.hasActivityID else { throw mutationInvalidReply }
                return DaemonEnsureFetchActivityReply(activityID: r.activityID.value, outcome: outcome, events: events)
            }
        case (.finalizeStaleDrafts, .finalizeStaleDrafts(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonFinalizeStaleDraftsReply.init)
        case (.markFetchComplete, .markFetchComplete(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events) { outcome, events in
                DaemonMarkFetchCompleteReply(didAdvance: r.hasDidAdvance ? r.didAdvance : nil, outcome: outcome, events: events)
            }
        case (.markPersistedChatTurnProviderSubmitted, .markPersistedChatTurnProviderSubmitted(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events) { outcome, events in
                guard r.hasTurn else { throw mutationInvalidReply }
                return DaemonMarkPersistedChatTurnProviderSubmittedReply(turn: try mutationTurn(r.turn), outcome: outcome, events: events)
            }
        case (.markSourceIngested, .markSourceIngested(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonMarkSourceIngestedReply.init)
        case (.moveBookmarkNode, .moveBookmarkNode(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonMoveBookmarkNodeReply.init)
        case (.reapStaleWorkspaces, .reapStaleWorkspaces(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events) { outcome, events in
                guard let count = Int(exactly: r.reapedCount) else { throw mutationInvalidReply }
                return DaemonReapStaleWorkspacesReply(reapedCount: count, outcome: outcome, events: events)
            }
        case (.recordPageOKFVerification, .recordPageOkfVerification(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events) { outcome, events in
                guard r.hasVerificationID else { throw mutationInvalidReply }
                return DaemonRecordPageOKFVerificationReply(verificationID: r.verificationID.value, outcome: outcome, events: events)
            }
        case (.recordSourceMarkdownOKFVerification, .recordSourceMarkdownOkfVerification(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events) { outcome, events in
                guard r.hasVerificationID else { throw mutationInvalidReply }
                return DaemonRecordSourceMarkdownOKFVerificationReply(verificationID: r.verificationID.value, outcome: outcome, events: events)
            }
        case (.removeRendererSourcePresentation, .removeRendererSourcePresentation(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonRemoveRendererSourcePresentationReply.init)
        case (.renameBookmarkFolder, .renameBookmarkFolder(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonRenameBookmarkFolderReply.init)
        case (.renameChat, .renameChat(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonRenameChatReply.init)
        case (.renameSource, .renameSource(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonRenameSourceReply.init)
        case (.repairMIME, .repairMime(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events) { outcome, events in
                guard r.hasReport else { throw mutationInvalidReply }
                return DaemonRepairMIMEReply(report: try mutationMIME(r.report), outcome: outcome, events: events)
            }
        case (.replaceLinks, .replaceLinks(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonReplaceLinksReply.init)
        case (.restorePage, .restorePage(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events) { outcome, events in
                guard r.hasVersionID else { throw mutationInvalidReply }
                return DaemonRestorePageReply(versionID: r.versionID.value, outcome: outcome, events: events)
            }
        case (.retargetBookmarkNode, .retargetBookmarkNode(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonRetargetBookmarkNodeReply.init)
        case (.revertPage, .revertPage(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonRevertPageReply.init)
        case (.setActiveMarkdown, .setActiveMarkdown(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonSetActiveMarkdownReply.init)
        case (.setChatAttachments, .setChatAttachments(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonSetChatAttachmentsReply.init)
        case (.setChatTitleIf, .setChatTitleIf(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events) { DaemonSetChatTitleIfReply(didWrite: r.didWrite, outcome: $0, events: $1) }
        case (.setChatTitleIfEmpty, .setChatTitleIfEmpty(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events) { DaemonSetChatTitleIfEmptyReply(didWrite: r.didWrite, outcome: $0, events: $1) }
        case (.setPageOKFFreshness, .setPageOkfFreshness(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonSetPageOKFFreshnessReply.init)
        case (.setPageOKFStatus, .setPageOkfStatus(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonSetPageOKFStatusReply.init)
        case (.setRendererSourcePreference, .setRendererSourcePreference(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonSetRendererSourcePreferenceReply.init)
        case (.setRendererSourcePresentation, .setRendererSourcePresentation(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonSetRendererSourcePresentationReply.init)
        case (.setSourceDisplayName, .setSourceDisplayName(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonSetSourceDisplayNameReply.init)
        case (.setSourceMarkdownOKFFreshness, .setSourceMarkdownOkfFreshness(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonSetSourceMarkdownOKFFreshnessReply.init)
        case (.setSourceMarkdownOKFStatus, .setSourceMarkdownOkfStatus(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonSetSourceMarkdownOKFStatusReply.init)
        case (.updateChatAcpSessionId, .updateChatAcpSessionID(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonUpdateChatAcpSessionIdReply.init)
        case (.updateChatModelAndThinkingSelection, .updateChatModelAndThinkingSelection(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonUpdateChatModelAndThinkingSelectionReply.init)
        case (.updateChatModelOverride, .updateChatModelOverride(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonUpdateChatModelOverrideReply.init)
        case (.updateMessageSummary, .updateMessageSummary(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonUpdateMessageSummaryReply.init)
        case (.updatePersistedChatTurnUsage, .updatePersistedChatTurnUsage(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events) { outcome, events in
                guard r.hasTurn else { throw mutationInvalidReply }
                return DaemonUpdatePersistedChatTurnUsageReply(turn: try mutationTurn(r.turn), outcome: outcome, events: events)
            }
        case (.workspaceMerge, .workspaceMerge(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events) { DaemonWorkspaceMergeReply(mergedPageIDs: r.mergedPageIds.map(\.value), outcome: $0, events: $1) }
        case (.workspaceRefresh, .workspaceRefresh(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonWorkspaceRefreshReply.init)
        case (.workspaceResolveConflict, .workspaceResolveConflict(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonWorkspaceResolveConflictReply.init)
        case (.workspaceRetryMerge, .workspaceRetryMerge(let r)):
            return try encode(r.hasOutcome ? r.outcome : nil, r.events, DaemonWorkspaceRetryMergeReply.init)
        default: throw mutationInvalidReply
        }
    }

    private static func mutationEvent(_ r: AppDaemonResourceChange) throws -> DaemonResourceChangeEvent {
        let change: String
        switch r.kind {
        case .created: change = "created"
        case .updated: change = "updated"
        case .deleted: change = "deleted"
        default: throw mutationInvalidReply
        }
        let kind: String?
        let id: String
        switch r.target {
        case .page(let v) where v.hasID: (kind, id) = ("page", v.id.value)
        case .source(let v) where v.hasID: (kind, id) = ("source", v.id.value)
        case .chat(let v) where v.hasID: (kind, id) = ("chat", v.id.value)
        case .bookmark(let v) where v.hasID: (kind, id) = ("bookmark", v.id.value)
        case .log(let v) where v.hasID: (kind, id) = ("log", v.id.value)
        case .systemPrompt(let v): (kind, id) = ("systemPrompt", v.legacyID)
        case .wikiIndex(let v): (kind, id) = ("wikiIndex", v.legacyID)
        case .strategy(let v): (kind, id) = ("strategy", v.legacyID)
        case .legacyUnclassified(let v): (kind, id) = (nil, v.id)
        default: throw mutationInvalidReply
        }
        return .init(kind: kind, id: id, change: change, seq: r.seq)
    }

    private static func mutationLog(_ r: AppDaemonLogEntry) throws -> DaemonLogEntry {
        guard r.hasID, r.hasTimestamp else { throw mutationInvalidReply }
        let kind: DaemonLogEntry.Kind
        switch r.kind {
        case .ingest: kind = .ingest
        case .query: kind = .query
        case .lint: kind = .lint
        default: throw mutationInvalidReply
        }
        return .init(id: r.id.value, timestamp: r.timestamp.date, kind: kind, title: r.title, note: r.hasNote ? r.note : nil)
    }

    private static func mutationNode(_ r: AppDaemonBookmarkNode) throws -> DaemonBookmarkNode {
        guard r.hasID, r.hasContent, r.hasCreatedAt, r.hasUpdatedAt,
              let position = Int(exactly: r.position) else { throw mutationInvalidReply }
        let content: DaemonBookmarkContent
        switch r.content.content {
        case .folderLabel(let label): content = .folder(label: label)
        case .page(let id): content = .page(id: id.value)
        case .source(let id): content = .source(id: id.value)
        case .chat(let id): content = .chat(id: id.value)
        case nil: throw mutationInvalidReply
        }
        return .init(id: r.id.value, parentID: r.hasParentID ? r.parentID.value : nil, position: position,
                     content: content, createdAt: r.createdAt.date, updatedAt: r.updatedAt.date)
    }

    private static func mutationDeletion(_ r: AppDaemonResourceDeletionResult) throws -> DaemonResourceDeletionResult {
        let targets: [DaemonResourceDeletionTarget] = try r.deletedTargets.map {
            switch $0.target {
            case .page(let id): .page(id: id.value)
            case .source(let id): .source(id: id.value)
            case nil: throw mutationInvalidReply
            }
        }
        guard let count = Int(exactly: r.incomingLinkCount) else { throw mutationInvalidReply }
        return .init(deletedTargets: targets, rewrittenPageIDs: r.rewrittenPageIds.map(\.value),
                     removedBookmarkIDs: r.removedBookmarkIds, incomingLinkCount: count)
    }

    private static func mutationSource(_ r: AppDaemonSourceSummary) throws -> DaemonSourceSummary {
        guard r.hasID, r.hasCreatedAt, r.hasUpdatedAt,
              let size = Int(exactly: r.byteSize), let version = Int(exactly: r.version) else { throw mutationInvalidReply }
        let role: String
        switch r.role {
        case .primary: role = "primary"
        case .media: role = "media"
        default: throw mutationInvalidReply
        }
        return .init(id: r.id.value, filename: r.filename, ext: r.ext, mimeType: r.hasMimeType ? r.mimeType : nil,
                     byteSize: size, createdAt: r.createdAt.date, updatedAt: r.updatedAt.date, version: version,
                     externalItemKey: r.hasExternalItemKey ? r.externalItemKey : nil,
                     externalItemTitle: r.hasExternalItemTitle ? r.externalItemTitle : nil,
                     displayName: r.hasDisplayName ? r.displayName : nil, role: role)
    }

    private static func mutationChat(_ r: AppDaemonChatSummary) throws -> DaemonChatSummary {
        guard r.hasID, r.hasCreatedAt, r.hasUpdatedAt, r.kind == .edit,
              let count = Int(exactly: r.messageCount) else { throw mutationInvalidReply }
        return .init(id: r.id.value, kind: .edit, title: r.title, createdAt: r.createdAt.date,
                     updatedAt: r.updatedAt.date, messageCount: count,
                     acpSessionId: r.hasAcpSessionID ? r.acpSessionID.value : nil,
                     modelProviderId: r.hasModelProviderID ? r.modelProviderID.value : nil,
                     modelId: r.hasModelID ? r.modelID.value : nil,
                     configuredThinkingOptionID: r.hasConfiguredThinkingOptionID ? r.configuredThinkingOptionID.value : nil,
                     effectiveThinkingOptionID: r.hasEffectiveThinkingOptionID ? r.effectiveThinkingOptionID.value : nil)
    }

    private static func mutationTurn(_ r: AppDaemonPersistedChatTurn) throws -> DaemonPersistedChatTurn {
        guard r.hasChatID, r.hasSubmission, r.hasUsage, let ordinal = Int(exactly: r.ordinal) else { throw mutationInvalidReply }
        let state: DaemonChatTurnPersistenceState
        switch r.state {
        case .queued: state = .queued
        case .claimed: state = .claimed
        case .providerSubmitted: state = .providerSubmitted
        case .completed: state = .completed
        case .cancelled: state = .cancelled
        case .failed: state = .failed
        default: throw mutationInvalidReply
        }
        let s = r.submission
        guard s.hasCommandID, s.hasTurnID, s.hasSubmittedAt else { throw mutationInvalidReply }
        let references: [DaemonChatContextReference] = try s.contextReferences.map {
            switch $0.reference {
            case .page(let id): .page(id: id.value)
            case .source(let id): .source(id: id.value)
            case .chat(let id): .chat(id: id.value)
            case nil: throw mutationInvalidReply
            }
        }
        let submission = DaemonChatTurnSubmission(commandID: s.commandID.value, turnID: s.turnID.value,
            userText: s.userText, contextReferences: references, submittedAt: s.submittedAt.date)
        return .init(chatID: r.chatID.value, ordinal: ordinal, submission: submission,
                     editedAt: r.hasEditedAt ? r.editedAt.date : nil, state: state,
                     claimID: r.hasClaimID ? r.claimID.value : nil, claimedAt: r.hasClaimedAt ? r.claimedAt.date : nil,
                     providerSubmittedAt: r.hasProviderSubmittedAt ? r.providerSubmittedAt.date : nil,
                     providerSessionID: r.hasProviderSessionID ? r.providerSessionID.value : nil,
                     terminalMessage: r.hasTerminalMessage ? r.terminalMessage : nil,
                     providerID: r.hasProviderID ? r.providerID.value : nil, modelID: r.hasModelID ? r.modelID.value : nil,
                     finishedAt: r.hasFinishedAt ? r.finishedAt.date : nil, usage: try mutationTurnUsage(r.usage))
    }

    private static func mutationTurnUsage(_ r: AppDaemonChatTurnUsageValues) throws -> DaemonChatTurnUsageValues {
        let cost: Decimal?
        if r.hasCostDecimal {
            guard r.costDecimal.wholeMatch(of: /[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?/) != nil,
                  let value = Decimal(string: r.costDecimal, locale: Locale(identifier: "en_US_POSIX")), !value.isNaN else {
                throw mutationInvalidReply
            }
            cost = value
        } else if r.hasCost {
            guard r.cost.isFinite,
                  let value = Decimal(string: String(r.cost), locale: Locale(identifier: "en_US_POSIX")), !value.isNaN else {
                throw mutationInvalidReply
            }
            cost = value
        } else {
            cost = nil
        }
        return .init(inputTokens: r.hasInputTokens ? Int(r.inputTokens) : nil,
                     outputTokens: r.hasOutputTokens ? Int(r.outputTokens) : nil,
                     thoughtTokens: r.hasThoughtTokens ? Int(r.thoughtTokens) : nil,
                     cacheReadTokens: r.hasCacheReadTokens ? Int(r.cacheReadTokens) : nil,
                     cacheWriteTokens: r.hasCacheWriteTokens ? Int(r.cacheWriteTokens) : nil,
                     cost: cost, currency: r.hasCurrency ? r.currency : nil)
    }

    private static func mutationMIME(_ r: AppDaemonMIMERepairReport) throws -> DaemonMIMERepairReport {
        let items: [DaemonMIMERepairItem] = try r.items.map { item in
            guard item.hasSourceID, item.hasSourceVersionID, item.hasDetection else { throw mutationInvalidReply }
            let nullState: DaemonMIMERepairNullState
            switch item.nullState {
            case .sourceOnly: nullState = .sourceOnly
            case .versionOnly: nullState = .activeVersionOnly
            case .both: nullState = .both
            case .neither: nullState = .neither
            default: throw mutationInvalidReply
            }
            let status: DaemonMIMERepairStatus
            switch item.status {
            case .detectorRepair: status = .detectorRepair
            case .packageAliasNormalization: status = .packageAliasNormalization
            case .canonicalNoOp: status = .canonicalNoOp
            case .conflict: status = .conflict
            case .ambiguity: status = .ambiguity
            case .byteless: status = .byteless
            case .inconclusive: status = .inconclusive
            default: throw mutationInvalidReply
            }
            return .init(sourceID: item.sourceID.value, sourceVersionID: item.sourceVersionID.rawValue,
                         filename: item.filename, nullState: nullState,
                         oldSourceMIMEType: item.hasOldSourceMimeType ? item.oldSourceMimeType : nil,
                         oldVersionMIMEType: item.hasOldVersionMimeType ? item.oldVersionMimeType : nil,
                         newMIMEType: item.hasNewMimeType ? item.newMimeType : nil,
                         detection: try mutationDetection(item.detection), status: status, updated: item.updated)
        }
        return .init(scannedCount: Int(r.scannedCount), repairableCount: Int(r.repairableCount),
                     updatedCount: Int(r.updatedCount), skippedBytelessCount: Int(r.skippedBytelessCount),
                     skippedInconclusiveCount: Int(r.skippedInconclusiveCount), applied: r.applied, items: items)
    }

    private static func mutationDetection(_ r: AppDaemonContentTypeDetectionResult) throws -> DaemonContentTypeDetectionResult {
        let conflicts: [DaemonContentTypeConflict] = try r.conflicts.map { conflict in
            guard conflict.hasConflictingEvidence else { throw mutationInvalidReply }
            let kind: DaemonContentTypeConflictKind
            switch conflict.kind {
            case .disagreement: kind = .disagreement
            case .trustedGeneratedMismatch: kind = .trustedGeneratedMismatch
            default: throw mutationInvalidReply
            }
            return .init(kind: kind, chosenMIMEType: conflict.chosenMimeType,
                         conflictingEvidence: try mutationEvidence(conflict.conflictingEvidence))
        }
        let artifact: DaemonContentArtifactKind?
        if r.hasStructuredArtifactKind {
            guard let kind = DaemonContentArtifactKind(rawValue: r.structuredArtifactKind) else { throw mutationInvalidReply }
            artifact = kind
        } else {
            artifact = nil
        }
        return .init(normalizedMIMEType: r.hasNormalizedMimeType ? r.normalizedMimeType : nil,
                     evidence: try r.evidence.map(mutationEvidence),
                     confidence: r.hasConfidence ? try mutationConfidence(r.confidence) : nil,
                     conflicts: conflicts, structuredArtifactKind: artifact)
    }

    private static func mutationEvidence(_ r: AppDaemonContentTypeEvidence) throws -> DaemonContentTypeEvidence {
        let origin: DaemonContentTypeEvidenceOrigin
        switch r.origin {
        case .binarySignature: origin = .binarySignature
        case .structuredBytes: origin = .structuredBytes
        case .utf8Text: origin = .utf8Text
        case .httpResponse: origin = .httpResponse
        case .trustedGenerated: origin = .trustedGenerated
        case .uti: origin = .uti
        case .filenameExtension: origin = .filenameExtension
        default: throw mutationInvalidReply
        }
        return .init(origin: origin, mimeType: r.mimeType, confidence: try mutationConfidence(r.confidence),
                     detail: r.hasDetail ? r.detail : nil)
    }

    private static func mutationConfidence(_ value: AppDaemonContentTypeConfidence) throws -> DaemonContentTypeConfidence {
        switch value {
        case .fallback: .fallback
        case .declared: .declared
        case .probable: .probable
        case .high: .high
        default: throw mutationInvalidReply
        }
    }
}
#endif
