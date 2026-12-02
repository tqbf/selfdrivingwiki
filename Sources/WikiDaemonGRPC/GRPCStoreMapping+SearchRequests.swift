#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiDaemonGRPCContract

extension GRPCStoreMapping {
    public static func searchRequest(_ request: AppDaemonSearchRequest) throws -> Data {
        let wikiID = try searchWikiID(request.wikiID, present: request.hasWikiID, operation: "Search")
        guard let limit = Int(exactly: request.limit) else {
            throw AppDaemonFailure(code: .invalidRequest, message: "Search limit is out of range")
        }
        let kinds = try searchKinds(request.kinds, operation: "Search")
        return try SearchRPCWire.encode(SearchRPCRequest(
            wikiID: wikiID, operation: .search(query: request.query, kinds: kinds, limit: limit)))
    }

    public static func autocompleteRequest(_ request: AppDaemonAutocompleteRequest) throws -> Data {
        let wikiID = try searchWikiID(request.wikiID, present: request.hasWikiID, operation: "Autocomplete")
        guard let limit = Int(exactly: request.limit) else {
            throw AppDaemonFailure(code: .invalidRequest, message: "Autocomplete limit is out of range")
        }
        let kinds = try searchKinds(request.kinds, operation: "Autocomplete")
        return try SearchRPCWire.encode(SearchRPCRequest(
            wikiID: wikiID, operation: .autocomplete(
                partial: request.prefix, kinds: kinds, distance: Int(UInt8(clamping: request.editDistance)), limit: limit)))
    }

    public static func upgradeSearchIndexRequest(
        _ request: AppDaemonUpgradeSearchIndexRequest
    ) throws -> (wikiID: String, payload: Data) {
        let wikiID = try searchWikiID(request.wikiID, present: request.hasWikiID, operation: "UpgradeSearchIndex")
        return (wikiID, try JSONEncoder().encode(DaemonSearchUpgradeStartRequest()))
    }

    private static func searchWikiID(_ id: AppDaemonWikiId, present: Bool, operation: String) throws -> String {
        do {
            return try stagingWikiID(id, present: present)
        } catch {
            throw AppDaemonFailure(code: .invalidRequest, message: "\(operation) requires a valid wiki ID")
        }
    }

    private static func searchKinds(_ kinds: [AppDaemonSearchDocumentKind], operation: String) throws -> [String]? {
        if kinds.isEmpty { return nil }
        return try kinds.map { kind in
            switch kind {
            case .page: return "page"
            case .source: return "source"
            case .chat: return "chat"
            case .unspecified, .UNRECOGNIZED:
                throw AppDaemonFailure(code: .invalidRequest, message: "\(operation) has an unknown document kind")
            }
        }
    }
}
#endif
