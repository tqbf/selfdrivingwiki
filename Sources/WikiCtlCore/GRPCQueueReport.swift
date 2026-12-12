#if os(macOS)
import Foundation
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiFSCore
import WikiFSTypes

public enum GRPCQueueReport {
    private static let phases: [(QueueReportPhase, AppDaemonQueueReportPhase)] = [(.planned,.planned), (.staging,.staging), (.launching,.launching), (.running,.running), (.merging,.merging), (.persisting,.persisting), (.finished,.finished)]
    private static let availability: [(QueueReportAvailability, AppDaemonQueueReportAvailability)] = [(.available,.available), (.reportingUnavailable,.reportingUnavailable), (.notReported,.notReported)]
    private static let operations: [(QueueReportOperation, AppDaemonQueueReportOperation)] = [(.ingest,.ingest), (.extract,.extract), (.lint,.lint)]
    private static let states: [(QueueReportTargetCountKey, AppDaemonQueueReportTargetState)] = [(.planned,.planned), (.preparing,.preparing), (.submitted,.submitted), (.processing,.processing), (.succeeded,.succeeded), (.skipped,.skipped), (.failed,.failed), (.interrupted,.interrupted), (.notReported,.notReported)]
    private static var invalid: AppDaemonFailure { .init(code: .unavailable, message: "Invalid queue report reply") }

    private static func target(_ value: QueueReportTargetRecord) -> AppDaemonQueueReportTargetRecord {
        .with {
            switch value.target {
            case .source(let id): $0.sourceID = .with { $0.value = id.rawValue }
            case .page(let id): $0.pageID = .with { $0.value = id.rawValue }
            }
            $0.displayName = value.displayName
            $0.state = states.first { $0.0 == value.state.countKey }?.1 ?? .unspecified
            switch value.state {
            case .failed(let reason), .skipped(let reason): $0.reason = reason
            default: break
            }
            if let detail = value.detail { $0.detail = detail }
            switch value.result {
            case .outputReference(let output):
                $0.result.outputReference = .with { if let id = output.versionID { $0.versionID = id } }
            case .noContent: $0.result.noContent = .init()
            case .unavailable: $0.result.unavailable = .init()
            case nil: break
            }
        }
    }

    private static func target(_ wire: AppDaemonQueueReportTargetRecord) throws -> QueueReportTargetRecord {
        let identity: QueueReportTarget
        switch wire.target {
        case .sourceID(let id): identity = .source(.init(rawValue: id.value))
        case .pageID(let id): identity = .page(.init(rawValue: id.value))
        case nil: throw invalid
        }
        let state: QueueReportTargetState = switch wire.state {
        case .planned: .planned
        case .preparing: .preparing
        case .submitted: .submitted
        case .processing: .processing
        case .succeeded: .succeeded
        case .skipped where wire.hasReason: .skipped(reason: wire.reason)
        case .failed where wire.hasReason: .failed(reason: wire.reason)
        case .interrupted: .interrupted
        case .notReported: .notReported
        default: throw invalid
        }
        let result: QueueTargetResult? = switch wire.result.outcome {
        case .outputReference(let output): .outputReference(.init(versionID: output.hasVersionID ? output.versionID : nil))
        case .noContent: .noContent
        case .unavailable: .unavailable
        case nil where !wire.hasResult: nil
        case nil: throw invalid
        }
        return .init(target: identity, displayName: wire.displayName, state: state, result: result, detail: wire.hasDetail ? wire.detail : nil)
    }

    public static func encode(_ value: QueueAttemptReport) throws -> AppDaemonQueueReport {
        let attempt = try GRPCStoreMapping.queueCount(value.attemptID.attempt, operation: "LoadQueueReport attempt")
        return .with {
            $0.itemID.value = value.attemptID.itemID.rawValue
            $0.attempt = attempt
            $0.executionID = value.executionID.rawValue.uuidString
            $0.revision = Int64(value.revision.rawValue)
            $0.operation = operations.first { $0.0 == value.operation }?.1 ?? .unspecified
            switch value.scope {
            case .wholeWiki: $0.scope.wholeWiki = .init()
            case .targets(let records): $0.scope.targets = .with { $0.records = records.map(target) }
            }
            $0.phase = phases.first { $0.0 == value.phase }?.1 ?? .unspecified
            $0.availability = availability.first { $0.0 == value.availability }?.1 ?? .unspecified
            if let provider = value.provider { $0.providerID = provider.rawValue }
            if let model = value.model { $0.model = model.rawValue }
            if let summary = value.resultSummary { $0.resultSummary = summary }
            if let usage = value.usage {
                $0.usage = .with {
                    $0.inputTokens = Int64(usage.inputTokens)
                    $0.outputTokens = Int64(usage.outputTokens)
                    if let count = usage.cachedReadTokens { $0.cachedReadTokens = Int64(count) }
                    if let count = usage.thoughtTokens { $0.thoughtTokens = Int64(count) }
                    if let cost = usage.cost { $0.cost = cost }
                    if let currency = usage.currency { $0.currency = currency }
                }
            }
            if let pages = value.outputs {
                $0.outputs = .with {
                    $0.pages = pages.map { page in .with {
                        $0.pageID.value = page.pageID.rawValue
                        if let title = page.title { $0.title = title }
                    } }
                }
            }
            $0.targets = value.targets.map(target)
        }
    }

    public static func decode(_ wire: AppDaemonQueueReport) throws -> QueueAttemptReport {
        guard let execution = UUID(uuidString: wire.executionID), wire.hasRevision,
              let attempt = Int(exactly: wire.attempt),
              let operation = operations.first(where: { $0.1 == wire.operation })?.0,
              let phase = phases.first(where: { $0.1 == wire.phase })?.0,
              let available = availability.first(where: { $0.1 == wire.availability })?.0 else { throw invalid }
        let id = try GRPCStoreMapping.queueItemID(wire.itemID, present: wire.hasItemID, operation: "LoadQueueReport")
        let scope: QueueReportScope
        switch wire.scope.selection {
        case .wholeWiki: scope = .wholeWiki
        case .targets(let records): scope = .targets(try records.records.map(target))
        case nil: throw invalid
        }
        let usage = wire.usage
        return try .init(attemptID: .init(itemID: id, attempt: attempt), executionID: .init(rawValue: execution),
            revision: .init(rawValue: Int(wire.revision)), operation: operation, scope: scope, phase: phase,
            provider: wire.hasProviderID ? .init(rawValue: wire.providerID) : nil,
            model: wire.hasModel ? .init(rawValue: wire.model) : nil, availability: available,
            resultSummary: wire.hasResultSummary ? wire.resultSummary : nil,
            usage: wire.hasUsage ? .init(inputTokens: Int(usage.inputTokens), outputTokens: Int(usage.outputTokens), cachedReadTokens: usage.hasCachedReadTokens ? Int(usage.cachedReadTokens) : nil, thoughtTokens: usage.hasThoughtTokens ? Int(usage.thoughtTokens) : nil, cost: usage.hasCost ? usage.cost : nil, currency: usage.hasCurrency ? usage.currency : nil) : nil,
            outputs: wire.hasOutputs ? wire.outputs.pages.map { .init(pageID: .init(rawValue: $0.pageID.value), title: $0.hasTitle ? $0.title : nil) } : nil,
            targets: wire.targets.map(target))
    }

    public static func encode(_ summary: QueueReportSummary) throws -> AppDaemonQueueReportSummary {
        let attempt = try GRPCStoreMapping.queueCount(summary.attempt, operation: "LoadQueueReportSummaries attempt")
        let counts: [AppDaemonQueueReportSummary.PhaseCount] = try states.compactMap { key, state in
            guard let count = summary.phaseCounts[key] else { return nil }
            let wireCount = try GRPCStoreMapping.queueCount(count, operation: "LoadQueueReportSummaries phase count")
            return .with { $0.state = state; $0.count = wireCount }
        }
        return .with {
            $0.itemID.value = summary.itemID.rawValue
            $0.attempt = attempt
            $0.revision = Int64(summary.revision.rawValue)
            $0.phase = phases.first { $0.0 == summary.phase }?.1 ?? .unspecified
            $0.availability = availability.first { $0.0 == summary.availability }?.1 ?? .unspecified
            $0.phaseCounts = counts
            $0.searchText = summary.searchText
            if let body = summary.resultSummary { $0.summary = body }
        }
    }

    public static func decode(_ wire: AppDaemonQueueReportSummary) throws -> QueueReportSummary {
        guard wire.hasAttempt, wire.hasRevision, wire.hasSearchText, let attempt = Int(exactly: wire.attempt),
              let phase = phases.first(where: { $0.1 == wire.phase })?.0,
              let available = availability.first(where: { $0.1 == wire.availability })?.0 else { throw invalid }
        let id = try GRPCStoreMapping.queueItemID(wire.itemID, present: wire.hasItemID, operation: "LoadQueueReportSummaries")
        var counts: [QueueReportTargetCountKey: Int] = [:]
        for entry in wire.phaseCounts {
            guard let key = states.first(where: { $0.1 == entry.state })?.0,
                  let count = Int(exactly: entry.count), counts[key] == nil else { throw invalid }
            counts[key] = count
        }
        return .init(itemID: id, attempt: attempt, revision: .init(rawValue: Int(wire.revision)), phase: phase, availability: available, phaseCounts: counts, resultSummary: wire.hasSummary ? wire.summary : nil, searchText: wire.searchText)
    }
}
#endif
