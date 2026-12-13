#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiDaemonGRPC
import WikiDaemonGRPCContract

extension GRPCStoreTransport {
    // Pass the admitted session from send(_:sinkRegistrationID:).
    private static func small<Result>(
        _ session: AppDaemonSessionClient, _ wikiID: String,
        _ operation: AppDaemonStoreSmallRequest.OneOf_Operation,
        stamp: AppDaemonMutationStamp? = nil,
        decode: (AppDaemonStoreSmallReply.OneOf_Operation) throws -> Result
    ) async throws -> Result {
        let reply = try await session.storeSmall(.with {
            $0.wikiID.value = wikiID
            $0.operation = operation
            if let stamp { $0.stamp = stamp }
        })
        guard reply.hasWikiID, reply.wikiID.value == wikiID, let arm = reply.operation else {
            throw smallReplyError
        }
        return try decode(arm)
    }

    private static var smallReplyError: AppDaemonFailure {
        .init(code: .storeUnexpected, message: "Invalid StoreSmall reply")
    }

    private static func smallRequestError(_ message: String) -> AppDaemonFailure {
        .init(code: .invalidRequest, message: message)
    }

    private static func smallInteger<From: BinaryInteger, To: FixedWidthInteger>(
        _ value: From, as: To.Type, failure: @autoclosure () -> AppDaemonFailure
    ) throws -> To {
        guard let result = To(exactly: value) else { throw failure() }
        return result
    }

    static func activeExtractionProvenance(_ input: DaemonActiveExtractionProvenanceRequest, wikiID: String, session: AppDaemonSessionClient) async throws -> DaemonActiveExtractionProvenanceReply {
        try await small(session, wikiID, .activeExtractionProvenance(.with { $0.sourceID.value = input.sourceID })) {
            guard case .activeExtractionProvenance(let reply) = $0 else { throw smallReplyError }
            return .init(provenance: reply.hasProvenance ? try extractionProvenance(reply.provenance) : nil)
        }
    }

    static func chatUsageSummary(_ input: DaemonChatUsageSummaryRequest, wikiID: String, session: AppDaemonSessionClient) async throws -> DaemonChatUsageSummaryReply {
        try await small(session, wikiID, .chatUsageSummary(.with { $0.chatID.value = input.chatID })) {
            guard case .chatUsageSummary(let reply) = $0, reply.hasSummary else { throw smallReplyError }
            let value = reply.summary
            return .init(summary: .init(
                latestTurn: value.hasLatestTurn ? try chatTurnUsage(value.latestTurn) : nil,
                inputTokens: Int(value.inputTokens), outputTokens: Int(value.outputTokens),
                thoughtTokens: Int(value.thoughtTokens), cacheReadTokens: Int(value.cacheReadTokens),
                cacheWriteTokens: Int(value.cacheWriteTokens),
                cost: value.hasCost ? try smallCost(value.cost) : nil,
                currency: value.hasCurrency ? value.currency : nil))
        }
    }

    static func getChat(_ input: DaemonGetChatRequest, wikiID: String, session: AppDaemonSessionClient) async throws -> DaemonGetChatReply {
        try await small(session, wikiID, .getChat(.with { $0.id.value = input.id })) {
            guard case .getChat(let reply) = $0, reply.hasChat else { throw smallReplyError }
            return .init(chat: try smallChatSummary(reply.chat))
        }
    }

    static func getWikiStrategyState(_: DaemonGetWikiStrategyStateRequest, wikiID: String, session: AppDaemonSessionClient) async throws -> DaemonGetWikiStrategyStateReply {
        try await small(session, wikiID, .getWikiStrategyState(.init())) {
            guard case .getWikiStrategyState(let reply) = $0, reply.hasState else { throw smallReplyError }
            let state = reply.state
            let strategy = state.strategy
            if state.hasStrategy, (!strategy.hasRevision || !strategy.hasUpdatedAt) { throw smallReplyError }
            return .init(state: .init(strategy: state.hasStrategy ? .init(
                name: strategy.name, instructions: strategy.instructions,
                revision: strategy.revision.rawValue, updatedAt: strategy.updatedAt.date) : nil,
                revision: state.hasRevision ? state.revision.rawValue : nil))
        }
    }

    static func pageOKFMetadata(_ input: DaemonPageOKFMetadataRequest, wikiID: String, session: AppDaemonSessionClient) async throws -> DaemonPageOKFMetadataReply {
        try await small(session, wikiID, .pageOkfMetadata(.with {
            $0.versionID = input.versionID
            $0.includeCorrected = input.includeCorrected
        })) {
            guard case .pageOkfMetadata(let reply) = $0 else { throw smallReplyError }
            guard reply.hasMetadata else { return .init(metadata: nil) }
            let value = reply.metadata
            guard value.hasPageID, value.hasVersionID else { throw smallReplyError }
            return .init(metadata: .init(pageID: value.pageID.value, versionID: value.versionID.value,
                                         metadata: try okfMetadata(value.metadata)))
        }
    }

    static func pageOrigin(_ input: DaemonPageOriginRequest, wikiID: String, session: AppDaemonSessionClient) async throws -> DaemonPageOriginReply {
        try await small(session, wikiID, .pageOrigin(.with { $0.pageID.value = input.pageID })) {
            guard case .pageOrigin(let reply) = $0 else { throw smallReplyError }
            guard reply.hasOrigin else { return .init(origin: nil) }
            let value = reply.origin
            guard value.hasVersionID, value.hasSavedAt else { throw smallReplyError }
            return .init(origin: .init(versionID: value.versionID.value, title: value.title,
                blobHash: value.hasBlobHash ? value.blobHash : nil,
                agentName: .init(rawValue: value.agentName), agentKind: value.agentKind,
                activityKind: value.activityKind, plan: value.hasPlan ? value.plan : nil,
                externalRef: value.hasExternalRef ? value.externalRef : nil,
                runTitle: value.hasRunTitle ? value.runTitle : nil, savedAt: value.savedAt.date))
        }
    }

    static func rendererInputByteCount(_ input: DaemonRendererInputByteCountRequest, wikiID: String, session: AppDaemonSessionClient) async throws -> DaemonRendererInputByteCountReply {
        let request = try AppDaemonRendererInputByteCountRequest.with {
            switch input.input {
            case .source(let id): $0.input.source.rawValue = id
            case .markdown(let id): $0.input.markdown.rawValue = id
            case .inlineArtifact:
                // The wire arm cannot carry the inline artifact identity required by the daemon.
                throw smallRequestError("StoreSmall cannot carry inline renderer artifact identity")
            }
        }
        return try await small(session, wikiID, .rendererInputByteCount(request)) {
            guard case .rendererInputByteCount(let reply) = $0 else { throw smallReplyError }
            return .init(byteCount: reply.hasByteCount ? try smallInteger(reply.byteCount, as: Int.self, failure: smallReplyError) : nil)
        }
    }

    static func rendererSourcePreference(_ input: DaemonRendererSourcePreferenceRequest, wikiID: String, session: AppDaemonSessionClient) async throws -> DaemonRendererSourcePreferenceReply {
        try await small(session, wikiID, .rendererSourcePreference(.with { $0.sourceID.value = input.sourceID })) {
            guard case .rendererSourcePreference(let reply) = $0 else { throw smallReplyError }
            guard reply.hasPreference else { return .init(preference: nil) }
            let value = reply.preference
            guard value.hasSourceID else { throw smallReplyError }
            switch value.preference.reference {
            case .exact(let ref):
                return .init(preference: .init(sourceID: value.sourceID.value, preference: .exact(.init(
                    packageID: ref.packageID, version: ref.version, registrationID: ref.registrationID)), updatedAtRFC3339: value.updatedAt))
            case .logical(let ref):
                return .init(preference: .init(sourceID: value.sourceID.value, preference: .logical(.init(
                    packageID: ref.packageID, registrationID: ref.registrationID)), updatedAtRFC3339: value.updatedAt))
            case nil: throw smallReplyError
            }
        }
    }

    static func rendererSourcePresentation(_ input: DaemonRendererSourcePresentationRequest, wikiID: String, session: AppDaemonSessionClient) async throws -> DaemonRendererSourcePresentationReply {
        try await small(session, wikiID, .rendererSourcePresentation(.with { $0.sourceID.value = input.sourceID })) {
            guard case .rendererSourcePresentation(let reply) = $0 else { throw smallReplyError }
            guard reply.hasPresentation else { return .init(presentation: nil) }
            let value = reply.presentation
            guard value.hasSourceID else { throw smallReplyError }
            let mode: DaemonRendererSourcePresentationMode
            switch value.presentation {
            case .source: mode = .source
            case .rendered: mode = .rendered
            case .split: mode = .split
            default: throw smallReplyError
            }
            return .init(presentation: .init(sourceID: value.sourceID.value, presentation: mode, updatedAtRFC3339: value.updatedAt))
        }
    }

    static func searchSimilar(_ input: DaemonSearchSimilarRequest, wikiID: String, session: AppDaemonSessionClient) async throws -> DaemonSearchSimilarReply {
        let limit = Int64(input.limit)
        return try await small(session, wikiID, .searchSimilar(.with { request in
            request.query = input.query
            request.limit = limit
            if let leg = input.bm25Leg {
                request.bm25Leg = .with { $0.items = leg.map { page in
                    .with {
                        $0.id.value = page.id
                        $0.title = page.title
                        $0.updatedAt = .init(date: page.updatedAt)
                        $0.createdAt = .init(date: page.createdAt)
                    }
                } }
            }
        })) {
            guard case .searchSimilar(let reply) = $0 else { throw smallReplyError }
            return .init(results: try reply.results.map {
                guard $0.hasID, $0.hasUpdatedAt, $0.hasCreatedAt else { throw smallReplyError }
                return .init(id: $0.id.value, title: $0.title, updatedAt: $0.updatedAt.date, createdAt: $0.createdAt.date)
            })
        }
    }

    static func searchSimilarChats(_ input: DaemonSearchSimilarChatsRequest, wikiID: String, session: AppDaemonSessionClient) async throws -> DaemonSearchSimilarChatsReply {
        let limit = Int64(input.limit)
        let leg = try input.bm25Leg?.map(wireChatSummary)
        return try await small(session, wikiID, .searchSimilarChats(.with { request in
            request.query = input.query
            request.limit = limit
            if let leg { request.bm25Leg = .with { $0.items = leg } }
        })) {
            guard case .searchSimilarChats(let reply) = $0 else { throw smallReplyError }
            return .init(results: try reply.results.map(smallChatSummary))
        }
    }

    static func searchSimilarSources(_ input: DaemonSearchSimilarSourcesRequest, wikiID: String, session: AppDaemonSessionClient) async throws -> DaemonSearchSimilarSourcesReply {
        let limit = Int64(input.limit)
        let leg = try input.bm25Leg?.map(wireSourceSummary)
        return try await small(session, wikiID, .searchSimilarSources(.with { request in
            request.query = input.query
            request.limit = limit
            if let leg { request.bm25Leg = .with { $0.items = leg } }
        })) {
            guard case .searchSimilarSources(let reply) = $0 else { throw smallReplyError }
            return .init(results: try reply.results.map(smallSourceSummary))
        }
    }

    static func setMetadata(_ input: DaemonSetMetadataRequest, wikiID: String, session: AppDaemonSessionClient, stamp: AppDaemonMutationStamp?) async throws -> DaemonSetMetadataReply {
        try await small(session, wikiID, .setMetadata(.with {
            $0.key = input.key
            $0.value = input.value
        }), stamp: stamp) {
            guard case .setMetadata(let reply) = $0, reply.hasOutcome else { throw smallReplyError }
            return .init(outcome: try smallOutcome(reply.outcome))
        }
    }

    static func sourceMarkdownOKFMetadata(_ input: DaemonSourceMarkdownOKFMetadataRequest, wikiID: String, session: AppDaemonSessionClient) async throws -> DaemonSourceMarkdownOKFMetadataReply {
        try await small(session, wikiID, .sourceMarkdownOkfMetadata(.with {
            $0.versionID = input.versionID
            $0.includeCorrected = input.includeCorrected
        })) {
            guard case .sourceMarkdownOkfMetadata(let reply) = $0 else { throw smallReplyError }
            guard reply.hasMetadata else { return .init(metadata: nil) }
            let value = reply.metadata
            guard value.hasSourceID, value.hasMetadata else { throw smallReplyError }
            return .init(metadata: .init(sourceID: value.sourceID.value, versionID: value.versionID,
                                         metadata: try okfMetadata(value.metadata)))
        }
    }

    static func sourceMatchingURLIdentity(_ input: DaemonSourceMatchingURLIdentityRequest, wikiID: String, session: AppDaemonSessionClient) async throws -> DaemonSourceMatchingURLIdentityReply {
        try await small(session, wikiID, .sourceMatchingURLIdentity(.with { $0.identity = input.identity })) {
            guard case .sourceMatchingURLIdentity(let reply) = $0 else { throw smallReplyError }
            return .init(source: reply.hasSource ? try smallSourceSummary(reply.source) : nil)
        }
    }

    static func sourceOrigin(_ input: DaemonSourceOriginRequest, wikiID: String, session: AppDaemonSessionClient) async throws -> DaemonSourceOriginReply {
        try await small(session, wikiID, .sourceOrigin(.with { $0.sourceID.value = input.sourceID })) {
            guard case .sourceOrigin(let reply) = $0 else { throw smallReplyError }
            guard reply.hasOrigin else { return .init(origin: nil) }
            let value = reply.origin
            guard value.hasFetchedAt else { throw smallReplyError }
            return .init(origin: .init(versionID: value.versionID, agentName: value.agentName,
                agentKind: value.agentKind, activityKind: value.activityKind,
                plan: value.hasPlan ? value.plan : nil, externalRef: value.hasExternalRef ? value.externalRef : nil,
                externalIdentity: value.hasExternalIdentity ? value.externalIdentity : nil,
                runTitle: value.hasRunTitle ? value.runTitle : nil, fetchedAt: value.fetchedAt.date))
        }
    }

    static func vacuumActivities(_ input: DaemonVacuumActivitiesRequest, wikiID: String, session: AppDaemonSessionClient, stamp: AppDaemonMutationStamp?) async throws -> DaemonVacuumActivitiesReply {
        try await small(session, wikiID, .vacuumActivities(.with { $0.dryRun = input.dryRun }), stamp: stamp) {
            guard case .vacuumActivities(let reply) = $0, reply.hasReport, reply.hasOutcome else { throw smallReplyError }
            return .init(report: .init(orphanCount: Int(reply.report.orphanCount), applied: reply.report.applied),
                         outcome: try smallOutcome(reply.outcome))
        }
    }

    static func vacuumBlobs(_ input: DaemonVacuumBlobsRequest, wikiID: String, session: AppDaemonSessionClient, stamp: AppDaemonMutationStamp?) async throws -> DaemonVacuumBlobsReply {
        try await small(session, wikiID, .vacuumBlobs(.with { $0.dryRun = input.dryRun }), stamp: stamp) {
            guard case .vacuumBlobs(let reply) = $0, reply.hasReport, reply.hasOutcome else { throw smallReplyError }
            return .init(report: .init(orphanCount: Int(reply.report.orphanCount), bytesReclaimed: Int(reply.report.bytesReclaimed),
                                       applied: reply.report.applied), outcome: try smallOutcome(reply.outcome))
        }
    }

    static func vacuumPageVersions(_ input: DaemonVacuumPageVersionsRequest, wikiID: String, session: AppDaemonSessionClient, stamp: AppDaemonMutationStamp?) async throws -> DaemonVacuumPageVersionsReply {
        try await small(session, wikiID, .vacuumPageVersions(.with { $0.dryRun = input.dryRun }), stamp: stamp) {
            guard case .vacuumPageVersions(let reply) = $0, reply.hasReport, reply.hasOutcome else { throw smallReplyError }
            return .init(report: .init(deletedCount: Int(reply.report.deletedCount), applied: reply.report.applied),
                         outcome: try smallOutcome(reply.outcome))
        }
    }

    static func workspaceSummary(_ input: DaemonWorkspaceSummaryRequest, wikiID: String, session: AppDaemonSessionClient) async throws -> DaemonWorkspaceSummaryReply {
        try await small(session, wikiID, .workspaceSummary(.with { $0.id = input.id })) {
            guard case .workspaceSummary(let reply) = $0 else { throw smallReplyError }
            guard reply.hasSummary else { return .init(summary: nil) }
            let value = reply.summary
            guard value.hasID, value.hasCreatedAt, value.hasUpdatedAt else { throw smallReplyError }
            let status: DaemonWorkspaceStatus
            switch value.status {
            case .open: status = .open
            case .merging: status = .merging
            case .merged: status = .merged
            case .conflicted: status = .conflicted
            case .abandoned: status = .abandoned
            default: throw smallReplyError
            }
            return .init(summary: .init(id: value.id.value, name: value.hasName ? value.name : nil, status: status,
                activityID: value.hasActivityID ? value.activityID : nil, createdAt: value.createdAt.date, updatedAt: value.updatedAt.date))
        }
    }
}

private extension GRPCStoreTransport {
    static func wireChatSummary(_ value: DaemonChatSummary) throws -> AppDaemonChatSummary {
        let count = try smallInteger(value.messageCount, as: Int32.self, failure: smallRequestError("Chat message count is outside the int32 range"))
        return .with {
            $0.id.value = value.id
            switch value.kind { case .edit: $0.kind = .edit }
            $0.title = value.title
            $0.createdAt = .init(date: value.createdAt)
            $0.updatedAt = .init(date: value.updatedAt)
            $0.messageCount = count
            if let id = value.acpSessionId { $0.acpSessionID.value = id }
            if let id = value.modelProviderId { $0.modelProviderID.value = id }
            if let id = value.modelId { $0.modelID.value = id }
            if let id = value.configuredThinkingOptionID { $0.configuredThinkingOptionID.value = id }
            if let id = value.effectiveThinkingOptionID { $0.effectiveThinkingOptionID.value = id }
        }
    }

    static func smallChatSummary(_ value: AppDaemonChatSummary) throws -> DaemonChatSummary {
        guard value.hasID, value.hasCreatedAt, value.hasUpdatedAt, value.kind == .edit else { throw smallReplyError }
        return .init(id: value.id.value, kind: .edit, title: value.title,
            createdAt: value.createdAt.date, updatedAt: value.updatedAt.date, messageCount: Int(value.messageCount),
            acpSessionId: value.hasAcpSessionID ? value.acpSessionID.value : nil,
            modelProviderId: value.hasModelProviderID ? value.modelProviderID.value : nil,
            modelId: value.hasModelID ? value.modelID.value : nil,
            configuredThinkingOptionID: value.hasConfiguredThinkingOptionID ? value.configuredThinkingOptionID.value : nil,
            effectiveThinkingOptionID: value.hasEffectiveThinkingOptionID ? value.effectiveThinkingOptionID.value : nil)
    }

    static func wireSourceSummary(_ value: DaemonSourceSummary) throws -> AppDaemonSourceSummary {
        let version = try smallInteger(value.version, as: Int32.self, failure: smallRequestError("Source version is outside the int32 range"))
        return try .with {
            $0.id.value = value.id
            $0.filename = value.filename
            $0.ext = value.ext
            if let mimeType = value.mimeType { $0.mimeType = mimeType }
            $0.byteSize = Int64(value.byteSize)
            $0.createdAt = .init(date: value.createdAt)
            $0.updatedAt = .init(date: value.updatedAt)
            $0.version = version
            if let key = value.externalItemKey { $0.externalItemKey = key }
            if let title = value.externalItemTitle { $0.externalItemTitle = title }
            if let name = value.displayName { $0.displayName = name }
            switch value.role {
            case "primary": $0.role = .primary
            case "media": $0.role = .media
            default: throw smallRequestError("Invalid search source role")
            }
        }
    }

    static func smallSourceSummary(_ value: AppDaemonSourceSummary) throws -> DaemonSourceSummary {
        guard value.hasID, value.hasCreatedAt, value.hasUpdatedAt else { throw smallReplyError }
        let role: String
        switch value.role {
        case .primary: role = "primary"
        case .media: role = "media"
        default: throw smallReplyError
        }
        return .init(id: value.id.value, filename: value.filename, ext: value.ext,
            mimeType: value.hasMimeType ? value.mimeType : nil,
            byteSize: try smallInteger(value.byteSize, as: Int.self, failure: smallReplyError),
            createdAt: value.createdAt.date, updatedAt: value.updatedAt.date, version: Int(value.version),
            externalItemKey: value.hasExternalItemKey ? value.externalItemKey : nil,
            externalItemTitle: value.hasExternalItemTitle ? value.externalItemTitle : nil,
            displayName: value.hasDisplayName ? value.displayName : nil, role: role)
    }

    static func smallOutcome(_ value: AppDaemonMutationOutcome) throws -> DaemonMutationOutcome {
        guard value.hasStamp, let id = String(data: value.stamp.requestID, encoding: .utf8), !id.isEmpty else { throw smallReplyError }
        let status: DaemonOutcomeStatus
        switch value.status {
        case .committed: status = .committed
        case .joined: status = .joined
        case .outcomeUnknown: status = .outcomeUnknown
        default: throw smallReplyError
        }
        return .init(stamp: .init(requestID: id, expectedEpoch: value.stamp.expectedEpoch), status: status)
    }

    static func smallCost(_ value: Double) throws -> Decimal {
        // Parse the round-trip decimal spelling rather than converting the binary mantissa.
        guard value.isFinite, let cost = Decimal(string: String(value), locale: Locale(identifier: "en_US_POSIX")),
              !cost.isNaN else { throw smallReplyError }
        return cost
    }

    static func chatTurnUsage(_ value: AppDaemonChatTurnUsage) throws -> DaemonChatTurnUsage {
        guard value.hasTurnID else { throw smallReplyError }
        let state: DaemonChatTurnPersistenceState
        switch value.state {
        case .queued: state = .queued
        case .claimed: state = .claimed
        case .providerSubmitted: state = .providerSubmitted
        case .completed: state = .completed
        case .cancelled: state = .cancelled
        case .failed: state = .failed
        default: throw smallReplyError
        }
        return .init(turnID: value.turnID.value, providerID: value.hasProviderID ? value.providerID.value : nil,
            modelID: value.hasModelID ? value.modelID.value : nil,
            startedAt: value.hasStartedAt ? value.startedAt.date : nil, finishedAt: value.hasFinishedAt ? value.finishedAt.date : nil,
            state: state, inputTokens: value.hasInputTokens ? Int(value.inputTokens) : nil,
            outputTokens: value.hasOutputTokens ? Int(value.outputTokens) : nil,
            thoughtTokens: value.hasThoughtTokens ? Int(value.thoughtTokens) : nil,
            cacheReadTokens: value.hasCacheReadTokens ? Int(value.cacheReadTokens) : nil,
            cacheWriteTokens: value.hasCacheWriteTokens ? Int(value.cacheWriteTokens) : nil,
            cost: value.hasCost ? try smallCost(value.cost) : nil, currency: value.hasCurrency ? value.currency : nil)
    }

    static func extractionProvenance(_ value: AppDaemonExtractionProvenance) throws -> DaemonExtractionProvenance {
        guard value.hasMarkdownVersionID, value.hasSourceID, value.hasCreatedAt else { throw smallReplyError }
        let origin: DaemonSourceMarkdownOrigin
        switch value.origin {
        case .extraction: origin = .extraction
        case .user: origin = .user
        case .revert: origin = .revert
        case .source: origin = .source
        case .transcript: origin = .transcript
        default: throw smallReplyError
        }
        return .init(markdownVersionID: value.markdownVersionID.rawValue, sourceID: value.sourceID.value, origin: origin,
            producer: value.hasProducer ? try extractionProducer(value.producer) : nil,
            providerID: value.hasProviderID ? value.providerID.value : nil,
            modelID: value.hasModelID ? value.modelID.value : nil,
            toolVersion: value.hasToolVersion ? value.toolVersion : nil, createdAt: value.createdAt.date,
            sourceVersionID: value.hasSourceVersionID ? value.sourceVersionID.rawValue : nil)
    }

    static func extractionProducer(_ value: AppDaemonExtractionProducer) throws -> DaemonExtractionProducer {
        switch value.kind {
        case .backend: return .backend(rawBackend: value.backend)
        case .tool: return .tool(rawTool: value.tool)
        case .legacy: return .legacy(rawTechnique: value.hasRawTechnique ? value.rawTechnique : nil)
        case .installedPackage:
            guard value.hasInstalledPackage, value.installedPackage.hasReportedMetadata else { throw smallReplyError }
            let package = value.installedPackage
            let metadata = package.reportedMetadata
            return .installedPackage(.init(packageID: package.packageID, version: package.version, digestHex: package.digest,
                registrationID: package.registrationID, protocolRevision: String(package.protocolRevision), reportedMetadata: .init(
                    toolName: metadata.hasToolName ? metadata.toolName : nil,
                    toolVersion: metadata.hasToolVersion ? metadata.toolVersion : nil,
                    modelName: metadata.hasModelName ? metadata.modelName : nil,
                    modelVersion: metadata.hasModelVersion ? metadata.modelVersion : nil,
                    language: metadata.hasLanguage ? metadata.language : nil,
                    transcriptGenerated: metadata.hasTranscriptGenerated ? metadata.transcriptGenerated : nil)))
        case .hostSpeech:
            guard value.hasHostSpeech, value.hostSpeech.hasAcquisitionFetcher else { throw smallReplyError }
            let speech = value.hostSpeech
            return .hostSpeech(.init(engine: speech.engine, localeID: speech.localeID,
                acquisitionFetcher: speech.acquisitionFetcher.registrationID))
        default: throw smallReplyError
        }
    }

    static func okfMetadata(_ value: AppDaemonOKFConceptMetadata) throws -> DaemonOKFConceptMetadata {
        let status: DaemonOKFConceptStatus?
        switch value.status {
        case .unspecified: status = nil
        case .draft: status = .draft
        case .stable: status = .stable
        case .deprecated: status = .deprecated
        default: throw smallReplyError
        }
        return .init(status: status, staleAfter: value.hasStaleAfter ? value.staleAfter.date : nil,
            freshnessPolicy: value.hasFreshnessPolicy ? try okfFreshness(value.freshnessPolicy) : nil,
            verifications: try value.verifications.map(okfVerification), projectionRevision: value.projectionRevision)
    }

    static func okfFreshness(_ value: AppDaemonOKFFreshnessPolicy) throws -> DaemonOKFFreshnessPolicy {
        switch value.policy {
        case .fixed(let date): return .fixed(date: date.date)
        case .ttl(let ttl):
            let anchor: DaemonOKFFreshnessAnchor
            switch ttl.anchor.value {
            case .generated(true): anchor = .generated
            case .verification(let id): anchor = .verification(id: id.value)
            case .recordedVerification(true): anchor = .recordedVerification
            default: throw smallReplyError
            }
            return .ttl(seconds: ttl.seconds, anchor: anchor)
        case nil: throw smallReplyError
        }
    }

    static func okfVerifier(_ value: AppDaemonOKFVerifierIdentity) throws -> DaemonOKFVerifierIdentity {
        let kind: DaemonOKFVerifierKind
        switch value.kind {
        case .human: kind = .human
        case .process: kind = .process
        case .producer: kind = .producer
        default: throw smallReplyError
        }
        return .init(rawValue: value.rawValue, kind: kind, name: value.name, version: value.hasVersion ? value.version : nil)
    }

    static func okfVerification(_ value: AppDaemonOKFVerificationEvent) throws -> DaemonOKFVerificationEvent {
        guard value.hasID, value.hasBy, value.hasVerifiedAt, value.hasBasis else { throw smallReplyError }
        let basis = value.basis
        let kind: DaemonOKFVerificationBasisKind
        switch basis.kind {
        case .humanReview: kind = .humanReview
        case .sourceChecked: kind = .sourceChecked
        case .externalRevalidation: kind = .externalRevalidation
        default: throw smallReplyError
        }
        let evidence: [DaemonOKFEvidenceReference] = try basis.evidence.map {
            switch $0.reference {
            case .source(let id): return .source(id: id.value)
            case .externalURL(let url): return .external(url: url)
            case nil: throw smallReplyError
            }
        }
        return .init(id: value.id.value, by: try okfVerifier(value.by), verifiedAt: value.verifiedAt.date,
            basis: .init(version: Int(basis.version), kind: kind, evidence: evidence, note: basis.hasNote ? basis.note : nil),
            removedAt: value.hasRemovedAt ? value.removedAt.date : nil,
            correctionActivityID: value.hasCorrectionActivityID ? value.correctionActivityID.value : nil,
            correctedBy: value.hasCorrectedBy ? try okfVerifier(value.correctedBy) : nil,
            correctionReason: value.hasCorrectionReason ? .init(version: Int(value.correctionReason.version), reason: value.correctionReason.reason) : nil)
    }
}
#endif
