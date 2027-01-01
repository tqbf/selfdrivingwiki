#if os(macOS)
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import Testing
@testable import wikid
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiAPIContract
import WikiAPIGRPC
import WikiFSCore

/// The wiki.api.v1 read surface served on the daemon's Unix socket
/// (plans/single-application-api.md Phase 2, items 2–3): the six reads
/// answer with the fixture registry's data behind the session admission;
/// missing or invalid credentials fail typed UNAUTHENTICATED (D10 — the
/// same check the app–daemon service runs); unserved operations fail typed
/// UNIMPLEMENTED; unknown resources fail typed NOT_FOUND; and ReadContent
/// enforces its bounds.
@Suite("WikiApi socket reads", .serialized, .timeLimit(.minutes(4)))
struct WikiApiSocketTests {

    // MARK: - Fixture

    static let fixtureWikiID = "01HZY4WXQ8PJ7RKP3GV9X8QW2T"
    static let fixturePageID = "01JAAXQ8PJ7RKP3GV9X8QW2T00"
    static let fixtureSecondPageID = "01JAAXQ8PJ7RKP3GV9X8QW2T11"
    static let fixtureSourceID = "01JAAXQ8PJ7RKP3GV9X8QW2T22"
    static let fixtureUnknownID = "01JAAXQ8PJ7RKP3GV9X8QW2T99"
    static let fixturePageBody = "Fixture page body, served through ReadContent."
    static let fixtureSourceBytes = Data("Fixture source original bytes".utf8)
    static let fixtureDate = Date(timeIntervalSince1970: 1_700_000_000)
    static let fixtureHeadVersionID = "01JAAXQ8PJ7RKP3GV9X8QW2T33"

    /// The read seams this suite drives: the fixture wiki's data, expressed
    /// in the same reply shapes the app–daemon read handlers return.
    static func fixtureReads() -> WikiApiServiceProvider.Reads {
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
                Self.recordedGetPageReads.record()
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
                guard request.wikiID.value == fixtureWikiID else {
                    throw AppDaemonFailure(code: .wikiNotFound, message: "wiki not found")
                }
                Self.recordedSortOrder.set(request.sortOrder)
                return .with {
                    $0.pages = [
                        .with {
                            $0.pageID = AppDaemonPageId.with { $0.value = fixturePageID }
                            $0.title = "Fixture Page"
                            $0.createdAt = .init(date: fixtureDate)
                            $0.updatedAt = .init(date: fixtureDate)
                        },
                        .with {
                            $0.pageID = AppDaemonPageId.with { $0.value = fixtureSecondPageID }
                            $0.title = "Second Page"
                            $0.createdAt = .init(date: fixtureDate.addingTimeInterval(120))
                        },
                    ]
                }
            },
            getSource: { _, wikiID, sourceID in
                guard wikiID == fixtureWikiID, sourceID == fixtureSourceID else { return nil }
                return .init(
                    displayName: "Fixture Source",
                    mediaType: "application/pdf",
                    byteSize: UInt64(fixtureSourceBytes.count),
                    createdAt: fixtureDate)
            },
            readContent: { _, wikiID, target in
                switch target {
                case .pageBody(let pageID, nil)
                    where pageID == fixturePageID && wikiID == fixtureWikiID:
                    let bytes = Data(fixturePageBody.utf8)
                    return .init(data: bytes, totalSize: UInt64(bytes.count))
                case .pageBody(let pageID, .some(let versionID))
                    where pageID == fixturePageID && versionID == fixtureHeadVersionID
                        && wikiID == fixtureWikiID:
                    let bytes = Data(fixturePageBody.utf8)
                    return .init(data: bytes, totalSize: UInt64(bytes.count))
                case .sourceContent(let sourceID, nil)
                    where sourceID == fixtureSourceID && wikiID == fixtureWikiID:
                    return .init(data: fixtureSourceBytes, totalSize: UInt64(fixtureSourceBytes.count))
                default:
                    return nil
                }
            })
    }

    /// Records how many times the getPage seam read fired. GetPage's ONE-read
    /// contract (metadata and the head version id it publishes from a single
    /// store read) is asserted against this count: a reintroduced second
    /// read shows up as an extra seam call.
    private static let recordedGetPageReads = RecordedGetPageReads()

    private final class RecordedGetPageReads: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func record() {
            lock.withLock { value += 1 }
        }
        func reset() {
            lock.withLock { value = 0 }
        }
        var count: Int {
            lock.withLock { value }
        }
    }

    /// Records the sort order the listPages seam received, so the sort
    /// mapping is asserted on the request that reaches the store read.
    private static let recordedSortOrder = RecordedSortOrder()

    private final class RecordedSortOrder: @unchecked Sendable {
        private let lock = NSLock()
        private var value: AppDaemonListPagesRequest.SortOrder?
        func set(_ newValue: AppDaemonListPagesRequest.SortOrder) {
            lock.withLock { value = newValue }
        }
        var current: AppDaemonListPagesRequest.SortOrder? {
            lock.withLock { value }
        }
    }

    // MARK: - Harness

    /// One listener serving BOTH the app–daemon service and the WikiApi
    /// service over a private temp container (D3), with one session store:
    /// exactly the production wiring shape.
    private struct Harness {
        let container: URL
        let listener: DaemonGRPCListener
        let store: DaemonSessionStore
        let queueStore: QueueStore

        static func make() async throws -> Harness {
            let suffix = String(format: "%08llx", UInt64.random(in: 0 ..< UInt64.max))
            let base = URL(fileURLWithPath: "/tmp/wg-wikiapi-\(suffix)", isDirectory: true)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let store = DaemonSessionStore()
            let hub = DaemonRegistryEventHub()
            let queueStore = try QueueStore(
                databaseURL: base.appendingPathComponent("queue.sqlite", isDirectory: false))
            let provider = AppDaemonServiceProvider(
                store: store,
                hub: hub,
                handlers: .init(resolveWiki: { _ in AppDaemonResolveWikiReply() }))
            // The FULL served surface: reads AND uploads AND the job ledger
            // with its event hub — the same mount shape production runs, so
            // the all-served contract test can assert on the real wiring.
            let wikiAPI = WikiApiServiceProvider(
                authorizer: WikiApiAuthorizer(store: store),
                principal: { _ in WikiApiServiceProvider.Principal(login: NSUserName()) },
                reads: fixtureReads(),
                uploads: .sessions(WikiApiUploadSessions()),
                jobs: WikiApiJobOperations.jobs(
                    queueStore: queueStore,
                    uploadSessions: WikiApiUploadSessions(),
                    engine: WikiApiJobEngine(
                        enqueue: { _, request, dedupeKey in
                            try queueStore.enqueue(QueueItemRequest(
                                queue: request.queue, wikiID: request.wikiID,
                                payload: request.payload, dedupeKey: dedupeKey)).id
                        },
                        cancel: { _, itemID in try queueStore.markCancelled(id: itemID) },
                        retry: { _, itemID in try queueStore.retryItem(id: itemID) },
                        createSource: { _, _ in
                            SourceID(rawValue: ULID.generate())
                        }),
                    eventHub: WikiApiJobEventHub()))
            let listener = try DaemonGRPCListener(
                containerDirectory: base,
                provider: provider,
                wikiAPIProvider: wikiAPI,
                onShutdown: { store.revokeAll(); hub.closeAll() })
            try listener.start()
            try await listener.waitUntilServing(timeout: .seconds(10))
            return Harness(container: base, listener: listener, store: store,
                           queueStore: queueStore)
        }

        /// Mint one valid session bearer through the store — the same
        /// admission path the app–daemon bootstrap runs.
        func validBearer(connectionID: String) throws -> String {
            guard let offer = store.admissionOffer(
                socketPath: listener.socketPath, connectionID: connectionID),
                  let bearer = store.exchange(bootstrapHex: offer.bootstrapCredentialHex)
            else {
                throw WikiApiFailure(
                    code: .unavailable, reason: .unavailable,
                    message: "admission refused")
            }
            return bearer
        }

        func stop() async {
            await listener.stop()
            // Test-container cleanup is best-effort; a failure leaves a
            // temp dir for the next run's OS cleanup and cannot fail an
            // assertion.
            // swiftlint:disable:next silent_try_optional
            try? FileManager.default.removeItem(at: container)
        }
    }

    /// A raw WikiApi client over the socket (the WikiApi side has no
    /// session client wrapper yet — the app adopts wiki.api.v1 later).
    private final class WikiAPIClient {
        private let client: GRPCClient<HTTP2ClientTransport.Posix>
        private let stub: WikiAPIWikiApi.Client<HTTP2ClientTransport.Posix>
        private let runTask: Task<Void, Never>

        init(socketPath: String) throws {
            let transport = try HTTP2ClientTransport.Posix(
                target: .unixDomainSocket(path: socketPath, authority: "localhost"),
                transportSecurity: .plaintext)
            self.client = GRPCClient(transport: transport)
            self.stub = WikiAPIWikiApi.Client(wrapping: client)
            self.runTask = Task { [client] in
                do {
                    try await client.runConnections()
                } catch is CancellationError {
                    // Normal shutdown path.
                } catch {
                    // Transport death surfaces on the next call.
                }
            }
        }

        func close() {
            client.beginGracefulShutdown()
            runTask.cancel()
        }

        deinit {
            client.beginGracefulShutdown()
        }

        private static func callOptions() -> CallOptions {
            var options = CallOptions.defaults
            options.timeout = .seconds(5)
            return options
        }

        private static func authorization(_ bearerHex: String?) -> GRPCCore.Metadata {
            var metadata = GRPCCore.Metadata()
            if let bearerHex {
                metadata.addString("Bearer \(bearerHex)", forKey: "authorization")
            }
            return metadata
        }

        func getCapabilities(bearer: String?) async throws -> WikiAPIGetCapabilitiesReply {
            try await stub.getCapabilities(
                request: ClientRequest(
                    message: WikiAPIGetCapabilitiesRequest(),
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func listWikis(bearer: String?) async throws -> WikiAPIListWikisReply {
            try await stub.listWikis(
                request: ClientRequest(
                    message: WikiAPIListWikisRequest(),
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func getSource(wikiID: String, sourceID: String, bearer: String?) async throws
            -> WikiAPIGetSourceReply {
            try await stub.getSource(
                request: ClientRequest(
                    message: WikiAPIGetSourceRequest.with {
                        $0.wikiID = .with { $0.value = wikiID }
                        $0.sourceID = .with { $0.value = sourceID }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func getPage(wikiID: String, pageID: String, bearer: String?) async throws
            -> WikiAPIGetPageReply {
            try await stub.getPage(
                request: ClientRequest(
                    message: WikiAPIGetPageRequest.with {
                        $0.wikiID = .with { $0.value = wikiID }
                        $0.pageID = .with { $0.value = pageID }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func listPages(
            wikiID: String, sortBy: WikiAPIPageSortBy = .unspecified, bearer: String?
        ) async throws -> WikiAPIListPagesReply {
            try await stub.listPages(
                request: ClientRequest(
                    message: WikiAPIListPagesRequest.with {
                        $0.wikiID = .with { $0.value = wikiID }
                        $0.sortBy = sortBy
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func readContent(
            wikiID: String, reference: WikiAPIContentRef, offset: UInt64, limit: UInt32,
            bearer: String?
        ) async throws -> WikiAPIReadContentReply {
            try await stub.readContent(
                request: ClientRequest(
                    message: WikiAPIReadContentRequest.with {
                        $0.wikiID = .with { $0.value = wikiID }
                        $0.reference = reference
                        $0.offset = offset
                        $0.limit = limit
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func submitJob(wikiID: String, bearer: String?) async throws -> WikiAPISubmitJobReply {
            try await stub.submitJob(
                request: ClientRequest(
                    message: WikiAPISubmitJobRequest.with {
                        $0.wikiID = .with { $0.value = wikiID }
                        $0.submissionID = .with { $0.value = ULID.generate() }
                        $0.source = .with {
                            $0.sourceID = .with { $0.value = ULID.generate() }
                        }
                        $0.convert = .init()
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func findSubmission(
            wikiID: String, submissionID: String, bearer: String?
        ) async throws -> WikiAPIFindSubmissionReply {
            try await stub.findSubmission(
                request: ClientRequest(
                    message: WikiAPIFindSubmissionRequest.with {
                        $0.wikiID = .with { $0.value = wikiID }
                        $0.submissionID = .with { $0.value = submissionID }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func listJobs(wikiID: String, bearer: String?) async throws -> WikiAPIListJobsReply {
            try await stub.listJobs(
                request: ClientRequest(
                    message: WikiAPIListJobsRequest.with {
                        $0.wikiID = .with { $0.value = wikiID }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func getJob(wikiID: String, jobID: WikiAPIJobId, bearer: String?)
            async throws -> WikiAPIGetJobReply {
            try await stub.getJob(
                request: ClientRequest(
                    message: WikiAPIGetJobRequest.with {
                        $0.wikiID = .with { $0.value = wikiID }
                        $0.jobID = jobID
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func cancelJob(wikiID: String, jobID: String, bearer: String?)
            async throws -> WikiAPICancelJobReply {
            try await stub.cancelJob(
                request: ClientRequest(
                    message: WikiAPICancelJobRequest.with {
                        $0.wikiID = .with { $0.value = wikiID }
                        $0.jobID = .with { $0.value = jobID }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func retryJob(
            wikiID: String, jobID: String, submissionID: String, bearer: String?
        ) async throws -> WikiAPIRetryJobReply {
            try await stub.retryJob(
                request: ClientRequest(
                    message: WikiAPIRetryJobRequest.with {
                        $0.wikiID = .with { $0.value = wikiID }
                        $0.jobID = .with { $0.value = jobID }
                        $0.submissionID = .with { $0.value = submissionID }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func listJobChanges(
            wikiID: String, jobID: String, bearer: String?
        ) async throws -> WikiAPIListJobChangesReply {
            try await stub.listJobChanges(
                request: ClientRequest(
                    message: WikiAPIListJobChangesRequest.with {
                        $0.wikiID = .with { $0.value = wikiID }
                        $0.jobID = .with { $0.value = jobID }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func listJobConflicts(
            wikiID: String, jobID: String, bearer: String?
        ) async throws -> WikiAPIListJobConflictsReply {
            try await stub.listJobConflicts(
                request: ClientRequest(
                    message: WikiAPIListJobConflictsRequest.with {
                        $0.wikiID = .with { $0.value = wikiID }
                        $0.jobID = .with { $0.value = jobID }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func resolveJobConflict(
            wikiID: String, jobID: String, bearer: String?
        ) async throws -> WikiAPIResolveJobConflictReply {
            try await stub.resolveJobConflict(
                request: ClientRequest(
                    message: WikiAPIResolveJobConflictRequest.with {
                        $0.wikiID = .with { $0.value = wikiID }
                        $0.jobID = .with { $0.value = jobID }
                        $0.target = .with { $0.wikiIndex = .with { _ in } }
                        $0.revision = Data("rev".utf8)
                        $0.keepCurrent = .init()
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func watchJobs(
            wikiID: String, resumeCursor: WikiAPIJobEventCursor?, bearer: String?
        ) async throws -> Bool {
            // The typed failure surfaces while DRAINING the response body,
            // not on the call itself — consume the stream.
            try await stub.watchJobs(
                request: ClientRequest(
                    message: WikiAPIWatchJobsRequest.with {
                        $0.wikiID = .with { $0.value = wikiID }
                        if let resumeCursor { $0.resumeCursor = resumeCursor }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions()
            ) { response in
                for try await _ in response.messages {}
                return true
            }
        }
    }

    // MARK: - Failure assertions

    /// Unpack the rich status and require exactly one typed detail with the
    /// expected reason.
    private static func requireDetail(
        _ error: any Error, code: GRPCCore.RPCError.Code, reason: WikiAPIReason,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> WikiAPIErrorDetail {
        guard let rpcError = error as? RPCError else {
            Issue.record(
                "expected an RPCError, got \(type(of: error))", sourceLocation: sourceLocation)
            throw error
        }
        #expect(rpcError.code == code, "gRPC status \(rpcError.code), wanted \(code)",
                sourceLocation: sourceLocation)
        guard let status = try rpcError.unpackGoogleRPCStatus() else {
            Issue.record("RPC error carried no rich status", sourceLocation: sourceLocation)
            throw WikiApiFailure(code: .internalError, reason: .unspecified, message: "no status")
        }
        var details: [WikiAPIErrorDetail] = []
        for detail in status.details {
            if let any = detail.any {
                details.append(try WikiAPIErrorDetail(unpackingAny: any))
            }
        }
        #expect(details.count == 1, "expected exactly one typed detail, got \(details.count)",
                sourceLocation: sourceLocation)
        guard let detail = details.first else {
            throw WikiApiFailure(code: .internalError, reason: .unspecified, message: "no detail")
        }
        #expect(detail.reason == reason, "reason \(detail.reason), wanted \(reason)",
                sourceLocation: sourceLocation)
        #expect(detail.version == 1, sourceLocation: sourceLocation)
        return detail
    }

    private static func sourceContentRef(sourceID: String) -> WikiAPIContentRef {
        .with {
            $0.sourceContent = .with {
                $0.sourceID = .with { $0.value = sourceID }
            }
        }
    }

    // MARK: - The six reads

    @Test("GetCapabilities: D9 socket principal, version, bounds")
    func capabilitiesServesSocketPrincipal() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try WikiAPIClient(socketPath: harness.listener.socketPath)
        defer { client.close() }

        let reply = try await client.getCapabilities(bearer: try harness.validBearer(connectionID: "caps"))
        #expect(reply.contractVersion == WikiApiServiceProvider.contractVersion)
        #expect(reply.principal.login == NSUserName())
        #expect(!reply.principal.hasDisplayName)
        // SubmitJob is served: both v1 intent arms are advertised.
        #expect(reply.supportedIntents == WikiApiServiceProvider.supportedIntents)
        // The hub-backed mount advertises the watch feature; a mount
        // without the hub would answer an empty list.
        #expect(reply.features == ["job_watch"])
        #expect(reply.maxMessageBytes == WikiApiServiceProvider.maxMessageBytes)
        #expect(reply.maxReadBytes == WikiApiServiceProvider.maxReadBytes)
    }

    @Test("ListWikis matches the fixture registry")
    func listWikisMatchesRegistry() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try WikiAPIClient(socketPath: harness.listener.socketPath)
        defer { client.close() }

        let reply = try await client.listWikis(bearer: try harness.validBearer(connectionID: "wikis"))
        #expect(reply.wikis.count == 1)
        #expect(reply.wikis[0].wikiID.value == Self.fixtureWikiID)
        #expect(reply.wikis[0].displayName == "Fixture Wiki")
        // The registry's timestamps and home page ride the same row.
        #expect(reply.wikis[0].createdAt.date == Self.fixtureDate)
        #expect(reply.wikis[0].lastUsedAt.date == Self.fixtureDate.addingTimeInterval(60))
        #expect(reply.wikis[0].homePageID.value == Self.fixturePageID)
        #expect(!reply.hasNextPageCursor)
    }

    @Test("GetPage returns the fixture page with a content reference")
    func getPageReturnsFixturePage() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try WikiAPIClient(socketPath: harness.listener.socketPath)
        defer { client.close() }

        let reply = try await client.getPage(
            wikiID: Self.fixtureWikiID, pageID: Self.fixturePageID,
            bearer: try harness.validBearer(connectionID: "page"))
        #expect(reply.page.pageID.value == Self.fixturePageID)
        #expect(reply.page.title == "Fixture Page")
        #expect(reply.page.slug == "fixture-page")
        #expect(reply.page.versionNumber == 3)
        // The resolved head version id names the exact version on the page
        // AND its content reference, so the body read is pinned.
        #expect(reply.page.versionID.value == Self.fixtureHeadVersionID)
        #expect(reply.page.content.pageVersion.versionID.value == Self.fixtureHeadVersionID)
        // The authorship the app model carries.
        #expect(reply.page.hasCreatedBy)
        #expect(reply.page.createdBy == "fixture-agent")
        #expect(reply.page.hasLastEditedBy)
        #expect(reply.page.lastEditedBy == "fixture-editor")
        #expect(reply.page.content.pageVersion.pageID.value == Self.fixturePageID)
    }

    @Test("GetPage resolves the head version id in the ONE store read")
    func getPageResolvesHeadVersionIDWithoutASecondRead() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try WikiAPIClient(socketPath: harness.listener.socketPath)
        defer { client.close() }

        Self.recordedGetPageReads.reset()
        let reply = try await client.getPage(
            wikiID: Self.fixtureWikiID, pageID: Self.fixturePageID,
            bearer: try harness.validBearer(connectionID: "one-read"))
        // What this pins: the handler consumes ONE getPage seam read per RPC
        // and takes the reply's version pins from that PageRead. The seam
        // SHAPE carries no second closure (Reads has no pageHeadVersionID
        // member), so the two-read form is not expressible through Reads.
        // The executor arm that feeds the production seam is pinned
        // separately (DaemonStoreCommandExecutorTests
        // .getPageArmTakesBothFactsFromTheOneCombinedRead), and the store's
        // one-snapshot read by the StoreConcurrencyTests tripwire.
        #expect(Self.recordedGetPageReads.count == 1)
        #expect(reply.page.versionID.value == Self.fixtureHeadVersionID)
        #expect(reply.page.content.pageVersion.versionID.value == Self.fixtureHeadVersionID)
        #expect(reply.page.content.pageVersion.pageID.value == Self.fixturePageID)
    }

    @Test("ListPages returns the fixture rows")
    func listPagesReturnsFixtureRows() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try WikiAPIClient(socketPath: harness.listener.socketPath)
        defer { client.close() }

        let reply = try await client.listPages(
            wikiID: Self.fixtureWikiID, bearer: try harness.validBearer(connectionID: "pages"))
        #expect(reply.pages.count == 2)
        #expect(reply.pages[0].pageID.value == Self.fixturePageID)
        #expect(reply.pages[0].title == "Fixture Page")
        #expect(reply.pages[0].hasUpdatedAt)
        // Each row carries its creation time.
        #expect(reply.pages[0].createdAt.date == Self.fixtureDate)
        #expect(reply.pages[1].createdAt.date == Self.fixtureDate.addingTimeInterval(120))
        // An unspecified sort arrives at the store read as the default
        // (last updated first).
        #expect(Self.recordedSortOrder.current == .unspecified)
    }

    @Test("ListPages maps each sort_by onto the store read's sort order")
    func listPagesMapsEachSortBy() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try WikiAPIClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "sorts")

        let cases: [(WikiAPIPageSortBy, AppDaemonListPagesRequest.SortOrder)] = [
            (.lastUpdated, .updatedAt),
            (.titleAz, .title),
            (.newestFirst, .createdAt),
        ]
        for (sortBy, expectedOrder) in cases {
            Self.recordedSortOrder.set(.unspecified)
            _ = try await client.listPages(
                wikiID: Self.fixtureWikiID, sortBy: sortBy, bearer: bearer)
            #expect(
                Self.recordedSortOrder.current == expectedOrder,
                "sort_by \(sortBy) must reach the store read as \(expectedOrder)")
        }
    }

    @Test("GetSource returns the fixture source record")
    func getSourceReturnsFixtureSource() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try WikiAPIClient(socketPath: harness.listener.socketPath)
        defer { client.close() }

        let reply = try await client.getSource(
            wikiID: Self.fixtureWikiID, sourceID: Self.fixtureSourceID,
            bearer: try harness.validBearer(connectionID: "source"))
        #expect(reply.source.sourceID.value == Self.fixtureSourceID)
        #expect(reply.source.displayName == "Fixture Source")
        #expect(reply.source.mediaType == "application/pdf")
        #expect(reply.source.byteSize == UInt64(Self.fixtureSourceBytes.count))
    }

    @Test("ReadContent slices the fixture page body and source bytes")
    func readContentReturnsFixtureBytes() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try WikiAPIClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "content")

        let pageBody = Data(Self.fixturePageBody.utf8)
        let page = try await client.readContent(
            wikiID: Self.fixtureWikiID,
            reference: .with {
                $0.pageVersion = .with {
                    $0.pageID = .with { $0.value = Self.fixturePageID }
                }
            },
            offset: 8, limit: 16, bearer: bearer)
        #expect(page.data == pageBody.subdata(in: 8 ..< 24))
        #expect(page.nextOffset == 24)
        #expect(page.totalSize == UInt64(pageBody.count))

        let source = try await client.readContent(
            wikiID: Self.fixtureWikiID,
            reference: Self.sourceContentRef(sourceID: Self.fixtureSourceID),
            offset: 0, limit: UInt32(Self.fixtureSourceBytes.count), bearer: bearer)
        #expect(source.data == Self.fixtureSourceBytes)
        #expect(source.totalSize == UInt64(Self.fixtureSourceBytes.count))
        #expect(source.nextOffset == UInt64(Self.fixtureSourceBytes.count))

        // offset == totalSize reads the empty end.
        let tail = try await client.readContent(
            wikiID: Self.fixtureWikiID,
            reference: Self.sourceContentRef(sourceID: Self.fixtureSourceID),
            offset: UInt64(Self.fixtureSourceBytes.count), limit: 8, bearer: bearer)
        #expect(tail.data.isEmpty)
    }

    // MARK: - Authorization (D10)

    @Test("A missing bearer fails UNAUTHENTICATED with a typed detail")
    func missingBearerFailsUnauthenticated() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try WikiAPIClient(socketPath: harness.listener.socketPath)
        defer { client.close() }

        do {
            _ = try await client.listWikis(bearer: nil)
            Issue.record("anonymous listWikis must fail")
        } catch {
            _ = try Self.requireDetail(error, code: .unauthenticated, reason: .unauthenticated)
        }
    }

    @Test("D10: the same bearer check serves both services on the socket")
    func sameAuthorizationServesBothServices() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try WikiAPIClient(socketPath: harness.listener.socketPath)
        defer { client.close() }

        // The WikiApi service accepts the session minted through the
        // socket's ONE admission path.
        let bearer = try harness.validBearer(connectionID: "d10")
        let wikiReply = try await client.listWikis(bearer: bearer)
        #expect(wikiReply.wikis[0].wikiID.value == Self.fixtureWikiID)

        // The app–daemon service authorizes against the SAME store over the
        // same socket: a second session from the same admission path reads
        // through the app–daemon client.
        let appOffer = harness.store.admissionOffer(
            socketPath: harness.listener.socketPath, connectionID: "d10-app")
        let appClient = try AppDaemonSessionClient(admission: AppDaemonAdmission(
            socketPath: harness.listener.socketPath,
            bootstrapCredentialHex: appOffer?.bootstrapCredentialHex ?? "",
            daemonInstanceID: harness.store.daemonInstanceID,
            expiresAt: Date().addingTimeInterval(60)))
        defer { appClient.close() }
        try await appClient.bootstrap()
        _ = try await appClient.resolveWiki(.with {
            $0.id = .with { $0.value = Self.fixtureWikiID }
        })

        // Revoking BOTH sessions fails BOTH services with their typed
        // UNAUTHENTICATED failures — one authorization path (D10).
        harness.store.revokeSession(connectionID: "d10")
        harness.store.revokeSession(connectionID: "d10-app")
        do {
            _ = try await client.listWikis(bearer: bearer)
            Issue.record("revoked bearer must fail on WikiApi")
        } catch {
            _ = try Self.requireDetail(error, code: .unauthenticated, reason: .unauthenticated)
        }
        do {
            _ = try await appClient.resolveWiki(.with {
                $0.id = .with { $0.value = Self.fixtureWikiID }
            })
            Issue.record("revoked bearer must fail on the app–daemon service")
        } catch let failure as AppDaemonFailure {
            #expect(failure.code == .unauthenticated)
        } catch {
            Issue.record("expected AppDaemonFailure, got \(type(of: error))")
        }
    }

    // MARK: - Not-found and bounds

    @Test("Unknown page and source fail NOT_FOUND with per-arm reasons")
    func unknownResourcesFailNotFound() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try WikiAPIClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "notfound")

        do {
            _ = try await client.getPage(
                wikiID: Self.fixtureWikiID, pageID: Self.fixtureUnknownID,
                bearer: bearer)
            Issue.record("unknown page must fail")
        } catch {
            _ = try Self.requireDetail(error, code: .notFound, reason: .pageNotFound)
        }

        do {
            _ = try await client.getSource(
                wikiID: Self.fixtureWikiID, sourceID: Self.fixtureUnknownID,
                bearer: bearer)
            Issue.record("unknown source must fail")
        } catch {
            _ = try Self.requireDetail(error, code: .notFound, reason: .sourceNotFound)
        }

        do {
            _ = try await client.readContent(
                wikiID: Self.fixtureWikiID,
                reference: Self.sourceContentRef(sourceID: Self.fixtureUnknownID),
                offset: 0, limit: 16, bearer: bearer)
            Issue.record("unknown content must fail")
        } catch {
            _ = try Self.requireDetail(error, code: .notFound, reason: .sourceNotFound)
        }
    }

    @Test("ReadContent enforces the limit bound and offset rule")
    func readContentEnforcesBounds() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try WikiAPIClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "bounds")
        let reference = Self.sourceContentRef(sourceID: Self.fixtureSourceID)

        // limit 0 → REASON_INVALID_REQUEST.
        do {
            _ = try await client.readContent(
                wikiID: Self.fixtureWikiID, reference: reference,
                offset: 0, limit: 0, bearer: bearer)
            Issue.record("limit 0 must fail")
        } catch {
            _ = try Self.requireDetail(error, code: .invalidArgument, reason: .invalidRequest)
        }

        // limit above max_read_bytes → RESOURCE_EXHAUSTED + REASON_TOO_LARGE.
        do {
            _ = try await client.readContent(
                wikiID: Self.fixtureWikiID, reference: reference,
                offset: 0, limit: WikiApiServiceProvider.maxReadBytes + 1, bearer: bearer)
            Issue.record("oversize limit must fail")
        } catch {
            _ = try Self.requireDetail(error, code: .resourceExhausted, reason: .tooLarge)
        }

        // offset beyond the text → REASON_INVALID_REQUEST.
        do {
            _ = try await client.readContent(
                wikiID: Self.fixtureWikiID, reference: reference,
                offset: UInt64(Self.fixtureSourceBytes.count) + 1, limit: 8, bearer: bearer)
            Issue.record("offset past the end must fail")
        } catch {
            _ = try Self.requireDetail(error, code: .invalidArgument, reason: .invalidRequest)
        }
    }

    // MARK: - Every schema operation is served

    /// Phase 2 is complete: no operation of `wiki.api.v1` answers
    /// UNIMPLEMENTED. Each job operation answers with its honest typed
    /// behavior — success, a typed NOT_FOUND for an unknown job, a typed
    /// refusal from a wrong state, or the watch's typed resync failure for
    /// an unknown epoch — and GetCapabilities advertises `job_watch`, the
    /// feature gate that separates a watch-less server from this one.
    @Test("Every wiki.api.v1 operation is served")
    func everySchemaOperationIsServed() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try WikiAPIClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "all-served")
        // The fixture registry's wiki — ListPages must name a wiki the
        // fixture knows.
        let wikiID = WikiApiSocketTests.fixtureWikiID

        // Capabilities: the contract's first call, with the job_watch gate.
        let capabilities = try await client.getCapabilities(bearer: bearer)
        #expect(capabilities.contractVersion == 1)
        #expect(capabilities.features == ["job_watch"])

        // Reads (the fixture-backed ones; ListWikis/ListPages succeed on
        // the empty fixture registry).
        _ = try await client.listWikis(bearer: bearer)
        _ = try await client.listPages(wikiID: wikiID, bearer: bearer)

        // SubmitJob accepts a source-arm submission and creates the job.
        let submitted = try await client.submitJob(wikiID: wikiID, bearer: bearer)
        let jobID = submitted.job.jobID.value
        #expect(submitted.job.state == .queued)

        // FindSubmission finds it; an unknown id finds nothing (never an
        // error).
        let found = try await client.findSubmission(
            wikiID: wikiID, submissionID: submitted.job.submissionID.value,
            bearer: bearer)
        #expect(found.job.jobID.value == jobID)

        // ListJobs: acceptance-newest-first with the snapshot_cursor (the
        // job_watch feature advertises it).
        let listing = try await client.listJobs(wikiID: wikiID, bearer: bearer)
        #expect(listing.jobs.map(\.jobID.value) == [jobID])
        #expect(listing.hasSnapshotCursor)

        // GetJob on an unknown job: typed NOT_FOUND, not UNIMPLEMENTED.
        let unknown = WikiAPIJobId.with { $0.value = ULID.generate() }
        do {
            _ = try await client.getJob(wikiID: wikiID, jobID: unknown, bearer: bearer)
            Issue.record("an unknown job must fail")
        } catch {
            _ = try Self.requireDetail(error, code: .notFound, reason: .jobNotFound)
        }

        // ResolveJobConflict on a QUEUED job: the state refusal.
        do {
            _ = try await client.resolveJobConflict(
                wikiID: wikiID, jobID: jobID, bearer: bearer)
            Issue.record("resolving a queued job must fail")
        } catch {
            _ = try Self.requireDetail(
                error, code: .failedPrecondition, reason: .actionNotPermitted)
        }

        // ListJobChanges / ListJobConflicts on the queued job: empty pages
        // (nothing committed, nothing unresolved).
        let changes = try await client.listJobChanges(wikiID: wikiID, jobID: jobID, bearer: bearer)
        #expect(changes.changes.isEmpty)
        let conflicts = try await client.listJobConflicts(wikiID: wikiID, jobID: jobID, bearer: bearer)
        #expect(conflicts.conflicts.isEmpty)

        // RetryJob from QUEUED: the typed state refusal.
        do {
            _ = try await client.retryJob(
                wikiID: wikiID, jobID: jobID, submissionID: "01JALLSERVEDRETRY00000",
                bearer: bearer)
            Issue.record("retrying a queued job must fail")
        } catch {
            _ = try Self.requireDetail(
                error, code: .failedPrecondition, reason: .actionNotPermitted)
        }

        // WatchJobs is served: an unknown-epoch cursor fails the typed
        // RESYNC_REQUIRED (a watch-less server would fail UNIMPLEMENTED
        // before any epoch check).
        do {
            _ = try await client.watchJobs(
                wikiID: wikiID,
                resumeCursor: .with { $0.epoch = 7; $0.sequence = 1 }, bearer: bearer)
            Issue.record("an unknown epoch must fail resync")
        } catch {
            _ = try Self.requireDetail(
                error, code: .failedPrecondition, reason: .resyncRequired)
        }

        // CancelJob lands the job (the queue mirror), and a cancel on the
        // finished job returns it (idempotent, not an error).
        let cancelled = try await client.cancelJob(wikiID: wikiID, jobID: jobID, bearer: bearer)
        #expect(cancelled.job.state == .cancelled)
        let again = try await client.cancelJob(wikiID: wikiID, jobID: jobID, bearer: bearer)
        #expect(again.job.state == .cancelled)
    }
}
#endif
