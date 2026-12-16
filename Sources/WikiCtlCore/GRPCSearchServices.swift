#if os(macOS)
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiFSCore
import WikiFSTypes

public struct GRPCSearchServices: SearchServices {
    private let wikiID: WikiID
    private let connection: WikiDaemonConnection

    public init(wikiID: WikiID, connection: WikiDaemonConnection) {
        self.wikiID = wikiID
        self.connection = connection
    }

    private func admit() async throws -> AppDaemonSessionClient {
        do {
            return try await DaemonGRPCSession.bootstrap(connection: connection)
        } catch DaemonGRPCSession.StartFailure.bootstrapFailed(let failure?) {
            throw failure
        } catch {
            throw AppDaemonFailure(code: .unavailable, message: "Search session admission failed: \(error)")
        }
    }

    public func search(query: String, kinds: [TantivyDocumentKind], limit: Int) async throws -> [TantivyShadowSearchResult] {
        let limit = try Self.limit(limit)
        let session = try await admit()
        defer { session.close() }
        let reply = try await session.search(.with {
            $0.wikiID.value = wikiID.rawValue
            $0.query = query
            $0.kinds = kinds.map(Self.kind)
            $0.limit = limit
        })
        return try reply.hits.map { try Self.hit($0.target, title: $0.title, score: $0.score) }
    }

    public func autocomplete(partial: String, kinds: Set<TantivyDocumentKind>, distance: UInt8, limit: Int) async throws -> [TantivyShadowSearchResult] {
        let limit = try Self.limit(limit)
        let session = try await admit()
        defer { session.close() }
        let reply = try await session.autocomplete(.with {
            $0.wikiID.value = wikiID.rawValue
            $0.prefix = partial
            $0.kinds = kinds.sorted { $0.rawValue < $1.rawValue }.map(Self.kind)
            $0.editDistance = UInt32(distance)
            $0.limit = limit
        })
        return try reply.hits.map { try Self.hit($0.target, title: $0.title, score: $0.score) }
    }

    private static func limit(_ value: Int) throws -> UInt32 {
        guard let limit = UInt32(exactly: value) else {
            throw AppDaemonFailure(code: .invalidRequest, message: "Search limit is out of range")
        }
        return limit
    }

    private static func kind(_ value: TantivyDocumentKind) -> AppDaemonSearchDocumentKind {
        switch value {
        case .page: .page
        case .source: .source
        case .chat: .chat
        }
    }

    private static func hit(_ target: AppDaemonSearchDocumentTarget, title: String, score: Double) throws -> TantivyShadowSearchResult {
        let kind: TantivyDocumentKind
        let id: String
        switch target.target {
        case .page(let page): (kind, id) = (.page, page.value)
        case .source(let source): (kind, id) = (.source, source.value)
        case .chat(let chat): (kind, id) = (.chat, chat.value)
        case nil: throw AppDaemonFailure(code: .storeUnexpected, message: "Search hit has no document target")
        }
        guard !id.isEmpty else {
            throw AppDaemonFailure(code: .storeUnexpected, message: "Search hit has an empty document ID")
        }
        return .init(documentID: "\(kind.rawValue):\(id)", kind: kind, title: title, score: Float(score))
    }
}
#endif
