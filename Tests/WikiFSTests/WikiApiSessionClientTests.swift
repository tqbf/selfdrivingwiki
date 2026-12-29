#if os(macOS)
import Foundation
import GRPCCore
import Testing
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiAPIContract
import WikiAPIGRPC
import WikiFSTypes

/// Behavioral contract of the app's typed `wiki.api.v1` session client
/// (the adoption vehicle of `plans/single-application-api.md` Phase 2
/// item 4): the client shares the app–daemon session's connection and
/// bearer, sends the typed request fields, decodes the wire replies, and
/// maps the contract's single `ErrorDetail` onto the app's
/// `AppDaemonFailure` vocabulary — including the identifier context the
/// store executor's error contract defines for not-found reads.
///
/// The suite drives the client against the real daemon listener (both
/// services on one socket, the production wiring shape), with the read
/// seams recording what the client's requests decoded into.
@Suite("WikiApi session client", .serialized, .timeLimit(.minutes(4)))
struct WikiApiSessionClientTests {

    // MARK: - Fixture

    static let fixtureWikiID = "01HZY4WXQ8PJ7RKP3GV9X8QW2T"
    static let fixturePageID = "01JAAXQ8PJ7RKP3GV9X8QW2T00"
    static let fixtureSourceID = "01JAAXQ8PJ7RKP3GV9X8QW2T22"
    static let fixtureUnknownID = "01JAAXQ8PJ7RKP3GV9X8QW2T99"
    static let fixtureHeadVersionID = "01JAAXQ8PJ7RKP3GV9X8QW2T33"
    static let fixturePageBody = "Fixture page body, served through ReadContent."
    static let fixtureDate = Date(timeIntervalSince1970: 1_700_000_000)

    /// Records the decoded requests the read seams receive, so tests can
    /// assert the fields the client put on the wire.
    private final class ReadRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var pages: [AppDaemonGetPageRequest] = []
        private var pageListings: [AppDaemonListPagesRequest] = []

        func recordPage(_ request: AppDaemonGetPageRequest) {
            lock.withLock { pages.append(request) }
        }

        func recordPageListing(_ request: AppDaemonListPagesRequest) {
            lock.withLock { pageListings.append(request) }
        }

        var recordedPages: [AppDaemonGetPageRequest] {
            lock.withLock { pages }
        }

        var recordedPageListings: [AppDaemonListPagesRequest] {
            lock.withLock { pageListings }
        }
    }

    /// The read seams this suite drives: the fixture wiki's data, with a
    /// recorder watching the page reads.
    private static func fixtureReads(recorder: ReadRecorder) -> WikiApiServiceProvider.Reads {
        .init(
            listWikis: { _ in
                AppDaemonListWikisReply.with {
                    $0.wikis = [AppDaemonWikiDescriptor.with {
                        $0.id = AppDaemonWikiId.with { $0.value = fixtureWikiID }
                        $0.displayName = "Fixture Wiki"
                        $0.createdAt = .init(date: fixtureDate)
                        $0.lastUsedAt = .init(date: fixtureDate.addingTimeInterval(60))
                        $0.homePageID = AppDaemonPageId.with { $0.value = fixturePageID }
                    }]
                }
            },
            getPage: { _, request in
                recorder.recordPage(request)
                guard request.wikiID.value == fixtureWikiID,
                      request.pageID.value == fixturePageID else {
                    return WikiApiServiceProvider.PageRead(
                        reply: AppDaemonGetPageReply(), headVersionID: nil)
                }
                return WikiApiServiceProvider.PageRead(
                    reply: .with {
                        $0.page = .with {
                            $0.pageID = AppDaemonPageId.with { $0.value = fixturePageID }
                            $0.title = "Fixture Page"
                            $0.slug = "fixture-page"
                            $0.body = fixturePageBody
                            $0.version = 3
                            $0.createdBy = "fixture-agent"
                            $0.lastEditedBy = "fixture-editor"
                            $0.createdAt = .init(date: fixtureDate)
                            $0.updatedAt = .init(date: fixtureDate)
                        }
                    },
                    headVersionID: fixtureHeadVersionID)
            },
            listPages: { _, request in
                recorder.recordPageListing(request)
                guard request.wikiID.value == fixtureWikiID else {
                    throw AppDaemonFailure(code: .wikiNotFound, message: "wiki not found")
                }
                return .with {
                    $0.pages = [
                        .with {
                            $0.pageID = AppDaemonPageId.with { $0.value = fixturePageID }
                            $0.title = "Fixture Page"
                            $0.createdAt = .init(date: fixtureDate)
                            $0.updatedAt = .init(date: fixtureDate)
                        },
                    ]
                }
            },
            getSource: { _, wikiID, sourceID in
                guard wikiID == fixtureWikiID, sourceID == fixtureSourceID else { return nil }
                return .init(
                    displayName: "Fixture Source",
                    mediaType: "application/pdf",
                    byteSize: 128,
                    createdAt: fixtureDate)
            },
            readContent: { _, wikiID, target in
                switch target {
                case .pageBody(let pageID, let versionID)
                    where pageID == fixturePageID && wikiID == fixtureWikiID
                        && (versionID == nil || versionID == fixtureHeadVersionID):
                    let bytes = Data(fixturePageBody.utf8)
                    return .init(data: bytes, totalSize: UInt64(bytes.count))
                default:
                    return nil
                }
            })
    }

    // MARK: - Harness

    /// One listener serving BOTH services over a private temp container
    /// (D3), one session store — exactly the production wiring shape.
    private struct Harness {
        let container: URL
        let listener: DaemonGRPCListener
        let store: DaemonSessionStore

        static func make(recorder: ReadRecorder) async throws -> Harness {
            let suffix = String(format: "%08llx", UInt64.random(in: 0 ..< UInt64.max))
            let base = URL(fileURLWithPath: "/tmp/wg-wikiapi-client-\(suffix)", isDirectory: true)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let store = DaemonSessionStore()
            let hub = DaemonRegistryEventHub()
            let provider = AppDaemonServiceProvider(
                store: store,
                hub: hub,
                handlers: .init(listWikis: { AppDaemonListWikisReply() }))
            let wikiAPI = WikiApiServiceProvider(
                authorizer: SessionAuthorizer(store: store),
                principal: { _ in WikiApiServiceProvider.Principal(login: NSUserName()) },
                reads: fixtureReads(recorder: recorder),
                // The production socket wiring names the session store's
                // per-process instance (DaemonGRPCAdmissionCoordinator).
                serverInstanceID: store.daemonInstanceID)
            let listener = try DaemonGRPCListener(
                containerDirectory: base,
                provider: provider,
                wikiAPIProvider: wikiAPI,
                onShutdown: { store.revokeAll(); hub.closeAll() })
            try listener.start()
            try await listener.waitUntilServing(timeout: .seconds(10))
            return Harness(container: base, listener: listener, store: store)
        }

        /// Mint one admitted session and the clients on top of it: the
        /// app–daemon bootstrap (the same path the app runs) and the
        /// wiki.api.v1 session client sharing its connection and bearer.
        func makeClients(connectionID: String) async throws
            -> (session: AppDaemonSessionClient, wikiAPI: WikiApiSessionClient) {
            guard let offer = store.admissionOffer(
                socketPath: listener.socketPath, connectionID: connectionID)
            else {
                throw WikiApiFailure(
                    code: .unavailable, reason: .unavailable, message: "admission refused")
            }
            let admission = AppDaemonAdmission(
                socketPath: offer.socketPath,
                bootstrapCredentialHex: offer.bootstrapCredentialHex,
                daemonInstanceID: offer.daemonInstanceID,
                expiresAt: offer.expiresAt)
            let session = try AppDaemonSessionClient(admission: admission)
            try await session.bootstrap()
            return (session, WikiApiSessionClient(session: session))
        }

        func stop(session: AppDaemonSessionClient) async {
            session.close()
            await listener.stop()
            // Test-container cleanup is best-effort; a failure leaves a
            // temp dir for the next run's OS cleanup and cannot fail an
            // assertion.
            // swiftlint:disable:next silent_try_optional
            try? FileManager.default.removeItem(at: container)
        }
    }

    private func withClients(
        connectionID: String,
        _ body: (WikiApiSessionClient, ReadRecorder) async throws -> Void
    ) async throws {
        let recorder = ReadRecorder()
        let harness = try await Harness.make(recorder: recorder)
        let (session, wikiAPI) = try await harness.makeClients(connectionID: connectionID)
        do {
            try await body(wikiAPI, recorder)
        } catch {
            await harness.stop(session: session)
            throw error
        }
        await harness.stop(session: session)
    }

    // MARK: - GetPage

    @Test("getPage sends the typed ids and decodes the page")
    func getPageDecodesTheWirePage() async throws {
        try await withClients(connectionID: "get-page") { wikiAPI, recorder in
            let reply = try await wikiAPI.getPage(
                wikiID: WikiID(rawValue: Self.fixtureWikiID),
                pageID: PageID(rawValue: Self.fixturePageID))

            // The request fields the client sent decoded into the seam's
            // app–daemon-shaped request unchanged.
            let seen = recorder.recordedPages
            #expect(seen.count == 1)
            #expect(seen.first?.wikiID.value == Self.fixtureWikiID)
            #expect(seen.first?.pageID.value == Self.fixturePageID)

            // The decoded reply model: the resolved head version id names
            // the exact version on the page AND its content reference, and
            // the authorship rides along.
            let page = reply.page
            #expect(page.pageID.value == Self.fixturePageID)
            #expect(page.title == "Fixture Page")
            #expect(page.slug == "fixture-page")
            #expect(page.versionNumber == 3)
            #expect(page.versionID.value == Self.fixtureHeadVersionID)
            #expect(page.createdBy == "fixture-agent")
            #expect(page.lastEditedBy == "fixture-editor")
            #expect(page.createdAt.date == Self.fixtureDate)
            #expect(page.updatedAt.date == Self.fixtureDate)
            guard case .pageVersion(let reference) = page.content.reference else {
                Issue.record("GetPage reply carried no pageVersion content reference")
                return
            }
            #expect(reference.pageID.value == Self.fixturePageID)
            #expect(reference.versionID.value == Self.fixtureHeadVersionID)
        }
    }

    @Test("getPage not-found maps to the store surface with identifier context")
    func getPageNotFoundCarriesIdentifierContext() async throws {
        try await withClients(connectionID: "get-page-missing") { wikiAPI, _ in
            do {
                _ = try await wikiAPI.getPage(
                    wikiID: WikiID(rawValue: Self.fixtureWikiID),
                    pageID: PageID(rawValue: Self.fixtureUnknownID))
                Issue.record("getPage of an unknown page must fail")
            } catch let failure as AppDaemonFailure {
                // Identical to the app–daemon path's typed surface.
                #expect(failure.code == .pageNotFound)
                #expect(failure.storeError == .notFound(Self.fixtureUnknownID))
            }
        }
    }

    // MARK: - ListPages

    @Test("listPages passes the cursor and sort, and decodes rows")
    func listPagesPassesCursorAndDecodesRows() async throws {
        try await withClients(connectionID: "list-pages") { wikiAPI, recorder in
            let reply = try await wikiAPI.listPages(
                wikiID: WikiID(rawValue: Self.fixtureWikiID),
                pageCursor: "cursor-1",
                sortBy: .titleAz)

            let seen = recorder.recordedPageListings
            #expect(seen.count == 1)
            #expect(seen.first?.wikiID.value == Self.fixtureWikiID)
            #expect(seen.first?.continuationToken == "cursor-1")
            // The sort reaches the store read as its matching order.
            #expect(seen.first?.sortOrder == .title)

            #expect(reply.pages.count == 1)
            #expect(reply.pages.first?.pageID.value == Self.fixturePageID)
            #expect(reply.pages.first?.title == "Fixture Page")
            #expect(reply.pages.first?.updatedAt.date == Self.fixtureDate)
            #expect(reply.pages.first?.createdAt.date == Self.fixtureDate)
            // The fixture serves the whole listing in one page, so the
            // reply is the last page: cursor absence means the end.
            #expect(!reply.hasNextPageCursor)
        }
    }

    @Test("listPages of an unknown wiki maps wikiNotFound through the wire")
    func listPagesUnknownWikiMapsWikiNotFound() async throws {
        try await withClients(connectionID: "list-pages-missing") { wikiAPI, _ in
            do {
                _ = try await wikiAPI.listPages(
                    wikiID: WikiID(rawValue: Self.fixtureUnknownID))
                Issue.record("listPages of an unknown wiki must fail")
            } catch let failure as AppDaemonFailure {
                // Seam threw AppDaemonFailure(.wikiNotFound); the provider
                // translated it to NOT_FOUND + REASON_WIKI_NOT_FOUND; the
                // client maps that back to the same typed family.
                #expect(failure.code == .wikiNotFound)
            }
        }
    }

    // MARK: - ListWikis

    @Test("listWikis decodes the registry page")
    func listWikisDecodesTheRegistry() async throws {
        try await withClients(connectionID: "list-wikis") { wikiAPI, _ in
            let reply = try await wikiAPI.listWikis()
            #expect(reply.wikis.count == 1)
            #expect(reply.wikis.first?.wikiID.value == Self.fixtureWikiID)
            #expect(reply.wikis.first?.displayName == "Fixture Wiki")
            #expect(reply.wikis.first?.createdAt.date == Self.fixtureDate)
            #expect(reply.wikis.first?.lastUsedAt.date == Self.fixtureDate.addingTimeInterval(60))
            #expect(reply.wikis.first?.homePageID.value == Self.fixturePageID)
            #expect(!reply.hasNextPageCursor)
        }
    }

    // MARK: - GetSource

    @Test("getSource decodes the record and maps sourceNotFound")
    func getSourceDecodesAndMapsNotFound() async throws {
        try await withClients(connectionID: "get-source") { wikiAPI, _ in
            let reply = try await wikiAPI.getSource(
                wikiID: WikiID(rawValue: Self.fixtureWikiID),
                sourceID: SourceID(rawValue: Self.fixtureSourceID))
            #expect(reply.source.sourceID.value == Self.fixtureSourceID)
            #expect(reply.source.displayName == "Fixture Source")
            #expect(reply.source.mediaType == "application/pdf")

            do {
                _ = try await wikiAPI.getSource(
                    wikiID: WikiID(rawValue: Self.fixtureWikiID),
                    sourceID: SourceID(rawValue: Self.fixtureUnknownID))
                Issue.record("getSource of an unknown source must fail")
            } catch let failure as AppDaemonFailure {
                #expect(failure.code == .sourceNotFound)
                #expect(failure.storeError == .sourceNotFound(Self.fixtureUnknownID))
            }
        }
    }

    // MARK: - ReadContent

    @Test("readContent decodes bytes, offsets, and the total size")
    func readContentDecodesBytesAndOffsets() async throws {
        try await withClients(connectionID: "read-content") { wikiAPI, _ in
            let expected = Data(Self.fixturePageBody.utf8)
            let reply = try await wikiAPI.readContent(
                wikiID: WikiID(rawValue: Self.fixtureWikiID),
                reference: .pageVersion(.with {
                    $0.pageID = .with { $0.value = Self.fixturePageID }
                }),
                offset: 0,
                limit: 1024)
            #expect(reply.data == expected)
            #expect(reply.totalSize == UInt64(expected.count))
            #expect(reply.nextOffset == UInt64(expected.count), "a full read ends at total_size")

            // A bounded slice at an offset.
            let tail = try await wikiAPI.readContent(
                wikiID: WikiID(rawValue: Self.fixtureWikiID),
                reference: .pageVersion(.with {
                    $0.pageID = .with { $0.value = Self.fixturePageID }
                }),
                offset: 8,
                limit: 1024)
            #expect(tail.data == expected.subdata(in: 8 ..< expected.count))
            #expect(tail.nextOffset == UInt64(expected.count))
        }
    }

    // MARK: - Failure mapping

    @Test("a revoked session surfaces as the typed unauthenticated failure")
    func revokedSessionMapsToUnauthenticated() async throws {
        let harness = try await Harness.make(recorder: ReadRecorder())
        let (session, wikiAPI) = try await harness.makeClients(connectionID: "revoked")
        do {
            harness.store.revokeSession(connectionID: "revoked")
            do {
                _ = try await wikiAPI.listWikis()
                Issue.record("a revoked session must fail")
            } catch let failure as AppDaemonFailure {
                #expect(failure.code == .unauthenticated)
                // The wire detail's server instance id rides through, so the
                // app keeps its daemon-session-rejection semantics.
                #expect(failure.daemonInstanceID == harness.store.daemonInstanceID)
                #expect(failure.isDaemonSessionRejection)
            }
            await harness.stop(session: session)
        } catch {
            await harness.stop(session: session)
            throw error
        }
    }
}
#endif
