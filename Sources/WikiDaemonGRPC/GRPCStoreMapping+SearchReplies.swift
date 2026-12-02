#if os(macOS)
import Foundation
import SwiftProtobuf
import WikiDaemonContract
import WikiDaemonGRPCContract

extension GRPCStoreMapping {
    public static func searchReply(_ result: Data) throws -> AppDaemonSearchReply {
        let hits = try searchHits(result, operation: "Search").map { hit in
            let target = try searchTarget(hit, operation: "Search")
            return AppDaemonSearchHit.with {
                $0.target = target
                $0.title = hit.title
                $0.score = hit.score
            }
        }
        return .with { $0.hits = hits }
    }

    public static func autocompleteReply(_ result: Data) throws -> AppDaemonAutocompleteReply {
        let hits = try searchHits(result, operation: "Autocomplete").map { hit in
            let target = try searchTarget(hit, operation: "Autocomplete")
            return AppDaemonAutocompleteHit.with {
                $0.target = target
                $0.title = hit.title
                $0.score = hit.score
            }
        }
        return .with { $0.hits = hits }
    }

    public static func upgradeSearchIndexReply(_ result: Data) throws -> AppDaemonUpgradeSearchIndexReply {
        let dto = try decodeSearchReply(DaemonSearchUpgradeStartReply.self, from: result, operation: "UpgradeSearchIndex")
        guard let total = UInt64(exactly: dto.total) else {
            throw AppDaemonFailure(code: .storeUnexpected, message: "Invalid UpgradeSearchIndex scanned total")
        }
        return .with {
            switch dto.outcome {
            case .started: $0.outcome = .started
            case .notNeeded: $0.outcome = .notNeeded
            case .embedderUnavailable: $0.outcome = .embedderUnavailable
            }
            $0.scannedTotal = total
        }
    }

    private static func decodeSearchReply<T: Decodable>(_ type: T.Type, from result: Data, operation: String) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: result)
        } catch {
            throw AppDaemonFailure(code: .storeUnexpected, message: "Could not decode \(operation) reply")
        }
    }

    private static func searchHits(_ result: Data, operation: String) throws -> [SearchRPCHit] {
        let dto = try decodeSearchReply(SearchRPCReply.self, from: result, operation: operation)
        guard dto.version == SearchRPCVersion.current else {
            throw AppDaemonFailure(code: .storeUnexpected, message: "Unsupported \(operation) reply version")
        }
        if let error = dto.error {
            let code: AppDaemonFailure.Code = switch error.code {
            case .invalidRequest, .unsupportedVersion: .invalidRequest
            // Currently unreachable — searchData's error mapping only emits
            // .unavailable/.operationFailed — but kept for exhaustiveness if
            // the daemon later learns to classify unknown wikis.
            case .unknownWiki: .wikiNotFound
            case .unavailable: .unavailable
            case .operationFailed: .operationFailed
            }
            throw AppDaemonFailure(code: code, message: "\(operation) failed: \(error.message)")
        }
        guard let hits = dto.hits else {
            throw AppDaemonFailure(code: .storeUnexpected, message: "\(operation) reply is missing hits")
        }
        return hits
    }

    private static func searchTarget(_ hit: SearchRPCHit, operation: String) throws -> AppDaemonSearchDocumentTarget {
        let parts = hit.documentID.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == hit.kind else {
            throw AppDaemonFailure(code: .storeUnexpected, message: "Invalid \(operation) document target")
        }
        let id = String(parts[1])
        guard isCanonicalMutationRequestID(id) else {
            throw AppDaemonFailure(code: .storeUnexpected, message: "Invalid \(operation) document ID")
        }
        switch hit.kind {
        case "page": return .with { $0.page.value = id }
        case "source": return .with { $0.source.value = id }
        case "chat": return .with { $0.chat.value = id }
        default:
            throw AppDaemonFailure(code: .storeUnexpected, message: "Unknown \(operation) document kind")
        }
    }
}
#endif
