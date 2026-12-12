#if os(macOS)
import Foundation
import Testing
@testable import WikiCtlCore
import WikiDaemonContract
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiFSCore
@testable import wikid

@Suite(.serialized, .timeLimit(.minutes(3)))
struct GRPCStoreDispatchTests {
    private static let noRequestDTO: Set<DaemonStoreOperation> = [
        .getWikiIndex, .getWikiStrategy, .missingChatEmbeddingWork,
        .missingPageEmbeddingWork, .missingSourceEmbeddingWork,
    ]

    private struct Timeout: Error {}

    private func withSession(
        in directory: URL, handlers: AppDaemonServiceProvider.Handlers,
        run: (GRPCStoreTransport) async throws -> Void
    ) async throws {
        let sessions = DaemonSessionStore()
        let hub = DaemonRegistryEventHub()
        let provider = AppDaemonServiceProvider(store: sessions, hub: hub, handlers: handlers)
        let listener = try DaemonGRPCListener(containerDirectory: directory, provider: provider) {
            sessions.revokeAll()
            hub.closeAll()
        }
        try listener.start()
        defer { Task.detached { await listener.stop() } }
        try await listener.waitUntilServing(timeout: .seconds(10))
        let offer = try #require(sessions.admissionOffer(
            socketPath: listener.socketPath, connectionID: UUID().uuidString))
        let client = try AppDaemonSessionClient(admission: AppDaemonAdmission(
            socketPath: offer.socketPath, bootstrapCredentialHex: offer.bootstrapCredentialHex,
            daemonInstanceID: offer.daemonInstanceID, expiresAt: offer.expiresAt))
        defer { client.close() }
        try await client.bootstrap()
        try await run(GRPCStoreTransport(session: client))
    }

    private func makeDirectory() throws -> URL {
        // Keep the Unix socket path below the POSIX limit.
        let directory = URL(fileURLWithPath: "tmp", isDirectory: true)
            .appendingPathComponent("gd-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func remove(_ directory: URL) {
        do { try FileManager.default.removeItem(at: directory) }
        catch { Issue.record("Fixture cleanup failed: \(error)") }
    }

    private func send(_ operation: DaemonStoreOperation, payload: Data, wiki: WikiID,
                      transport: GRPCStoreTransport) async throws -> DaemonDomainReply {
        let envelope = try GRPCStoreMapping.storeEnvelope(
            wikiID: wiki.rawValue, operation: operation.rawValue, stamp: nil, payload: payload)
        let request = DaemonDomainRequest(requestID: UUID().uuidString, family: .store,
                                          operation: operation.rawValue, payload: envelope)
        return try await transport.send(request, sinkRegistrationID: nil)
    }

    @Test func malformedPayloadsReachEveryFamilyMapping() async throws {
        let directory = try makeDirectory()
        defer { remove(directory) }
        let daemon = WikiDaemon(containerDirectory: directory)
        let wiki = try createWiki(daemon)
        // The default handlers reject RPCs. Payload-free mappings must reach
        // those handlers even though the legacy payload is malformed.
        try await withSession(in: directory, handlers: .init(listWikis: { .init() })) { transport in
            let malformed = Data("not JSON".utf8)
            for operation in DaemonStoreOperation.allCases {
                switch GRPCStoreTransport.route(for: operation) {
                case .small, .list, .blob: break
                case .dedicated, .mutationPending, .notMapped: continue
                }
                do {
                    _ = try await send(operation, payload: malformed, wiki: wiki, transport: transport)
                    Issue.record("Unexpected success for \(operation)")
                } catch let failure as AppDaemonFailure {
                    let expected: AppDaemonFailure.Code = Self.noRequestDTO.contains(operation)
                        ? .unavailable : .invalidRequest
                    #expect(failure.code == expected, "\(operation): \(failure)")
                } catch {
                    #expect(!Self.noRequestDTO.contains(operation) && error is DecodingError,
                            "\(operation): \(error)")
                }
            }
        }
    }

    private func createWiki(_ daemon: WikiDaemon) throws -> WikiID {
        let data = try #require(daemon.testFixtureCreateWiki(name: "gRPC dispatch fixture"))
        return try JSONDecoder().decode(WikiDescriptor.self, from: data).id
    }

    private func legacyReply(_ operation: DaemonStoreOperation, payload: Data, wiki: WikiID,
                             exporter: WikiDaemonExporter) async throws -> Data {
        let envelope = try GRPCStoreMapping.storeEnvelope(
            wikiID: wiki.rawValue, operation: operation.rawValue, stamp: nil, payload: payload)
        let (stream, reply) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(1))
        exporter.storeOperation(wiki.rawValue, request: envelope) { data in
            reply.yield(data)
            reply.finish()
        }
        let data = try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                for await data in stream { return data }
                throw CancellationError()
            }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                throw Timeout()
            }
            defer { group.cancelAll() }
            return try #require(try await group.next())
        }
        let outer = try JSONDecoder().decode(DaemonDomainReply.self, from: data)
        return try GRPCStoreMapping.decodedResult(from: #require(outer.payload))
    }

    /// One entry of the staged work list the daemon returns for missing
    /// embedding work.
    private struct WorkItem: Decodable, Equatable {
        let id: String
        let text: String
    }

    private func workItems(handleID: String, wiki: WikiID,
                           transport: GRPCStoreTransport) async throws -> [WorkItem] {
        let request = try JSONEncoder().encode(DaemonPayloadReadRequest(handleID: handleID, chunkIndex: 0))
        let reply = try await send(.payloadRead, payload: request, wiki: wiki, transport: transport)
        return try workItems(in: #require(reply.payload))
    }

    private func workItems(handleID: String, wiki: WikiID,
                           exporter: WikiDaemonExporter) async throws -> [WorkItem] {
        let request = try JSONEncoder().encode(DaemonPayloadReadRequest(handleID: handleID, chunkIndex: 0))
        let legacy = try await legacyReply(.payloadRead, payload: request, wiki: wiki, exporter: exporter)
        return try workItems(in: legacy)
    }

    private func workItems(in payload: Data) throws -> [WorkItem] {
        let read = try JSONDecoder().decode(DaemonPayloadReadReply.self, from: payload)
        // Fixture payloads fit one chunk. A larger payload must fail here, not
        // pass on a compared prefix.
        try #require(read.isFinal)
        return try JSONDecoder().decode([WorkItem].self, from: read.bytes)
    }

    /// The daemon JSON-encodes the work list on every call, and JSONEncoder
    /// does not fix key order. Equal items can stage as different bytes, so
    /// this compares the decoded items and the count, not the payload digest.
    private func compareStagedWork<Request: Encodable, Reply: Decodable>(
        _ operation: DaemonStoreOperation, _ input: Request, as type: Reply.Type,
        workID: KeyPath<Reply, String>, itemCount: KeyPath<Reply, Int>,
        wiki: WikiID, transport: GRPCStoreTransport, exporter: WikiDaemonExporter
    ) async throws {
        let payload = try JSONEncoder().encode(input)
        let reply = try await send(operation, payload: payload, wiki: wiki, transport: transport)
        let legacy = try await legacyReply(operation, payload: payload, wiki: wiki, exporter: exporter)
        let decoder = JSONDecoder()
        let actual = try decoder.decode(type, from: #require(reply.payload))
        let expected = try decoder.decode(type, from: legacy)
        #expect(actual[keyPath: itemCount] == expected[keyPath: itemCount], "\(operation): item count")
        let actualItems = try await workItems(handleID: actual[keyPath: workID], wiki: wiki, transport: transport)
        let expectedItems = try await workItems(handleID: expected[keyPath: workID], wiki: wiki, exporter: exporter)
        #expect(actualItems == expectedItems, "\(operation): gRPC \(actualItems) vs legacy \(expectedItems)")
    }

    @Test func readRepliesMatchLegacyExporter() async throws {
        let directory = try makeDirectory()
        defer { remove(directory) }
        let daemon = WikiDaemon(containerDirectory: directory)
        let wiki = try createWiki(daemon)
        let exporter = WikiDaemonExporter(daemon: daemon)
        try await withSession(in: directory, handlers: makeGRPCStoreHandlers(daemon: daemon)) { transport in
            func compare<Input: Encodable, Reply: Decodable & Equatable>(
                _ operation: DaemonStoreOperation, _ input: Input, as type: Reply.Type,
                matches: (Reply, Reply) -> Bool = { $0 == $1 }
            ) async throws {
                let payload = try JSONEncoder().encode(input)
                let reply = try await send(operation, payload: payload, wiki: wiki, transport: transport)
                let legacy = try await legacyReply(operation, payload: payload, wiki: wiki, exporter: exporter)
                let decoder = JSONDecoder()
                let actual = try decoder.decode(type, from: #require(reply.payload))
                let expected = try decoder.decode(type, from: legacy)
                #expect(matches(actual, expected), "\(operation): gRPC \(actual) vs legacy \(expected)")
            }

            let missingID = wiki.rawValue
            try await compare(.sourceOrigin, DaemonSourceOriginRequest(sourceID: missingID), as: DaemonSourceOriginReply.self)
            try await compare(.pageOrigin, DaemonPageOriginRequest(pageID: missingID), as: DaemonPageOriginReply.self)
            try await compare(.getWikiStrategyState, DaemonGetWikiStrategyStateRequest(), as: DaemonGetWikiStrategyStateReply.self)
            try await compare(.listChats, DaemonListChatsRequest(), as: DaemonListChatsReply.self)
            try await compare(.listBookmarkNodes, DaemonListBookmarkNodesRequest(), as: DaemonListBookmarkNodesReply.self)
            try await compare(.listSources, DaemonListSourcesRequest(), as: DaemonListSourcesReply.self)
            try await compare(.getWikiStrategy, DaemonGetWikiStrategyRequest(), as: DaemonGetWikiStrategyReply.self)
            try await compareStagedWork(
                .missingSourceEmbeddingWork, DaemonMissingSourceEmbeddingWorkRequest(),
                as: DaemonMissingSourceEmbeddingWorkReply.self, workID: \.work.id, itemCount: \.itemCount,
                wiki: wiki, transport: transport, exporter: exporter)
            try await compareStagedWork(
                .missingPageEmbeddingWork, DaemonMissingPageEmbeddingWorkRequest(),
                as: DaemonMissingPageEmbeddingWorkReply.self, workID: \.work.id, itemCount: \.itemCount,
                wiki: wiki, transport: transport, exporter: exporter)
        }
    }
}
#endif
