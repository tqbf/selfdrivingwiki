#if os(macOS)
import CryptoKit
import Foundation
import GRPCCore
import SwiftProtobuf
import Testing
@testable import WikiCtlCore
import WikiDaemonContract
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiFSCore
@testable import wikid

@Suite(.serialized, .timeLimit(.minutes(3)))
struct GRPCDedicatedPageStoreTests {
    private struct Fixture {
        let directory: URL
        let daemon: WikiDaemon
        let exporter: FixtureStoreExporter
        let handlers: AppDaemonServiceProvider.Handlers
        let wiki: WikiID
        let session = DaemonSessionStore.SessionContext(
            credentialHex: String(repeating: "a", count: 64), connectionID: "page-test-session")
        var wireWiki: AppDaemonWikiId { .with { $0.value = wiki.rawValue } }

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            daemon = WikiDaemon(containerDirectory: directory)
            exporter = FixtureStoreExporter(daemon: daemon)
            handlers = makeGRPCStoreHandlers(daemon: daemon)
            do {
                wiki = try JSONDecoder().decode(WikiDescriptor.self,
                    from: #require(daemon.testFixtureCreateWiki(name: "Dedicated pages"))).id
            } catch {
                do { try FileManager.default.removeItem(at: directory) }
                catch { Issue.record("Fixture cleanup failed: \(error)") }
                throw error
            }
        }

        func cleanup() {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Fixture cleanup failed: \(error)") }
        }

        func create(_ title: String, body: String) -> AppDaemonUpsertPageRequest {
            .with {
                $0.wikiID = wireWiki
                $0.title = title
                $0.body = Data(body.utf8)
                $0.expectation = .unrestricted(.init())
            }
        }

        func get(_ id: PageID) -> AppDaemonGetPageRequest {
            .with { $0.wikiID = wireWiki; $0.pageID.value = id.rawValue }
        }

        func xpc<Reply: Decodable>(_ type: Reply.Type, _ operation: DaemonStoreOperation,
                                   payload: Data, stamp: DaemonMutationStamp? = nil) async throws -> Reply {
            let transport = InProcessStoreTransport(invoker: { wiki, request, reply in
                exporter.storeOperation(wiki, request: request, reply: reply)
            })
            let envelope = try GRPCStoreMapping.storeEnvelope(wikiID: wiki.rawValue,
                operation: operation.rawValue, stamp: stamp, payload: payload)
            let reply = try await transport.send(.init(requestID: ULID.generate(), family: .store,
                operation: "store", payload: envelope))
            let inner = try #require(reply.payload)
            if let error = try DaemonStoreWire.decodeReply(inner).error { throw error }
            return try JSONDecoder().decode(type, from: GRPCStoreMapping.decodedResult(from: inner))
        }
    }

    @Test func roundTripMatchesLegacyXPC() async throws {
        let grpc = try Fixture()
        defer { grpc.cleanup() }
        let legacy = try Fixture()
        defer { legacy.cleanup() }
        let title = "A page with spaces"
        let body = "# Notes\nA café.\n"
        let upsert = try await grpc.handlers.upsertPage(grpc.session, grpc.create(title, body: body))
        let grpcID = PageID(rawValue: upsert.pageID.value)
        let grpcStore = try await grpc.daemon.domainCommandStore(wikiID: grpc.wiki)
        let grpcPage = try await grpcStore.getPage(id: grpcID)
        let get = try await grpc.handlers.getPage(grpc.session, grpc.get(grpcID))
        try #require(get.hasPage)
        #expect(get.page.pageID.value == grpcID.rawValue)
        #expect(get.page.hasCreatedAt && get.page.hasUpdatedAt)
        #expect(get.page.createdAt == Google_Protobuf_Timestamp(date: grpcPage.createdAt))
        #expect(get.page.updatedAt == Google_Protobuf_Timestamp(date: grpcPage.updatedAt))
        let listed = try await grpc.handlers.listPages(grpc.session, .with {
            $0.wikiID = grpc.wireWiki; $0.sortOrder = .title
        })
        let grpcRow = try #require(listed.pages.first { $0.pageID.value == grpcID.rawValue })
        #expect(grpcRow.pageID.value == grpcID.rawValue)
        #expect(grpcRow.updatedAt == get.page.updatedAt)

        let staging = legacy.daemon.storeCommandExecutor().payloadStaging
        let stamp = DaemonMutationStamp(requestID: ULID.generate(), expectedEpoch: legacy.daemon.daemonEpoch)
        let legacyUpsert = try await legacy.xpc(DaemonUpsertPageReply.self, .upsertPage,
            payload: JSONEncoder().encode(DaemonUpsertPageRequest(pageID: nil, title: title,
                rawBody: staging.commitCompleteBytes(Data(body.utf8)), expectation: .unrestricted,
                author: nil, provenance: [])), stamp: stamp)
        #expect(legacyUpsert.result.didCreate)
        #expect(legacyUpsert.outcome.stamp == stamp)
        #expect(legacyUpsert.outcome.status == .committed && upsert.outcome.status == .committed)
        let legacyID = PageID(rawValue: legacyUpsert.result.id)
        let legacyStore = try await legacy.daemon.domainCommandStore(wikiID: legacy.wiki)
        let legacyPage = try await legacyStore.getPage(id: legacyID)
        let legacyGet = try await legacy.xpc(DaemonGetPageReply.self, .getPage,
            payload: JSONEncoder().encode(DaemonGetPageRequest(id: legacyID.rawValue)))
        let legacyBody = try staging.consume(matching: legacyGet.body)
        let legacyList = try await legacy.xpc(DaemonListPagesReply.self, .listPages,
            payload: JSONEncoder().encode(DaemonListPagesRequest(sortBy: .titleAZ)))
        let legacyRow = try #require(legacyList.pages.first { $0.id == legacyID.rawValue })
        #expect(listed.pages.count == legacyList.pages.count)
        #expect(legacyRow.updatedAt == legacyGet.page.updatedAt)
        #expect(grpcRow.title == legacyRow.title)
        #expect(!listed.hasNextPageToken && legacyList.cursor.pageToken == nil)
        #expect(get.page.title == legacyGet.page.title && get.page.title == title)
        #expect(get.page.body == String(decoding: legacyBody, as: UTF8.self) && get.page.body == body)
        #expect(grpcPage.title == legacyPage.title)
        #expect(grpcPage.bodyMarkdown == legacyPage.bodyMarkdown)
        // Slug is persisted and present in XPC metadata, but absent from PageBody.
        #expect(grpcPage.slug == legacyPage.slug && legacyPage.slug == legacyGet.page.slug)
        // Independent writes have independent timestamps; each reply must match its own row.
        #expect(legacyGet.page.createdAt == legacyPage.createdAt)
        #expect(legacyGet.page.updatedAt == legacyPage.updatedAt)
    }

    @Test func expectedHeadDefaultsTargetAndRejectsStaleVersion() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let created = try await fixture.handlers.upsertPage(fixture.session, fixture.create("Before", body: "old"))
        let id = PageID(rawValue: created.pageID.value)
        let store = try await fixture.daemon.domainCommandStore(wikiID: fixture.wiki)
        let head = try #require(await store.pageHeadVersionID(pageID: id))
        var request = fixture.create("After", body: "new")
        request.expectation = .expectedHead(.with {
            $0.pageID = created.pageID; $0.expectedVersionID = head.rawValue
        })
        #expect(!request.hasTarget)
        let updated = try await fixture.handlers.upsertPage(fixture.session, request)
        #expect(updated.pageID == created.pageID)
        let newHead = try #require(await store.pageHeadVersionID(pageID: id))
        #expect(newHead != head)
        request.target = created.pageID
        request.body = Data("must not persist".utf8)
        do {
            _ = try await fixture.handlers.upsertPage(fixture.session, request)
            Issue.record("Expected a typed stale-head failure")
        } catch let failure as AppDaemonFailure {
            #expect(failure.code == .pageConflict)
        }
        #expect(try await store.pageHeadVersionID(pageID: id) == newHead)
        let page = try await store.getPage(id: id)
        #expect(page.title == "After" && page.bodyMarkdown == "new")
    }

    @Test func missingPageIsAbsentOnlyOnDedicatedRoute() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let missing = PageID(rawValue: ULID.generate())
        let reply = try await fixture.handlers.getPage(fixture.session, fixture.get(missing))
        #expect(!reply.hasPage)
        do {
            _ = try await fixture.xpc(DaemonGetPageReply.self, .getPage,
                payload: JSONEncoder().encode(DaemonGetPageRequest(id: missing.rawValue)))
            Issue.record("Expected legacy XPC to return a store error")
        } catch let error as DaemonStoreError {
            #expect(AppDaemonFailure(storeError: error).code == .pageNotFound)
        }
    }

    @Test func listCopiesExecutorTokensAndUsesLegacyBudget() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = try await fixture.daemon.domainCommandStore(wikiID: fixture.wiki)
        // Large summary titles force the executor's fixed encoded-byte budget to split the list.
        let titleBytes = 48 * 1024
        let rowCount = DaemonStoreLimits.listReplyBudgetEncodedBytes / titleBytes + 2
        for index in 0..<rowCount {
            let title = String(format: "%02d ", index) + String(repeating: "a", count: titleBytes)
            _ = try await store.createPage(title: title)
        }
        let ids = try await store.listPages(sortBy: .titleAZ).map(\.id.rawValue)
        struct LegacyList: Encodable {
            let sortBy: DaemonPageSortOrder = .titleAZ
            let pageToken: String?
        }
        var request = AppDaemonListPagesRequest.with {
            $0.wikiID = fixture.wireWiki; $0.sortOrder = .title; $0.byteBudget = 1
        }
        var token: String?
        var seen: [String] = []
        var issuedTokens: Set<String> = []
        for _ in ids {
            let current = try await fixture.handlers.listPages(fixture.session, request)
            let legacy = try await fixture.xpc(DaemonListPagesReply.self, .listPages,
                payload: JSONEncoder().encode(LegacyList(pageToken: token)))
            let echoed = current.hasNextPageToken ? current.nextPageToken : nil
            // Tokens are opaque and re-encoded by each transport's export
            // path, so raw bytes differ while the continuation stays equal
            // (the plan compares normalized values, not re-encoded bytes).
            // Assert semantic continuation equality instead of byte equality.
            if let echoed {
                let echoedToken = try JSONDecoder().decode(
                    DaemonStorePageToken.self, from: Data(base64Encoded: echoed) ?? Data())
                let legacyToken = try JSONDecoder().decode(
                    DaemonStorePageToken.self,
                    from: Data(base64Encoded: legacy.cursor.pageToken ?? "") ?? Data())
                #expect(echoedToken == legacyToken)
            } else {
                #expect(legacy.cursor.pageToken == nil)
            }
            let chunk = current.pages.map(\.pageID.value)
            try #require(!chunk.isEmpty)
            #expect(chunk == legacy.pages.map(\.id))
            seen += chunk
            guard let echoed else { break }
            try #require(issuedTokens.insert(echoed).inserted)
            request.continuationToken = echoed
            token = echoed
        }
        #expect(!issuedTokens.isEmpty)
        #expect(seen == ids)
    }

    @Test func stagedHandleIsSingleUseThroughLegacyUpsert() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let utf8 = "# Staged page\nUploaded café."
        let bytes = Data(utf8.utf8)
        let digest = Data(SHA256.hash(data: bytes))
        let handlers = fixture.handlers
        let session = fixture.session
        let upload = try await handlers.beginPayloadUpload(session, .with {
            $0.wikiID = fixture.wireWiki; $0.totalBytes = UInt64(bytes.count); $0.sha256 = digest
        })
        _ = try await handlers.appendPayloadChunk(session, .with {
            $0.uploadID = upload.uploadID; $0.chunk = bytes; $0.runningSha256 = digest
        })
        let committed = try await handlers.commitPayloadUpload(session, .with { $0.uploadID = upload.uploadID })
        try #require(committed.hasHandle)
        let staging = fixture.daemon.storeCommandExecutor().payloadStaging
        let handleID = String(decoding: committed.handle.id, as: UTF8.self)
        let handle = try staging.resolve(id: handleID, connectionID: session.connectionID)
        // Dedicated UpsertPage accepts bytes only. Pass the staged handle to the
        // legacy store command, over the same daemon session that uploaded it.
        let payload = try JSONEncoder().encode(DaemonUpsertPageRequest(pageID: nil, title: "Staged page",
            rawBody: handle, expectation: .unrestricted, author: nil, provenance: []))
        func upsert() async throws -> DaemonUpsertPageReply {
            let stamp = DaemonMutationStamp(requestID: ULID.generate(), expectedEpoch: fixture.daemon.daemonEpoch)
            let envelope = try GRPCStoreMapping.storeEnvelope(wikiID: fixture.wiki.rawValue,
                operation: DaemonStoreOperation.upsertPage.rawValue, stamp: stamp, payload: payload)
            let data = await fixture.daemon.storeOperationData(wikiID: fixture.wiki.rawValue,
                request: envelope, connectionID: session.connectionID)
            let outer = try JSONDecoder().decode(DaemonDomainReply.self, from: data)
            let inner = try #require(outer.payload)
            if let error = try DaemonStoreWire.decodeReply(inner).error { throw error }
            return try JSONDecoder().decode(DaemonUpsertPageReply.self,
                from: GRPCStoreMapping.decodedResult(from: inner))
        }
        let written = try await upsert()
        let id = PageID(rawValue: written.result.id)
        let read = try await handlers.getPage(session, fixture.get(id))
        #expect(read.hasPage && read.page.body == utf8)
        #expect(throws: DaemonStoreError.self) {
            try staging.resolve(id: handleID, connectionID: session.connectionID)
        }
        do {
            _ = try await upsert()
            Issue.record("Expected rejection when reusing the consumed handle")
        } catch let error as DaemonStoreError {
            guard case .unexpected(let detail) = error else {
                Issue.record("Expected a missing handle error, got \(error)")
                return
            }
            #expect(detail.contains("not found"))
        }
        let store = try await fixture.daemon.domainCommandStore(wikiID: fixture.wiki)
        #expect(try await store.getPage(id: id).bodyMarkdown == utf8)
    }

    @Test func identicalUnstampedUpsertsCommitWithDistinctServerStamps() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let request = fixture.create("Repeated page", body: "same content")
        let first = try await fixture.handlers.upsertPage(fixture.session, request)
        let second = try await fixture.handlers.upsertPage(fixture.session, request)
        #expect(first.pageID == second.pageID)
        for reply in [first, second] {
            #expect(reply.outcome.status == .committed)
            #expect(!reply.outcome.stamp.requestID.isEmpty)
            #expect(reply.outcome.stamp.expectedEpoch == fixture.daemon.daemonEpoch)
        }
        #expect(first.outcome.stamp.requestID != second.outcome.stamp.requestID)
    }

    @Test func coordinatorDispatchesAuthenticatedGetPage() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let created = try await fixture.handlers.upsertPage(fixture.session, fixture.create("Dispatched", body: "real store"))
        let store = DaemonSessionStore()
        let provider = DaemonGRPCAdmissionCoordinator.makeProvider(store: store, hub: DaemonRegistryEventHub(),
            listWikisHandler: { AppDaemonListWikisReply() }, registryMutations: fixture.handlers)
        store.seedBootstrapForFixtures(bootstrapHex: String(repeating: "b", count: 64),
            sessionHex: fixture.session.credentialHex, connectionID: fixture.session.connectionID)
        let reply = try await provider.getPage(request: .init(
            metadata: ["authorization": "Bearer \(fixture.session.credentialHex)"],
            message: fixture.get(PageID(rawValue: created.pageID.value))),
            context: .init(descriptor: .init(fullyQualifiedService: "appdaemon.AppDaemon", method: "GetPage"),
                           remotePeer: "fixture", localPeer: "fixture", cancellation: .init()))
        let message = try reply.message
        #expect(message.hasPage && message.page.pageID == created.pageID)
        #expect(message.page.title == "Dispatched" && message.page.body == "real store")
    }
}
#endif
