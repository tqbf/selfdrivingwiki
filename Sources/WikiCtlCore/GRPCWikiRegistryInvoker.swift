#if os(macOS)
import WikiDaemonGRPCContract
import WikiFSCore

/// Uses the app's existing XPC connection for admission only. Each mutation
/// gets a fresh gRPC session and is submitted once, even if its reply is lost.
public struct GRPCWikiRegistryInvoker: WikiRegistryDaemonInvoker {
    private let connection: WikiDaemonConnection

    public init(connection: WikiDaemonConnection) {
        self.connection = connection
    }

    public func createWiki(name: String) async throws -> WikiDescriptor {
        let session = try await DaemonGRPCSession.bootstrap(connection: connection)
        defer { session.close() }
        let reply = try await session.createWiki(.with { $0.name = name })
        return try GRPCRegistryWireMapping.descriptor(reply.descriptor)
    }

    public func renameWiki(id: WikiID, to name: String) async throws -> Bool {
        let session = try await DaemonGRPCSession.bootstrap(connection: connection)
        defer { session.close() }
        try await session.renameWiki(.with {
            $0.id.value = id.rawValue
            $0.displayName = name
        })
        return true
    }

    public func deleteWiki(id: WikiID) async throws -> Bool {
        let session = try await DaemonGRPCSession.bootstrap(connection: connection)
        defer { session.close() }
        try await session.deleteWiki(.with { $0.id.value = id.rawValue })
        return true
    }
}
#endif
