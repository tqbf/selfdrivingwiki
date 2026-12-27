#if os(macOS)
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import Testing
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiAPIContract
import WikiAPIGRPC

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

    /// The read seams this suite drives: the fixture wiki's data, expressed
    /// in the same reply shapes the app–daemon read handlers return.
    static func fixtureReads() -> WikiApiServiceProvider.Reads {
        .init(
            listWikis: { _ in
                AppDaemonListWikisReply.with {
                    $0.wikis = [AppDaemonWikiDescriptor.with {
                        $0.id = AppDaemonWikiId.with { $0.value = fixtureWikiID }
                        $0.displayName = "Fixture Wiki"
                    }]
                }
            },
            getPage: { _, request in
                guard request.wikiID.value == fixtureWikiID,
                      request.pageID.value == fixturePageID else {
                    return AppDaemonGetPageReply()
                }
                return .with {
                    $0.page = .with {
                        $0.pageID = AppDaemonPageId.with { $0.value = fixturePageID }
                        $0.title = "Fixture Page"
                        $0.slug = "fixture-page"
                        $0.body = fixturePageBody
                        $0.version = 3
                        $0.createdAt = .init(date: fixtureDate)
                        $0.updatedAt = .init(date: fixtureDate)
                    }
                }
            },
            listPages: { _, request in
                guard request.wikiID.value == fixtureWikiID else {
                    throw AppDaemonFailure(code: .wikiNotFound, message: "wiki not found")
                }
                return .with {
                    $0.pages = [
                        .with {
                            $0.pageID = AppDaemonPageId.with { $0.value = fixturePageID }
                            $0.title = "Fixture Page"
                            $0.updatedAt = .init(date: fixtureDate)
                        },
                        .with {
                            $0.pageID = AppDaemonPageId.with { $0.value = fixtureSecondPageID }
                            $0.title = "Second Page"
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
                case .sourceContent(let sourceID, nil)
                    where sourceID == fixtureSourceID && wikiID == fixtureWikiID:
                    return .init(data: fixtureSourceBytes, totalSize: UInt64(fixtureSourceBytes.count))
                default:
                    return nil
                }
            })
    }

    // MARK: - Harness

    /// One listener serving BOTH the app–daemon service and the WikiApi
    /// service over a private temp container (D3), with one session store:
    /// exactly the production wiring shape.
    private struct Harness {
        let container: URL
        let listener: DaemonGRPCListener
        let store: DaemonSessionStore

        static func make() async throws -> Harness {
            let suffix = String(format: "%08llx", UInt64.random(in: 0 ..< UInt64.max))
            let base = URL(fileURLWithPath: "/tmp/wg-wikiapi-\(suffix)", isDirectory: true)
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
                reads: fixtureReads())
            let listener = try DaemonGRPCListener(
                containerDirectory: base,
                provider: provider,
                wikiAPIProvider: wikiAPI,
                onShutdown: { store.revokeAll(); hub.closeAll() })
            try listener.start()
            try await listener.waitUntilServing(timeout: .seconds(10))
            return Harness(container: base, listener: listener, store: store)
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

        func listPages(wikiID: String, bearer: String?) async throws -> WikiAPIListPagesReply {
            try await stub.listPages(
                request: ClientRequest(
                    message: WikiAPIListPagesRequest.with {
                        $0.wikiID = .with { $0.value = wikiID }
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

        func submitJob(bearer: String?) async throws -> WikiAPISubmitJobReply {
            try await stub.submitJob(
                request: ClientRequest(
                    message: WikiAPISubmitJobRequest(),
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func listJobChanges(bearer: String?) async throws -> WikiAPIListJobChangesReply {
            try await stub.listJobChanges(
                request: ClientRequest(
                    message: WikiAPIListJobChangesRequest(),
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func listJobConflicts(bearer: String?) async throws -> WikiAPIListJobConflictsReply {
            try await stub.listJobConflicts(
                request: ClientRequest(
                    message: WikiAPIListJobConflictsRequest(),
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func resolveJobConflict(bearer: String?) async throws -> WikiAPIResolveJobConflictReply {
            try await stub.resolveJobConflict(
                request: ClientRequest(
                    message: WikiAPIResolveJobConflictRequest(),
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func watchJobs(bearer: String?) async throws -> Bool {
            // The typed UNIMPLEMENTED failure surfaces while DRAINING the
            // response body, not on the call itself — consume the stream.
            try await stub.watchJobs(
                request: ClientRequest(
                    message: WikiAPIWatchJobsRequest(),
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
        #expect(reply.features.isEmpty)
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
        _ = try await appClient.listWikis()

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
            _ = try await appClient.listWikis()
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

    // MARK: - Unserved operations

    /// The next slice serves the change log, the conflict list and its
    /// resolution, and the watch stream; everything else this phase serves.
    @Test("The four unserved job operations fail UNIMPLEMENTED with a typed detail")
    func notServedOperationFailsUnimplemented() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try WikiAPIClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "jobs")

        func requireUnimplemented(
            _ name: String, sourceLocation: SourceLocation,
            _ operation: () async throws -> Void
        ) async {
            do {
                try await operation()
                Issue.record("\(name) is not served in this phase",
                             sourceLocation: sourceLocation)
            } catch {
                do {
                    let detail = try Self.requireDetail(
                        error, code: .unimplemented, reason: .notImplemented,
                        sourceLocation: sourceLocation)
                    #expect(!detail.message.isEmpty, sourceLocation: sourceLocation)
                    #expect(!detail.retryable, sourceLocation: sourceLocation)
                } catch {
                    Issue.record("\(error)", sourceLocation: sourceLocation)
                }
            }
        }

        await requireUnimplemented("ListJobChanges", sourceLocation: #_sourceLocation) {
            _ = try await client.listJobChanges(bearer: bearer)
        }
        await requireUnimplemented("ListJobConflicts", sourceLocation: #_sourceLocation) {
            _ = try await client.listJobConflicts(bearer: bearer)
        }
        await requireUnimplemented("ResolveJobConflict", sourceLocation: #_sourceLocation) {
            _ = try await client.resolveJobConflict(bearer: bearer)
        }
        await requireUnimplemented("WatchJobs", sourceLocation: #_sourceLocation) {
            _ = try await client.watchJobs(bearer: bearer)
        }
    }
}
#endif
