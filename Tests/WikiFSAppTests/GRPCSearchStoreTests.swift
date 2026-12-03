#if os(macOS)
import Foundation
import GRPCCore
import SwiftProtobuf
import Testing
import WikiDaemonContract
import WikiDaemonGRPC
import WikiDaemonGRPCContract
@testable import WikiFSCore
@testable import wikid

@Suite(.serialized, .timeLimit(.minutes(3)))
struct GRPCSearchStoreTests {
    private struct Fixture {
        let directory: URL
        let daemon: WikiDaemon
        let handlers: AppDaemonServiceProvider.Handlers
        let wiki: WikiID
        let session = DaemonSessionStore.SessionContext(
            credentialHex: String(repeating: "a", count: 64), connectionID: "grpc-search-session")
        var wireWiki: AppDaemonWikiId { .with { $0.value = wiki.rawValue } }
        var search: AppDaemonSearchRequest {
            .with { $0.wikiID = wireWiki; $0.query = "ZebraQuantum"; $0.limit = 20 }
        }

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            daemon = WikiDaemon(containerDirectory: directory)
            handlers = makeGRPCStoreHandlers(daemon: daemon)
            do {
                wiki = try JSONDecoder().decode(WikiDescriptor.self,
                    from: #require(daemon.testFixtureCreateWiki(name: "gRPC search"))).id
            } catch {
                Self.remove(directory)
                throw error
            }
        }

        private static func remove(_ directory: URL) {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Fixture cleanup failed: \(error)") }
        }

        func cleanup() { Self.remove(directory) }

        func seed() async throws -> Set<String> {
            try await daemon.prepareWiki(wiki)
            let store = try daemon.resolvePreparedStore(wikiID: wiki)
            let page = try store.createPage(title: "ZebraQuantum Notes", body: "ZebraQuantum fusion program.")
            let source = try store.addSource(filename: "zebraquantum-report.pdf", data: Data("<pdf/>".utf8))
            let chat = try store.createChat(kind: .edit, title: "ZebraQuantum chat")
            _ = try store.appendChatMessages(chatID: chat.id, events: [.userText("Summarize ZebraQuantum.")])
            return ["page:\(page.id.rawValue)", "source:\(source.id.rawValue)", "chat:\(chat.id.rawValue)"]
        }

        func socketHits(_ operation: SearchRPCOperation) async throws -> [SearchRPCHit] {
            let payload = try SearchRPCWire.encode(SearchRPCRequest(wikiID: wiki.rawValue, operation: operation))
            let request = DaemonDomainRequest(requestID: ULID.generate(), family: .search,
                operation: DaemonDomainOperation.Search.search, payload: payload)
            let requestBytes = try JSONEncoder().encode(request)
            let bytes = await DaemonDomainSocketDispatcher(daemon: daemon).handle(requestBytes)
            let outer = try DaemonDomainWire.decodeReply(bytes)
            #expect(outer.error == nil)
            let reply = try JSONDecoder().decode(SearchRPCReply.self, from: #require(outer.payload))
            #expect(reply.version == SearchRPCVersion.current)
            if let error = reply.error { throw error }
            return try #require(reply.hits)
        }
    }

    private struct Hit: Equatable {
        let documentID: String
        let title: String
        let score: Double

        init(_ hit: SearchRPCHit) {
            documentID = hit.documentID
            title = hit.title
            score = hit.score
        }

        init(_ target: AppDaemonSearchDocumentTarget, title: String, score: Double) throws {
            switch target.target {
            case .page(let id): documentID = "page:\(id.value)"
            case .source(let id): documentID = "source:\(id.value)"
            case .chat(let id): documentID = "chat:\(id.value)"
            case nil: throw FixtureError.missingTarget
            }
            self.title = title
            self.score = score
        }
    }

    private enum FixtureError: Error { case missingTarget }

    @Test func searchMatchesLegacySocketOrderAndValues() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let expectedIDs = try await fixture.seed()
        let reply = try await fixture.handlers.search(fixture.session, fixture.search)
        let legacy = try await fixture.socketHits(.search(query: "ZebraQuantum", kinds: nil, limit: 20))
        let hits = try reply.hits.map { try Hit($0.target, title: $0.title, score: $0.score) }
        #expect(hits.count == legacy.count)
        #expect(Set(hits.map(\.documentID)) == expectedIDs)
        #expect(hits == legacy.map(Hit.init))
    }

    @Test func searchKindsFilterHappyPathMapsToWireAndFilters() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let expectedIDs = try await fixture.seed()
        var request = fixture.search
        request.kinds = [.page]
        let reply = try await fixture.handlers.search(fixture.session, request)
        let hits = try reply.hits.map { try Hit($0.target, title: $0.title, score: $0.score) }
        let pageID = try #require(expectedIDs.first { $0.hasPrefix("page:") })
        // The kinds filter reaches the wire (only page hits survive) even
        // though the fixture's non-page documents also match the query.
        #expect(hits.map(\.documentID) == [pageID])
    }

    @Test func autocompleteMatchesLegacyAndClampsDistance() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let expectedIDs = try await fixture.seed()
        var request = AppDaemonAutocompleteRequest.with {
            $0.wikiID = fixture.wireWiki; $0.prefix = "Zebra"; $0.editDistance = 2; $0.limit = 10
        }
        let reply = try await fixture.handlers.autocomplete(fixture.session, request)
        let hits = try reply.hits.map { try Hit($0.target, title: $0.title, score: $0.score) }
        let legacy = try await fixture.socketHits(.autocomplete(partial: "Zebra", kinds: nil, distance: 2, limit: 10))
        #expect(Set(hits.map(\.documentID)) == expectedIDs)
        #expect(hits == legacy.map(Hit.init))

        request.editDistance = .max
        let maximum = Int(UInt8.max)
        // Check the actual wire distance as well as the search result: the engine
        // may return the same completions for several distances.
        let wire = try SearchRPCWire.decode(GRPCStoreMapping.autocompleteRequest(request))
        #expect(wire.operation == .autocomplete(partial: "Zebra", kinds: nil, distance: maximum, limit: 10))
        let legacyMessage: String
        do {
            _ = try await fixture.socketHits(
                .autocomplete(partial: "Zebra", kinds: nil, distance: maximum, limit: 10))
            Issue.record("Expected Tantivy to reject the clamped distance")
            return
        } catch let error as SearchRPCError {
            #expect(error.code == .operationFailed)
            #expect(error.message.contains("Levenshtein distance of 255 is not allowed"))
            legacyMessage = error.message
        }
        do {
            _ = try await fixture.handlers.autocomplete(fixture.session, request)
            Issue.record("Expected the gRPC handler to surface the Tantivy failure")
        } catch let failure as AppDaemonFailure {
            #expect(failure.code == .operationFailed)
            #expect(failure.message == "Autocomplete failed: \(legacyMessage)")
        }
    }

    @Test func autocompleteRejectsUnknownKind() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let request = AppDaemonAutocompleteRequest.with {
            $0.wikiID = fixture.wireWiki; $0.prefix = "Zebra"; $0.kinds = [.UNRECOGNIZED(99)]
        }
        do {
            _ = try await fixture.handlers.autocomplete(fixture.session, request)
            Issue.record("Expected a typed unknown-kind failure")
        } catch let failure as AppDaemonFailure {
            #expect(failure.code == .invalidRequest)
            #expect(failure.message.contains("unknown document kind"))
        }
    }

    @Test func upgradeMatchesLegacyStoreEnvelopeStartReply() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let payload = try JSONEncoder().encode(DaemonSearchUpgradeStartRequest())
        let envelope = try GRPCStoreMapping.storeEnvelope(wikiID: fixture.wiki.rawValue,
            operation: DaemonStoreOperation.upgradeSearchIndex.rawValue, stamp: nil, payload: payload)
        let bytes = await fixture.daemon.storeOperationData(wikiID: fixture.wiki.rawValue,
            request: envelope, connectionID: fixture.session.connectionID)
        let outer = try DaemonDomainWire.decodeReply(bytes)
        #expect(outer.family == .store)
        #expect(outer.error == nil)
        let inner = try #require(outer.payload)
        #expect(try DaemonStoreWire.decodeReply(inner).error == nil)
        let legacy = try JSONDecoder().decode(DaemonSearchUpgradeStartReply.self,
            from: GRPCStoreMapping.decodedResult(from: inner))
        // The plain test executable has no bundled embedder.
        #expect(legacy.outcome == .embedderUnavailable)
        #expect(legacy.total == 0)
        let reply = try await fixture.handlers.upgradeSearchIndex(fixture.session, .with { $0.wikiID = fixture.wireWiki })
        switch legacy.outcome {
        case .started: #expect(reply.outcome == .started)
        case .notNeeded: #expect(reply.outcome == .notNeeded)
        case .embedderUnavailable: #expect(reply.outcome == .embedderUnavailable)
        }
        #expect(Int(exactly: reply.scannedTotal) == legacy.total)
    }

    @Test func coordinatorDispatchesAuthenticatedSearch() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let expectedIDs = try await fixture.seed()
        let sessions = DaemonSessionStore()
        let provider = DaemonGRPCAdmissionCoordinator.makeProvider(store: sessions, hub: DaemonRegistryEventHub(),
            listWikisHandler: { AppDaemonListWikisReply() }, registryMutations: fixture.handlers)
        sessions.seedBootstrapForFixtures(bootstrapHex: String(repeating: "b", count: 64),
            sessionHex: fixture.session.credentialHex, connectionID: fixture.session.connectionID)
        let response = try await provider.search(request: .init(
            metadata: ["authorization": "Bearer \(fixture.session.credentialHex)"], message: fixture.search),
            context: .init(descriptor: .init(fullyQualifiedService: "appdaemon.AppDaemon", method: "Search"),
                           remotePeer: "fixture", localPeer: "fixture", cancellation: .init()))
        let message = try response.message
        let hits = try message.hits.map { try Hit($0.target, title: $0.title, score: $0.score) }
        #expect(Set(hits.map(\.documentID)) == expectedIDs)
        // Authentication gates the provider; searchData selects the wiki from
        // the payload and takes no connection ID on either read route.
        let legacy = try await fixture.socketHits(.search(query: "ZebraQuantum", kinds: nil, limit: 20))
        #expect(hits == legacy.map(Hit.init))
    }
}
#endif
