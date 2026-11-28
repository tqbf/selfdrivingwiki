#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiDaemonGRPCContract

extension GRPCStoreMapping {
    static func smallReplyPageHeadVersionID(_ dto: DaemonPageHeadVersionIDReply) throws -> AppDaemonPageHeadVersionIDReply {
        var reply = AppDaemonPageHeadVersionIDReply()
        if let id = dto.versionID { reply.versionID = id }
        return reply
    }

    static func smallReplyPageOKFMetadata(_ dto: DaemonPageOKFMetadataReply) throws -> AppDaemonPageOKFMetadataReply {
        var reply = AppDaemonPageOKFMetadataReply()
        if let metadata = dto.metadata { reply.metadata = try pageOKFTrustMetadata(metadata) }
        return reply
    }

    static func smallReplyPageOrigin(_ dto: DaemonPageOriginReply) throws -> AppDaemonPageOriginReply {
        var reply = AppDaemonPageOriginReply()
        if let origin = dto.origin { reply.origin = pageOrigin(origin) }
        return reply
    }

    static func smallReplyPageVersionSources(_ dto: DaemonPageVersionSourcesReply) throws -> AppDaemonPageVersionSourcesReply {
        var reply = AppDaemonPageVersionSourcesReply()
        reply.sources = try dto.sources.map { try pageVersionSource($0) }
        return reply
    }

    static func smallReplyRendererInputByteCount(_ dto: DaemonRendererInputByteCountReply) throws -> AppDaemonRendererInputByteCountReply {
        var reply = AppDaemonRendererInputByteCountReply()
        if let byteCount = dto.byteCount { reply.byteCount = Int64(byteCount) }
        return reply
    }

    static func smallReplyRendererSourcePreference(_ dto: DaemonRendererSourcePreferenceReply) throws -> AppDaemonRendererSourcePreferenceReply {
        var reply = AppDaemonRendererSourcePreferenceReply()
        if let preference = dto.preference { reply.preference = rendererSourcePreference(preference) }
        return reply
    }

    static func smallReplyRendererSourcePresentation(_ dto: DaemonRendererSourcePresentationReply) throws -> AppDaemonRendererSourcePresentationReply {
        var reply = AppDaemonRendererSourcePresentationReply()
        if let presentation = dto.presentation { reply.presentation = rendererSourcePresentation(presentation) }
        return reply
    }

    static func smallReplyResolveChatByTitle(_ dto: DaemonResolveChatByTitleReply) throws -> AppDaemonResolveChatByTitleReply {
        var reply = AppDaemonResolveChatByTitleReply()
        if let id = dto.chatID { reply.chatID = .with { $0.value = id } }
        return reply
    }

    static func smallReplyResolveSourceByName(_ dto: DaemonResolveSourceByNameReply) throws -> AppDaemonResolveSourceByNameReply {
        var reply = AppDaemonResolveSourceByNameReply()
        if let id = dto.sourceID { reply.sourceID = .with { $0.value = id } }
        return reply
    }

    static func smallReplyResolveTitleToID(_ dto: DaemonResolveTitleToIDReply) throws -> AppDaemonResolveTitleToIDReply {
        var reply = AppDaemonResolveTitleToIDReply()
        if let id = dto.pageID { reply.pageID = .with { $0.value = id } }
        return reply
    }

    static func smallReplySearchSimilar(_ dto: DaemonSearchSimilarReply) throws -> AppDaemonSearchSimilarReply {
        var reply = AppDaemonSearchSimilarReply()
        reply.results = dto.results.map(pageSummary)
        return reply
    }

    static func smallReplySearchSimilarChats(_ dto: DaemonSearchSimilarChatsReply) throws -> AppDaemonSearchSimilarChatsReply {
        var reply = AppDaemonSearchSimilarChatsReply()
        reply.results = try dto.results.map { try chatSummary($0) }
        return reply
    }

    private static func pageOKFTrustMetadata(_ dto: DaemonPageOKFTrustMetadata) throws -> AppDaemonPageOKFTrustMetadata {
        var value = AppDaemonPageOKFTrustMetadata()
        value.pageID = .with { $0.value = dto.pageID }
        value.versionID = .with { $0.value = dto.versionID }
        let metadata = dto.metadata
        if let status = metadata.status {
            switch status {
            case .draft: value.metadata.status = .draft
            case .stable: value.metadata.status = .stable
            case .deprecated: value.metadata.status = .deprecated
            }
        }
        if let date = metadata.staleAfter { value.metadata.staleAfter = .init(date: date) }
        if let policy = metadata.freshnessPolicy {
            var mapped = AppDaemonOKFFreshnessPolicy()
            switch policy {
            case .fixed(let date): mapped.fixed = .init(date: date)
            case .ttl(let seconds, let anchor):
                var ttl = AppDaemonOKFFreshnessPolicy.Ttl()
                ttl.seconds = seconds
                switch anchor {
                case .generated: ttl.anchor.generated = true
                case .verification(let id): ttl.anchor.verification = .with { $0.value = id }
                case .recordedVerification: ttl.anchor.recordedVerification = true
                }
                mapped.ttl = ttl
            }
            value.metadata.freshnessPolicy = mapped
        }
        value.metadata.verifications = try metadata.verifications.map { event in
            var mapped = AppDaemonOKFVerificationEvent()
            mapped.id = .with { $0.value = event.id }
            mapped.by = smallReplyVerifier(event.by)
            mapped.verifiedAt = .init(date: event.verifiedAt)
            mapped.basis.version = try smallReplyInt32(event.basis.version, field: "OKF basis version")
            switch event.basis.kind {
            case .humanReview: mapped.basis.kind = .humanReview
            case .sourceChecked: mapped.basis.kind = .sourceChecked
            case .externalRevalidation: mapped.basis.kind = .externalRevalidation
            }
            mapped.basis.evidence = event.basis.evidence.map { evidence in
                var reference = AppDaemonOKFVerificationBasis.EvidenceReference()
                switch evidence {
                case .source(let id): reference.source = .with { $0.value = id }
                case .external(let url): reference.externalURL = url
                }
                return reference
            }
            if let note = event.basis.note { mapped.basis.note = note }
            if let removedAt = event.removedAt { mapped.removedAt = .init(date: removedAt) }
            if let id = event.correctionActivityID { mapped.correctionActivityID = .with { $0.value = id } }
            if let verifier = event.correctedBy { mapped.correctedBy = smallReplyVerifier(verifier) }
            if let reason = event.correctionReason {
                mapped.correctionReason.version = try smallReplyInt32(reason.version, field: "OKF correction version")
                mapped.correctionReason.reason = reason.reason
            }
            return mapped
        }
        value.metadata.projectionRevision = metadata.projectionRevision
        return value
    }

    private static func smallReplyVerifier(_ dto: DaemonOKFVerifierIdentity) -> AppDaemonOKFVerifierIdentity {
        var value = AppDaemonOKFVerifierIdentity()
        value.rawValue = dto.rawValue
        switch dto.kind {
        case .human: value.kind = .human
        case .process: value.kind = .process
        case .producer: value.kind = .producer
        }
        value.name = dto.name
        if let version = dto.version { value.version = version }
        return value
    }

    private static func pageOrigin(_ dto: DaemonPageOrigin) -> AppDaemonPageOrigin {
        var value = AppDaemonPageOrigin()
        value.versionID = .with { $0.value = dto.versionID }
        value.title = dto.title
        if let hash = dto.blobHash { value.blobHash = hash }
        value.agentName = dto.agentName.rawValue
        value.agentKind = dto.agentKind
        value.activityKind = dto.activityKind
        if let plan = dto.plan { value.plan = plan }
        if let ref = dto.externalRef { value.externalRef = ref }
        if let title = dto.runTitle { value.runTitle = title }
        value.savedAt = .init(date: dto.savedAt)
        return value
    }

    static func pageVersionSource(_ dto: DaemonPageVersionSource) throws -> AppDaemonPageVersionSource {
        var value = AppDaemonPageVersionSource()
        value.pageVersionID = .with { $0.value = dto.pageVersionID }
        value.sourceID = .with { $0.value = dto.sourceID }
        switch dto.role {
        case .primary: value.role = .primary
        case .supporting: value.role = .supporting
        case .quoted:
            throw AppDaemonFailure(code: .invalidRequest, message: "The wire format does not support the quoted source role.")
        }
        return value
    }

    private static func rendererSourcePreference(_ dto: DaemonRendererSourcePreference) -> AppDaemonRendererSourcePreference {
        var value = AppDaemonRendererSourcePreference()
        value.sourceID = .with { $0.value = dto.sourceID }
        value.updatedAt = dto.updatedAtRFC3339
        switch dto.preference {
        case .exact(let ref):
            value.preference.exact.packageID = ref.packageID
            value.preference.exact.version = ref.version
            value.preference.exact.registrationID = ref.registrationID
        case .logical(let ref):
            value.preference.logical.packageID = ref.packageID
            value.preference.logical.registrationID = ref.registrationID
        }
        return value
    }

    private static func rendererSourcePresentation(_ dto: DaemonRendererSourcePresentation) -> AppDaemonRendererSourcePresentation {
        var value = AppDaemonRendererSourcePresentation()
        value.sourceID = .with { $0.value = dto.sourceID }
        value.updatedAt = dto.updatedAtRFC3339
        switch dto.presentation {
        case .source: value.presentation = .source
        case .rendered: value.presentation = .rendered
        case .split: value.presentation = .split
        }
        return value
    }

    private static func pageSummary(_ dto: DaemonPageSummary) -> AppDaemonPageSummary {
        var value = AppDaemonPageSummary()
        value.id = .with { $0.value = dto.id }
        value.title = dto.title
        value.updatedAt = .init(date: dto.updatedAt)
        value.createdAt = .init(date: dto.createdAt)
        return value
    }

    static func chatSummary(_ dto: DaemonChatSummary) throws -> AppDaemonChatSummary {
        var value = AppDaemonChatSummary()
        value.id = .with { $0.value = dto.id }
        switch dto.kind {
        case .edit: value.kind = .edit
        }
        value.title = dto.title
        value.createdAt = .init(date: dto.createdAt)
        value.updatedAt = .init(date: dto.updatedAt)
        value.messageCount = try smallReplyInt32(dto.messageCount, field: "chat message count")
        if let id = dto.acpSessionId { value.acpSessionID = .with { $0.value = id } }
        if let id = dto.modelProviderId { value.modelProviderID = .with { $0.value = id } }
        if let id = dto.modelId { value.modelID = .with { $0.value = id } }
        if let id = dto.configuredThinkingOptionID { value.configuredThinkingOptionID = .with { $0.value = id } }
        if let id = dto.effectiveThinkingOptionID { value.effectiveThinkingOptionID = .with { $0.value = id } }
        return value
    }

    private static func smallReplyInt32(_ value: Int, field: String) throws -> Int32 {
        guard let result = Int32(exactly: value) else {
            throw AppDaemonFailure(code: .invalidRequest, message: "\(field) is outside the int32 range.")
        }
        return result
    }
}
#endif
