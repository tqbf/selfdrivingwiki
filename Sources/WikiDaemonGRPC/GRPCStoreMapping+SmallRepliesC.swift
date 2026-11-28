#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiDaemonGRPCContract

extension GRPCStoreMapping {
    static func smallReplySearchSimilarSources(
        _ dto: DaemonSearchSimilarSourcesReply
    ) throws -> AppDaemonSearchSimilarSourcesReply {
        var reply = AppDaemonSearchSimilarSourcesReply()
        reply.results = try dto.results.map(sourceSummary)
        return reply
    }

    static func smallReplySetMetadata(
        _ dto: DaemonSetMetadataReply
    ) throws -> AppDaemonSetMetadataReply {
        var reply = AppDaemonSetMetadataReply()
        reply.outcome = mutationOutcome(dto.outcome)
        return reply
    }

    static func smallReplySourceMarkdownOKFMetadata(
        _ dto: DaemonSourceMarkdownOKFMetadataReply
    ) throws -> AppDaemonSourceMarkdownOKFMetadataReply {
        var reply = AppDaemonSourceMarkdownOKFMetadataReply()
        if let metadata = dto.metadata { reply.metadata = try sourceMarkdownOKFTrustMetadata(metadata) }
        return reply
    }

    static func smallReplySourceMatchingURLIdentity(
        _ dto: DaemonSourceMatchingURLIdentityReply
    ) throws -> AppDaemonSourceMatchingURLIdentityReply {
        var reply = AppDaemonSourceMatchingURLIdentityReply()
        if let source = dto.source { reply.source = try sourceSummary(source) }
        return reply
    }

    static func smallReplySourceOrigin(
        _ dto: DaemonSourceOriginReply
    ) throws -> AppDaemonSourceOriginReply {
        var reply = AppDaemonSourceOriginReply()
        if let origin = dto.origin { reply.origin = sourceOrigin(origin) }
        return reply
    }

    static func smallReplySourceVersion(
        _ dto: DaemonSourceVersionReply
    ) throws -> AppDaemonSourceVersionReply {
        var reply = AppDaemonSourceVersionReply()
        if let version = dto.version { reply.version = sourceVersion(version) }
        return reply
    }

    static func smallReplyVacuumActivities(
        _ dto: DaemonVacuumActivitiesReply
    ) throws -> AppDaemonVacuumActivitiesReply {
        var reply = AppDaemonVacuumActivitiesReply()
        reply.report = try activityVacuumReport(dto.report)
        reply.outcome = mutationOutcome(dto.outcome)
        return reply
    }

    static func smallReplyVacuumBlobs(
        _ dto: DaemonVacuumBlobsReply
    ) throws -> AppDaemonVacuumBlobsReply {
        var reply = AppDaemonVacuumBlobsReply()
        reply.report = try blobVacuumReport(dto.report)
        reply.outcome = mutationOutcome(dto.outcome)
        return reply
    }

    static func smallReplyVacuumPageVersions(
        _ dto: DaemonVacuumPageVersionsReply
    ) throws -> AppDaemonVacuumPageVersionsReply {
        var reply = AppDaemonVacuumPageVersionsReply()
        reply.report = try pageVersionVacuumReport(dto.report)
        reply.outcome = mutationOutcome(dto.outcome)
        return reply
    }

    static func smallReplyWikiStrategyRevision(
        _ dto: DaemonWikiStrategyRevisionReply
    ) throws -> AppDaemonWikiStrategyRevisionReply {
        var reply = AppDaemonWikiStrategyRevisionReply()
        if let revision = dto.revision { reply.revision = revision }
        return reply
    }

    static func smallReplyWorkspacePageVersion(
        _ dto: DaemonWorkspacePageVersionReply
    ) throws -> AppDaemonWorkspacePageVersionReply {
        var reply = AppDaemonWorkspacePageVersionReply()
        if let versionID = dto.versionID { reply.versionID = versionID }
        return reply
    }

    static func smallReplyWorkspaceSummary(
        _ dto: DaemonWorkspaceSummaryReply
    ) throws -> AppDaemonWorkspaceSummaryReply {
        var reply = AppDaemonWorkspaceSummaryReply()
        if let summary = dto.summary { reply.summary = workspaceSummary(summary) }
        return reply
    }

    private static func sourceSummary(_ dto: DaemonSourceSummary) throws -> AppDaemonSourceSummary {
        var value = AppDaemonSourceSummary()
        value.id.value = dto.id
        value.filename = dto.filename
        value.ext = dto.ext
        if let mimeType = dto.mimeType { value.mimeType = mimeType }
        value.byteSize = Int64(dto.byteSize)
        value.createdAt = .init(date: dto.createdAt)
        value.updatedAt = .init(date: dto.updatedAt)
        value.version = try smallReplyInt32(dto.version, field: "source version")
        if let key = dto.externalItemKey { value.externalItemKey = key }
        if let title = dto.externalItemTitle { value.externalItemTitle = title }
        if let name = dto.displayName { value.displayName = name }
        switch dto.role {
        case "primary": value.role = .primary
        case "media": value.role = .media
        default: throw AppDaemonFailure(code: .invalidRequest, message: "Unknown source role: \(dto.role)")
        }
        return value
    }

    private static func mutationOutcome(_ dto: DaemonMutationOutcome) -> AppDaemonMutationOutcome {
        var value = AppDaemonMutationOutcome()
        value.stamp.requestID = Data(dto.stamp.requestID.utf8)
        value.stamp.expectedEpoch = dto.stamp.expectedEpoch
        switch dto.status {
        case .committed: value.status = .committed
        case .joined: value.status = .joined
        case .outcomeUnknown: value.status = .outcomeUnknown
        }
        return value
    }

    private static func sourceOrigin(_ dto: DaemonSourceOrigin) -> AppDaemonSourceOrigin {
        var value = AppDaemonSourceOrigin()
        value.versionID = dto.versionID
        value.agentName = dto.agentName
        value.agentKind = dto.agentKind
        value.activityKind = dto.activityKind
        if let plan = dto.plan { value.plan = plan }
        if let ref = dto.externalRef { value.externalRef = ref }
        if let identity = dto.externalIdentity { value.externalIdentity = identity }
        if let title = dto.runTitle { value.runTitle = title }
        value.fetchedAt = .init(date: dto.fetchedAt)
        return value
    }

    private static func sourceVersion(_ dto: DaemonSourceVersion) -> AppDaemonSourceVersion {
        var value = AppDaemonSourceVersion()
        value.id = dto.id
        value.sourceID.value = dto.sourceID
        if let id = dto.parentID { value.parentID = id }
        if let hash = dto.blobHash { value.blobHash = hash }
        if let mimeType = dto.mimeType { value.mimeType = mimeType }
        if let id = dto.activityID { value.activityID = id }
        if let identity = dto.externalIdentity { value.externalIdentity = identity }
        value.fetchedAt = .init(date: dto.fetchedAt)
        return value
    }

    private static func activityVacuumReport(_ dto: DaemonActivityVacuumReport) throws -> AppDaemonActivityVacuumReport {
        var value = AppDaemonActivityVacuumReport()
        value.orphanCount = try smallReplyInt32(dto.orphanCount, field: "activity orphan count")
        value.applied = dto.applied
        return value
    }

    private static func blobVacuumReport(_ dto: DaemonBlobVacuumReport) throws -> AppDaemonBlobVacuumReport {
        var value = AppDaemonBlobVacuumReport()
        value.orphanCount = try smallReplyInt32(dto.orphanCount, field: "blob orphan count")
        value.bytesReclaimed = try smallReplyInt32(dto.bytesReclaimed, field: "blob bytes reclaimed")
        value.applied = dto.applied
        return value
    }

    private static func pageVersionVacuumReport(_ dto: DaemonPageVersionVacuumReport) throws -> AppDaemonPageVersionVacuumReport {
        var value = AppDaemonPageVersionVacuumReport()
        value.deletedCount = try smallReplyInt32(dto.deletedCount, field: "page version deleted count")
        value.applied = dto.applied
        return value
    }

    private static func workspaceSummary(_ dto: DaemonWorkspaceSummary) -> AppDaemonWorkspaceSummary {
        var value = AppDaemonWorkspaceSummary()
        value.id.value = dto.id
        if let name = dto.name { value.name = name }
        switch dto.status {
        case .open: value.status = .open
        case .merging: value.status = .merging
        case .merged: value.status = .merged
        case .conflicted: value.status = .conflicted
        case .abandoned: value.status = .abandoned
        }
        if let id = dto.activityID { value.activityID = id }
        value.createdAt = .init(date: dto.createdAt)
        value.updatedAt = .init(date: dto.updatedAt)
        return value
    }

    private static func sourceMarkdownOKFTrustMetadata(
        _ dto: DaemonSourceMarkdownOKFTrustMetadata
    ) throws -> AppDaemonSourceMarkdownOKFTrustMetadata {
        var value = AppDaemonSourceMarkdownOKFTrustMetadata()
        value.sourceID.value = dto.sourceID
        value.versionID = dto.versionID
        var metadata = AppDaemonOKFConceptMetadata()
        if let status = dto.metadata.status {
            switch status {
            case .draft: metadata.status = .draft
            case .stable: metadata.status = .stable
            case .deprecated: metadata.status = .deprecated
            }
        }
        if let date = dto.metadata.staleAfter { metadata.staleAfter = .init(date: date) }
        if let policy = dto.metadata.freshnessPolicy { metadata.freshnessPolicy = smallReplyFreshness(policy) }
        metadata.verifications = try dto.metadata.verifications.map(smallReplyVerification)
        metadata.projectionRevision = dto.metadata.projectionRevision
        value.metadata = metadata
        return value
    }

    private static func smallReplyFreshness(_ dto: DaemonOKFFreshnessPolicy) -> AppDaemonOKFFreshnessPolicy {
        var value = AppDaemonOKFFreshnessPolicy()
        switch dto {
        case .fixed(let date): value.fixed = .init(date: date)
        case .ttl(let seconds, let anchor):
            var ttl = AppDaemonOKFFreshnessPolicy.Ttl()
            ttl.seconds = seconds
            switch anchor {
            case .generated: ttl.anchor.generated = true
            case .verification(let id): ttl.anchor.verification.value = id
            case .recordedVerification: ttl.anchor.recordedVerification = true
            }
            value.ttl = ttl
        }
        return value
    }

    private static func smallReplyVerification(_ dto: DaemonOKFVerificationEvent) throws -> AppDaemonOKFVerificationEvent {
        var value = AppDaemonOKFVerificationEvent()
        value.id.value = dto.id
        value.by = smallReplyVerifier(dto.by)
        value.verifiedAt = .init(date: dto.verifiedAt)
        value.basis.version = try smallReplyInt32(dto.basis.version, field: "verification basis version")
        switch dto.basis.kind {
        case .humanReview: value.basis.kind = .humanReview
        case .sourceChecked: value.basis.kind = .sourceChecked
        case .externalRevalidation: value.basis.kind = .externalRevalidation
        }
        value.basis.evidence = dto.basis.evidence.map { evidence in
            var reference = AppDaemonOKFVerificationBasis.EvidenceReference()
            switch evidence {
            case .source(let id): reference.source.value = id
            case .external(let url): reference.externalURL = url
            }
            return reference
        }
        if let note = dto.basis.note { value.basis.note = note }
        if let date = dto.removedAt { value.removedAt = .init(date: date) }
        if let id = dto.correctionActivityID { value.correctionActivityID.value = id }
        if let verifier = dto.correctedBy { value.correctedBy = smallReplyVerifier(verifier) }
        if let reason = dto.correctionReason {
            value.correctionReason.version = try smallReplyInt32(reason.version, field: "correction reason version")
            value.correctionReason.reason = reason.reason
        }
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

    private static func smallReplyInt32(_ value: Int, field: String) throws -> Int32 {
        guard let result = Int32(exactly: value) else {
            throw AppDaemonFailure(code: .invalidRequest, message: "Out-of-range \(field): \(value)")
        }
        return result
    }
}
#endif
