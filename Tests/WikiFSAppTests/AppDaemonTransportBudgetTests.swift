#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import WikiCtlCore
import WikiDaemonContract
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiFSCore
import WikiFSEngine
@testable import wikid

@Suite("App-daemon transport budget", .serialized, .timeLimit(.minutes(10)))
struct AppDaemonTransportBudgetTests {
    private enum Transport: String, CaseIterable { case xpc, grpc }
    private enum Operation: String, CaseIterable {
        case coldConnect, pageOpen, search, queueRoundTrip

        var count: Int {
            switch self {
            case .coldConnect: 4
            case .pageOpen, .search: 24
            case .queueRoundTrip: 6
            }
        }
    }

    private struct Samples: Encodable {
        let _schema = "v1: samplesMs maps operation names to wall-clock milliseconds in measurement order. loadAverage is the 1-minute host load before sampling."
        let transport: String
        let iterationCounts: [String: Int]
        let hostCPUCount: Int
        let loadAverage: Double
        let timestamp: String
        let samplesMs: [String: [Double]]
    }

    private final class Sink: NSObject, WikiDaemonEventSink, Sendable {
        func deliverEvent(_ payload: Data) {}
    }

    private struct Client {
        let store: RemoteWikiStore
        let search: () async throws -> Bool
        let enqueue: (QueueItemRequest) async throws -> QueueItem.ID
        let snapshot: () async throws -> QueueSnapshot
        let cancel: (QueueItem.ID) async throws -> Void
        let close: () -> Void
    }

    @Test func collectPairedSamples() async throws {
        // The Unix socket path must fit sockaddr_un.
        let directory = URL(fileURLWithPath: "tmp", isDirectory: true)
            .appendingPathComponent("ab-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Fixture cleanup failed: \(error)") }
        }
        let daemon = WikiDaemon(containerDirectory: directory)
        do { try await collect(in: directory, daemon: daemon) }
        catch {
            await daemon.shutdown()
            throw error
        }
        await daemon.shutdown()
    }

    private func collect(in directory: URL, daemon: WikiDaemon) async throws {
        let wiki = try createWiki(daemon, name: "Benchmark wiki")
        let secondary = try createWiki(daemon, name: "Secondary wiki")
        let store = try await daemon.domainCommandStore(wikiID: wiki)
        _ = try await daemon.domainCommandStore(wikiID: secondary)
        let query = "benchmarkneedle"
        let page = try await store.createPage(title: query)
        let source = try await store.addSource(filename: "benchmark.txt", data: Data("Queue fixture".utf8)).id
        let request = QueueItemRequest(queue: .ingestion, wikiID: wiki, payload: .init(sourceIDs: [source]))
        let queue = try QueueStore(databaseURL: directory.appendingPathComponent("queue.sqlite"))
        defer { queue.close() }
        // Keep the row in the active snapshot without starting a model or worker.
        let exporter = WikiDaemonExporter(daemon: daemon)
        try await DaemonWorkloadClient(proxy: exporter, xpcTimeout: 5).pause(.ingestion)
        let index = try await daemon.ensureSearchRuntime(wikiID: wiki)
        let hits = try await index.search(query: query, kinds: [.page], limit: 20)
        try #require(!hits.isEmpty, "The search index must contain the seeded page")

        let sessions = DaemonSessionStore()
        let hub = DaemonRegistryEventHub()
        let storeHandlers = makeGRPCStoreHandlers(daemon: daemon)
        let provider = AppDaemonServiceProvider(store: sessions, hub: hub, handlers: storeHandlers)
        let listener = try DaemonGRPCListener(
            containerDirectory: directory,
            provider: provider,
            wikiAPIProvider: WikiApiServiceProvider(
                authorizer: SessionAuthorizer(store: sessions),
                principal: { _ in WikiApiServiceProvider.Principal(login: NSUserName()) },
                reads: fixtureWikiApiReads(handlers: storeHandlers, daemon: daemon))) {
            sessions.revokeAll()
            hub.closeAll()
        }
        try listener.start()
        do {
            try await listener.waitUntilServing(timeout: .seconds(10))
            try await measure(wiki: wiki, page: page.id, request: request) { transport in
                switch transport {
                case .xpc: makeXPC(daemon: daemon, wiki: wiki, query: query)
                case .grpc: try await makeGRPC(sessions: sessions, listener: listener, wiki: wiki, query: query)
                }
            }
        } catch {
            await listener.stop()
            throw error
        }
        await listener.stop()
    }

    private func measure(
        wiki: WikiID, page: PageID, request: QueueItemRequest,
        connect: (Transport) async throws -> Client
    ) async throws {
        var load = 0.0
        try #require(getloadavg(&load, 1) == 1)
        let timestamp = ISO8601DateFormatter().string(from: Date())
        var samples: [Transport: [String: [Double]]] = [:]

        // Prime both paths before sampling. Cold means a fresh client session,
        // not a fresh daemon, runtime, or OS cache.
        for transport in Transport.allCases {
            let client = try await connect(transport)
            defer { client.close() }
            try await client.store.warmSession()
            _ = try await client.store.getPage(id: page)
            try #require(try await client.search())
            try await queueRoundTrip(client, request: request)
        }
        for iteration in 0..<Operation.coldConnect.count {
            for transport in order(iteration) {
                let start = ContinuousClock.now
                let client = try await connect(transport)
                defer { client.close() }
                try await client.store.warmSession()
                samples[transport, default: [:]][Operation.coldConnect.rawValue, default: []].append(milliseconds(since: start))
            }
        }

        let xpc = try await connect(.xpc)
        defer { xpc.close() }
        let grpc = try await connect(.grpc)
        defer { grpc.close() }
        let clients = [Transport.xpc: xpc, .grpc: grpc]
        for client in [xpc, grpc] { try await client.store.warmSession() }
        for operation in [Operation.pageOpen, .search, .queueRoundTrip] {
            for iteration in 0..<operation.count {
                for transport in order(iteration) {
                    let client = try #require(clients[transport])
                    let start = ContinuousClock.now
                    let elapsed: Double
                    switch operation {
                    case .pageOpen:
                        let result = try await client.store.getPage(id: page)
                        elapsed = milliseconds(since: start)
                        try #require(result.id == page)
                    case .search:
                        let found = try await client.search()
                        elapsed = milliseconds(since: start)
                        try #require(found)
                    case .queueRoundTrip:
                        elapsed = try await queueRoundTrip(client, request: request)
                    case .coldConnect:
                        preconditionFailure("Cold connect requires a fresh client")
                    }
                    samples[transport, default: [:]][operation.rawValue, default: []].append(elapsed)
                }
            }
        }
        let output = URL(fileURLWithPath: "tmp/benchmark-app-daemon-grpc", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        for transport in Transport.allCases {
            let values = try #require(samples[transport])
            let sample = Samples(transport: transport.rawValue, iterationCounts: values.mapValues(\.count),
                                 hostCPUCount: ProcessInfo.processInfo.processorCount,
                                 loadAverage: load, timestamp: timestamp, samplesMs: values)
            try encoder.encode(sample).write(to: output.appendingPathComponent("\(transport.rawValue)-samples.json"),
                                             options: .atomic)
        }
    }

    private func makeXPC(daemon: WikiDaemon, wiki: WikiID, query: String) -> Client {
        // An exporter is the daemon's per-connection XPC session. Invoke its
        // selectors directly rather than contacting the installed Mach service.
        let exporter = WikiDaemonExporter(daemon: daemon)
        exporter.registerEventSink(Sink())
        let transport = XPCStoreTransport(invoker: { wikiID, request, reply in
            exporter.storeOperation(wikiID, request: request, reply: reply)
        }, timeout: 5)
        let search = DaemonSearchClient(transport: { request, reply in
            exporter.search(request: request) { reply(.success($0)) }
        }, timeout: 5)
        let queue = DaemonWorkloadClient(proxy: exporter, xpcTimeout: 5)
        return Client(store: RemoteWikiStore(transport: transport, wikiID: wiki, callDeadline: 5), search: {
            try await !search.search(wikiID: wiki, query: query, kinds: [.page]).isEmpty
        }, enqueue: { try await queue.enqueue($0) }, snapshot: { try await queue.queueSnapshot() },
           cancel: { try await queue.cancelItem($0) }, close: {
            exporter.unregisterSink()
            exporter.dropStagedUploads()
        })
    }

    private func makeGRPC(
        sessions: DaemonSessionStore, listener: DaemonGRPCListener, wiki: WikiID, query: String
    ) async throws -> Client {
        let connectionID = UUID().uuidString
        let offer = try #require(sessions.admissionOffer(socketPath: listener.socketPath, connectionID: connectionID))
        do {
            let session = try AppDaemonSessionClient(admission: AppDaemonAdmission(
                socketPath: offer.socketPath, bootstrapCredentialHex: offer.bootstrapCredentialHex,
                daemonInstanceID: offer.daemonInstanceID, expiresAt: offer.expiresAt))
            do { try await session.bootstrap() }
            catch { session.close(); throw error }
            let transport = GRPCStoreTransport(session: session, deliverEvent: { _ in }, streamFailed: { _, error in
                Issue.record("Store event stream failed: \(error)")
            })
            let queue = GRPCQueueCommandClient(session: session)
            return Client(store: RemoteWikiStore(transport: transport, wikiID: wiki, callDeadline: 5), search: {
                let reply = try await session.search(.with {
                    $0.wikiID.value = wiki.rawValue
                    $0.query = query
                    $0.kinds = [.page]
                    $0.limit = 20
                })
                return !reply.hits.isEmpty
            }, enqueue: { try await queue.enqueue($0) }, snapshot: { try await queue.snapshot() },
               cancel: { try await queue.cancelItem($0) }, close: {
                session.close()
                _ = sessions.revokeSession(connectionID: connectionID)
            })
        } catch {
            _ = sessions.revokeSession(connectionID: connectionID)
            throw error
        }
    }

    @discardableResult
    private func queueRoundTrip(_ client: Client, request: QueueItemRequest) async throws -> Double {
        let start = ContinuousClock.now
        let id = try await client.enqueue(request)
        let snapshot = try await client.snapshot()
        let elapsed = milliseconds(since: start)
        try #require(snapshot.activeItems.contains { $0.id == id })
        // Do not grow the active snapshot or time cleanup as part of the RPCs.
        try await client.cancel(id)
        return elapsed
    }

    private func order(_ iteration: Int) -> [Transport] {
        iteration.isMultiple(of: 2) ? [.xpc, .grpc] : [.grpc, .xpc]
    }

    private func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let parts = start.duration(to: .now).components
        return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
    }

    private func createWiki(_ daemon: WikiDaemon, name: String) throws -> WikiID {
        try JSONDecoder().decode(WikiDescriptor.self, from: #require(daemon.testFixtureCreateWiki(name: name))).id
    }
}
#endif
