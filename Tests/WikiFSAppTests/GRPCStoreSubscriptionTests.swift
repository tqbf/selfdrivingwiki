#if os(macOS)
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import Testing
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiFSCore
@testable import wikid

@Suite(.serialized, .timeLimit(.minutes(2)))
struct GRPCStoreSubscriptionTests {
    private typealias Stub = AppDaemonAppDaemon.Client<HTTP2ClientTransport.Posix>

    @Test func bootstrapCursorReplaysPostSnapshotWrite() async throws {
        try await Self.withFixture { daemon, wiki, stub, metadata in
            let store = try await daemon.domainCommandStore(wikiID: wiki)
            let deadline = ContinuousClock.now + .seconds(5)
            while daemon.storeEvents.ingestedSequenceCount(wikiID: wiki.rawValue) == 0,
                  ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let baseline = daemon.storeEvents.startCursor(wikiID: wiki)
            try #require(baseline.sequence > 0)
            let request = AppDaemonGetStoreSessionBootstrapRequest.with { $0.wikiID.value = wiki.rawValue }
            let bootstrap = try await stub.getStoreSessionBootstrap(
                request: .init(message: request, metadata: metadata), options: Self.options)
            #expect(bootstrap.daemonEpoch == daemon.daemonEpoch)
            #expect(bootstrap.eventCursorEpoch == baseline.epoch)
            #expect(bootstrap.eventCursorSequence == baseline.sequence)

            let page = try await store.createPage(title: "After bootstrap")
            let resume = Self.request(wiki, cursor: .with {
                $0.epoch = bootstrap.eventCursorEpoch
                $0.sequence = bootstrap.eventCursorSequence
            })
            _ = try await stub.subscribeEvents(
                request: .init(message: resume, metadata: metadata), options: Self.options
            ) { response in
                var events = response.messages.makeAsyncIterator()
                let event = try await Self.next(&events)
                try Self.check(event, wiki: wiki, page: page.id, epoch: baseline.epoch,
                               sequence: baseline.sequence + 1)
            }
        }
    }

    @Test func streamsStorePayloadsAndResumesIndependently() async throws {
        try await Self.withFixture { daemon, wiki, stub, metadata in
            let store = try await daemon.domainCommandStore(wikiID: wiki)
            // Wiki creation seeds Home. Wait for its async event before taking
            // the cursor so the first frame is for the page created below.
            let deadline = ContinuousClock.now + .seconds(5)
            while daemon.storeEvents.ingestedSequenceCount(wikiID: wiki.rawValue) == 0,
                  ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let baseline = daemon.storeEvents.startCursor(wikiID: wiki)
            try #require(baseline.sequence > 0, "The seeded Home event did not reach the store event log")
            let request = Self.request(wiki, cursor: .with {
                $0.epoch = baseline.epoch
                $0.sequence = baseline.sequence
            })
            _ = try await stub.subscribeEvents(
                request: .init(message: request, metadata: metadata), options: Self.options
            ) { response in
                var events = response.messages.makeAsyncIterator()
                let firstPage = try await store.createPage(title: "First")
                let first = try await Self.next(&events)
                try Self.check(first, wiki: wiki, page: firstPage.id, epoch: baseline.epoch,
                               sequence: baseline.sequence + 1)

                let secondPage = try await store.createPage(title: "Second")
                let second = try await Self.next(&events)
                try Self.check(second, wiki: wiki, page: secondPage.id, epoch: first.epoch,
                               sequence: first.sequence + 1)

                // Resume behind the first subscriber, while its stream is still open.
                let resume = Self.request(wiki, cursor: .with {
                    $0.epoch = first.epoch
                    $0.sequence = first.sequence
                })
                let third = try await stub.subscribeEvents(
                    request: .init(message: resume, metadata: metadata), options: Self.options
                ) { resumed in
                    var replay = resumed.messages.makeAsyncIterator()
                    let caughtUp = try await Self.next(&replay)
                    #expect(caughtUp == second)
                    let thirdPage = try await store.createPage(title: "Third")
                    let live = try await Self.next(&replay)
                    try Self.check(live, wiki: wiki, page: thirdPage.id, epoch: second.epoch,
                                   sequence: second.sequence + 1)
                    return live
                }
                let stillLive = try await Self.next(&events)
                #expect(stillLive == third)
            }
        }
    }

    @Test func wrongEpochReturnsTypedResyncRequired() async throws {
        try await Self.withFixture { daemon, wiki, stub, metadata in
            let baseline = daemon.storeEvents.startCursor(wikiID: wiki)
            let request = Self.request(wiki, cursor: .with {
                $0.epoch = baseline.epoch ^ 1
                $0.sequence = baseline.sequence
            })
            do {
                _ = try await stub.subscribeEvents(
                    request: .init(message: request, metadata: metadata), options: Self.options
                ) { response in
                    var events = response.messages.makeAsyncIterator()
                    return try await events.next()
                }
                Issue.record("Expected the invalid epoch to terminate the RPC with resync-required")
            } catch let error as RPCError {
                #expect(error.code == .failedPrecondition)
                #expect(AppDaemonFailure.error(from: error).code == .resyncRequired)
            }
        }
    }

    // The gRPC deadline bounds reads even if a producer never emits or finishes.
    private static var options: CallOptions {
        var options = CallOptions.defaults
        options.timeout = .seconds(10)
        options.waitForReady = true
        return options
    }

    private static func next<I: AsyncIteratorProtocol>(_ iterator: inout I) async throws -> AppDaemonDaemonEvent
    where I.Element == AppDaemonDaemonEvent {
        let event = try await iterator.next()
        return try #require(event, "Store stream ended before delivering the expected event")
    }

    private static func check(
        _ event: AppDaemonDaemonEvent, wiki: WikiID, page: PageID, epoch: UInt64, sequence: UInt64
    ) throws {
        #expect(event.epoch == epoch)
        #expect(event.sequence == sequence)
        try #require(event.event == .store(event.store))
        #expect(event.store.wikiID.value == wiki.rawValue)
        #expect(!event.store.changeToken.isEmpty)
        try #require(event.store.batch.count == 1)
        let change = event.store.batch[0]
        #expect(change.kind == .created)
        #expect(change.target == .page(.with { $0.id.value = page.rawValue }))
    }

    private static func request(_ wiki: WikiID, cursor: AppDaemonStoreEventCursor) -> AppDaemonSubscribeEventsRequest {
        .with {
            $0.families = [.store]
            $0.wikiID.value = wiki.rawValue
            $0.resumeCursor = cursor
        }
    }

    private static func withFixture(
        _ run: @escaping @Sendable (WikiDaemon, WikiID, Stub, Metadata) async throws -> Void
    ) async throws {
        // Keep the Unix socket path below Darwin's length limit, as in AppDaemonAdmissionTests.
        let suffix = String(UUID().uuidString.prefix(8))
        let directory = URL(fileURLWithPath: "/tmp/ws-\(suffix)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Fixture cleanup failed: \(error)") }
        }
        let daemon = WikiDaemon(containerDirectory: directory)
        let wikiData = try #require(daemon.testFixtureCreateWiki(name: "Store subscription"))
        let wiki = try JSONDecoder().decode(WikiDescriptor.self, from: wikiData).id
        let sessions = DaemonSessionStore()
        let hub = DaemonRegistryEventHub()
        let bearer = String(repeating: "a", count: 64)
        sessions.seedBootstrapForFixtures(bootstrapHex: String(repeating: "b", count: 64),
                                         sessionHex: bearer, connectionID: "store-subscription-fixture")
        let provider = DaemonGRPCAdmissionCoordinator.makeProvider(
            store: sessions, hub: hub, listWikisHandler: { AppDaemonListWikisReply() },
            registryMutations: makeGRPCStoreHandlers(daemon: daemon))
        let socketPath = directory.appendingPathComponent("events.sock").path
        let serverTransport = HTTP2ServerTransport.Posix(
            address: .unixDomainSocket(path: socketPath), transportSecurity: .plaintext)
        let server = GRPCServer(transport: serverTransport, services: [provider])
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.serve() }
            defer { group.cancelAll() }
            let transport = try HTTP2ClientTransport.Posix(
                target: .unixDomainSocket(path: socketPath, authority: "localhost"),
                transportSecurity: .plaintext)
            try await withGRPCClient(transport: transport) { client in
                defer { daemon.storeEvents.closeWikiDelivery(wiki) }
                try await run(daemon, wiki, Stub(wrapping: client), ["authorization": "Bearer \(bearer)"])
            }
        }
    }
}
#endif
