#if os(macOS)
import CryptoKit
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
import WikiFSTypes

/// The fixture data both authorization suites drive: the same wiki, page,
/// source, and bytes the socket suite serves, expressed in the app–daemon
/// reply shapes the reads seams take.
enum AuthorizationFixture {

    static let wikiID = "01HZY4WXQ8PJ7RKP3GV9X8QW2T"
    /// Another wiki — a caller asking for THIS wiki's id with a resource
    /// from `wikiID` must read not-found (the anti-probing rule).
    static let otherWikiID = "01HZY4WXQ8PJ7RKP3GV9X8QW3A"
    static let pageID = "01JAAXQ8PJ7RKP3GV9X8QW2T00"
    static let secondPageID = "01JAAXQ8PJ7RKP3GV9X8QW2T11"
    static let sourceID = "01JAAXQ8PJ7RKP3GV9X8QW2T22"
    static let unknownID = "01JAAXQ8PJ7RKP3GV9X8QW2T99"
    static let pageBody = "Authorization fixture page body."
    static let sourceBytes = Data("Authorization fixture source bytes".utf8)
    static let assertedLogin = "proxy-test-caller"

    /// The documented-default proxy credential and header keys.
    static let proxyCredential = "authorization-fixture-proxy-credential"
    static let proxyCredentialKey = "x-wiki-proxy-credential"
    static let proxyAssertionKey = "x-wiki-proxy-caller"

    static func reads() -> WikiApiServiceProvider.Reads {
        .init(
            listWikis: { _ in
                AppDaemonListWikisReply.with {
                    $0.wikis = [AppDaemonWikiDescriptor.with {
                        $0.id = AppDaemonWikiId.with { $0.value = wikiID }
                        $0.displayName = "Authorization Fixture Wiki"
                    }]
                }
            },
            getPage: { _, request in
                guard request.wikiID.value == wikiID,
                      request.pageID.value == pageID || request.pageID.value == secondPageID
                else {
                    return WikiApiServiceProvider.PageRead(
                        reply: AppDaemonGetPageReply(), headVersionID: nil)
                }
                return WikiApiServiceProvider.PageRead(
                    reply: .with {
                        $0.page = .with {
                            $0.pageID = AppDaemonPageId.with { $0.value = request.pageID.value }
                            $0.title = "Authorization Fixture Page"
                            $0.slug = "authorization-fixture-page"
                            $0.body = pageBody
                        }
                    },
                    headVersionID: nil)
            },
            listPages: { _, request in
                guard request.wikiID.value == wikiID else {
                    throw AppDaemonFailure(code: .wikiNotFound, message: "wiki not found")
                }
                return .with {
                    $0.pages = [.with {
                        $0.pageID = AppDaemonPageId.with { $0.value = pageID }
                        $0.title = "Authorization Fixture Page"
                    }]
                }
            },
            getSource: { _, wiki, source in
                guard wiki == wikiID, source == sourceID else { return nil }
                return .init(
                    displayName: "Authorization Fixture Source",
                    mediaType: "application/pdf",
                    byteSize: UInt64(sourceBytes.count))
            },
            readContent: { _, wiki, target in
                switch target {
                case .pageBody(let page, nil) where page == pageID && wiki == wikiID:
                    let bytes = Data(pageBody.utf8)
                    return .init(data: bytes, totalSize: UInt64(bytes.count))
                case .sourceContent(let source, nil) where source == sourceID && wiki == wikiID:
                    return .init(data: sourceBytes, totalSize: UInt64(sourceBytes.count))
                default:
                    return nil
                }
            })
    }

    /// The D9 socket principal: the local account, no display name.
    static func socketPrincipal(
        _ caller: WikiApiServiceProvider.JobCaller
    ) -> WikiApiServiceProvider.Principal {
        .init(login: NSUserName())
    }

    /// The trusted-proxy principal: the proxy's asserted login, carried by
    /// the admitted caller as its login.
    static func proxyPrincipal(
        _ caller: WikiApiServiceProvider.JobCaller
    ) -> WikiApiServiceProvider.Principal {
        .init(login: caller.login)
    }
}

/// A WikiApi client over EITHER listener transport, with metadata builders
/// for both authentications: the socket's session bearer and the proxy's
/// credential + identity assertion. @unchecked: the wrapped GRPCClient,
/// generated stub, and run Task are all Sendable; no mutable state.
private final class AuthorizationClient: @unchecked Sendable {
    private let client: GRPCClient<HTTP2ClientTransport.Posix>
    private let stub: WikiAPIWikiApi.Client<HTTP2ClientTransport.Posix>
    private let runTask: Task<Void, Never>

    convenience init(socketPath: String) throws {
        self.init(transport: try HTTP2ClientTransport.Posix(
            target: .unixDomainSocket(path: socketPath, authority: "localhost"),
            transportSecurity: .plaintext))
    }

    convenience init(loopbackPort: UInt16) throws {
        self.init(transport: try HTTP2ClientTransport.Posix(
            target: .ipv4(address: "127.0.0.1", port: Int(loopbackPort)),
            transportSecurity: .plaintext))
    }

    private init(transport: HTTP2ClientTransport.Posix) {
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

    /// One call's authentication, in either listener's vocabulary.
    struct Auth: Sendable {
        var bearer: String?
        var proxyCredential: String?
        var proxyCaller: String?

        static func socket(_ bearer: String) -> Auth {
            .init(bearer: bearer)
        }

        static func proxy(credential: String, caller: String) -> Auth {
            .init(proxyCredential: credential, proxyCaller: caller)
        }

        static let none = Auth()
    }

    private static func metadata(_ auth: Auth) -> GRPCCore.Metadata {
        var metadata = GRPCCore.Metadata()
        if let bearer = auth.bearer {
            metadata.addString("Bearer \(bearer)", forKey: "authorization")
        }
        if let proxyCredential = auth.proxyCredential {
            metadata.addString(proxyCredential, forKey: AuthorizationFixture.proxyCredentialKey)
        }
        if let proxyCaller = auth.proxyCaller {
            metadata.addString(proxyCaller, forKey: AuthorizationFixture.proxyAssertionKey)
        }
        return metadata
    }

    private func getCapabilities(_ auth: Auth) async throws -> WikiAPIGetCapabilitiesReply {
        try await stub.getCapabilities(
            request: ClientRequest(
                message: WikiAPIGetCapabilitiesRequest(),
                metadata: Self.metadata(auth)),
            options: Self.callOptions())
    }

    private func listWikis(_ auth: Auth) async throws -> WikiAPIListWikisReply {
        try await stub.listWikis(
            request: ClientRequest(
                message: WikiAPIListWikisRequest(),
                metadata: Self.metadata(auth)),
            options: Self.callOptions())
    }

    func getCapabilities(bearer: String?) async throws -> WikiAPIGetCapabilitiesReply {
        try await getCapabilities(.init(bearer: bearer))
    }

    func listWikis(bearer: String?) async throws -> WikiAPIListWikisReply {
        try await listWikis(.init(bearer: bearer))
    }

    func getCapabilities(proxyCredential: String?, proxyCaller: String?) async throws
        -> WikiAPIGetCapabilitiesReply {
        try await getCapabilities(.init(proxyCredential: proxyCredential, proxyCaller: proxyCaller))
    }

    func listWikis(proxyCredential: String?, proxyCaller: String?) async throws
        -> WikiAPIListWikisReply {
        try await listWikis(.init(proxyCredential: proxyCredential, proxyCaller: proxyCaller))
    }

    func getPage(wikiID: String, pageID: String, auth: Auth) async throws
        -> WikiAPIGetPageReply {
        try await stub.getPage(
            request: ClientRequest(
                message: WikiAPIGetPageRequest.with {
                    $0.wikiID = .with { $0.value = wikiID }
                    $0.pageID = .with { $0.value = pageID }
                },
                metadata: Self.metadata(auth)),
            options: Self.callOptions())
    }

    func getSource(wikiID: String, sourceID: String, auth: Auth) async throws
        -> WikiAPIGetSourceReply {
        try await stub.getSource(
            request: ClientRequest(
                message: WikiAPIGetSourceRequest.with {
                    $0.wikiID = .with { $0.value = wikiID }
                    $0.sourceID = .with { $0.value = sourceID }
                },
                metadata: Self.metadata(auth)),
            options: Self.callOptions())
    }

    func readContent(wikiID: String, sourceID: String, auth: Auth) async throws
        -> WikiAPIReadContentReply {
        try await stub.readContent(
            request: ClientRequest(
                message: WikiAPIReadContentRequest.with {
                    $0.wikiID = .with { $0.value = wikiID }
                    $0.reference = .with {
                        $0.sourceContent = .with {
                            $0.sourceID = .with { $0.value = sourceID }
                        }
                    }
                    $0.limit = UInt32(AuthorizationFixture.sourceBytes.count)
                },
                metadata: Self.metadata(auth)),
            options: Self.callOptions())
    }

    // MARK: Upload + submission + watch (the coexistence test's surface)

    func beginUpload(
        wikiID: String, uploadRequestID: String, totalBytes: UInt64, auth: Auth
    ) async throws -> WikiAPIBeginUploadReply {
        try await stub.beginUpload(
            request: ClientRequest(
                message: WikiAPIBeginUploadRequest.with {
                    $0.wikiID = .with { $0.value = wikiID }
                    $0.uploadRequestID = uploadRequestID
                    $0.displayName = "coexistence.pdf"
                    $0.mediaType = "application/pdf"
                    $0.totalBytes = totalBytes
                },
                metadata: Self.metadata(auth)),
            options: Self.callOptions())
    }

    func writeUpload(
        wikiID: String, uploadID: String, data: Data, auth: Auth
    ) async throws -> WikiAPIWriteUploadReply {
        try await stub.writeUpload(
            request: ClientRequest(
                message: WikiAPIWriteUploadRequest.with {
                    $0.wikiID = .with { $0.value = wikiID }
                    $0.uploadID = .with { $0.value = uploadID }
                    $0.offset = 0
                    $0.data = data
                },
                metadata: Self.metadata(auth)),
            options: Self.callOptions())
    }

    func finishUpload(
        wikiID: String, uploadID: String, sha256: Data, auth: Auth
    ) async throws -> WikiAPIFinishUploadReply {
        try await stub.finishUpload(
            request: ClientRequest(
                message: WikiAPIFinishUploadRequest.with {
                    $0.wikiID = .with { $0.value = wikiID }
                    $0.uploadID = .with { $0.value = uploadID }
                    $0.sha256 = sha256
                },
                metadata: Self.metadata(auth)),
            options: Self.callOptions())
    }

    func submitUploadJob(
        wikiID: String, submissionID: String, uploadID: String, sha256: Data, auth: Auth
    ) async throws -> WikiAPISubmitJobReply {
        try await stub.submitJob(
            request: ClientRequest(
                message: WikiAPISubmitJobRequest.with {
                    $0.wikiID = .with { $0.value = wikiID }
                    $0.submissionID = .with { $0.value = submissionID }
                    $0.upload = .with {
                        $0.uploadID = .with { $0.value = uploadID }
                        $0.sha256 = sha256
                    }
                    $0.convert = .init()
                },
                metadata: Self.metadata(auth)),
            options: Self.callOptions())
    }

    func findSubmission(
        wikiID: String, submissionID: String, auth: Auth
    ) async throws -> WikiAPIFindSubmissionReply {
        try await stub.findSubmission(
            request: ClientRequest(
                message: WikiAPIFindSubmissionRequest.with {
                    $0.wikiID = .with { $0.value = wikiID }
                    $0.submissionID = .with { $0.value = submissionID }
                },
                metadata: Self.metadata(auth)),
            options: Self.callOptions())
    }

    /// Open a WatchJobs stream and keep it open until the caller cancels the
    /// returned Task (the stream stays registered while it consumes).
    func watchJobsOpen(wikiID: String, auth: Auth) -> Task<Void, Never> {
        Task {
            do {
                _ = try await stub.watchJobs(
                    request: ClientRequest(
                        message: WikiAPIWatchJobsRequest.with {
                            $0.wikiID = .with { $0.value = wikiID }
                        },
                        metadata: Self.metadata(auth)),
                    options: Self.callOptions()
                ) { response in
                    for try await _ in response.messages {}
                    return [WikiAPIJobEvent]()
                }
            } catch is CancellationError {
                // The test cancelled the stream to end the scenario.
            } catch {
                // A stream that failed after registering is not a coexistence
                // finding; the streamCount assertions pinned registration.
            }
        }
    }
}

/// Unpack the rich status and require exactly one typed detail with the
/// expected reason (same unpacking the socket suite runs).
private func requireDetail(
    _ error: any Error, code: GRPCCore.RPCError.Code, reason: WikiAPIReason,
    sourceLocation: SourceLocation = #_sourceLocation
) throws -> WikiAPIErrorDetail {
    guard let rpcError = error as? RPCError else {
        Issue.record("expected an RPCError, got \(type(of: error))", sourceLocation: sourceLocation)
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

// MARK: - Suites

/// THE authorization suite written once and run against BOTH listeners
/// (D10, plans/single-application-api.md Phase 4): the Unix socket's session
/// bearer and the loopback listener's trusted-proxy credential + identity
/// assertion must admit and reject identically, because both mounts run the
/// same `WikiApiServiceProvider` authorization path.
@Suite("WikiApi authorization across listeners", .serialized, .timeLimit(.minutes(6)))
struct WikiApiAuthorizationTests {

    enum ListenerKind: CaseIterable, Sendable {
        case unixSocket
        case loopbackProxy
    }

    /// One started listener of the given kind plus a client for it.
    private struct Harness {
        let kind: ListenerKind
        let client: AuthorizationClient
        let socketPath: String?
        let loopbackPort: UInt16?
        let store: DaemonSessionStore?
        let teardown: @Sendable () async -> Void

        static func make(kind: ListenerKind) async throws -> Harness {
            switch kind {
            case .unixSocket:
                let suffix = String(format: "%08llx", UInt64.random(in: 0 ..< UInt64.max))
                let base = URL(fileURLWithPath: "/tmp/wg-authz-\(suffix)", isDirectory: true)
                try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
                let store = DaemonSessionStore()
                let hub = DaemonRegistryEventHub()
                let provider = AppDaemonServiceProvider(
                    store: store,
                    hub: hub,
                    handlers: .init(listWikis: { AppDaemonListWikisReply() }))
                let wikiAPI = WikiApiServiceProvider(
                    authorizer: WikiApiAuthorizer(store: store),
                    principal: AuthorizationFixture.socketPrincipal,
                    reads: AuthorizationFixture.reads())
                let listener = try DaemonGRPCListener(
                    containerDirectory: base,
                    provider: provider,
                    wikiAPIProvider: wikiAPI,
                    onShutdown: { store.revokeAll(); hub.closeAll() })
                try listener.start()
                try await listener.waitUntilServing(timeout: .seconds(10))
                let socketPath = listener.socketPath
                return Harness(
                    kind: kind,
                    client: try AuthorizationClient(socketPath: socketPath),
                    socketPath: socketPath,
                    loopbackPort: nil,
                    store: store,
                    teardown: { [listener] in
                        await listener.stop()
                        // Best-effort temp cleanup; a failure leaves a dir
                        // for OS cleanup and cannot fail an assertion.
                        // swiftlint:disable:next silent_try_optional
                        try? FileManager.default.removeItem(at: base)
                    })

            case .loopbackProxy:
                let proxy = TrustedProxyAuthenticator(
                    configuration: .init(sharedCredential: AuthorizationFixture.proxyCredential))
                let wikiAPI = WikiApiServiceProvider(
                    authorizer: WikiApiAuthorizer(authenticatingWith: proxy),
                    principal: AuthorizationFixture.proxyPrincipal,
                    reads: AuthorizationFixture.reads())
                let listener = ApplicationServerListener(
                    configuration: .init(port: 0), // ephemeral; port discovered at readiness
                    wikiAPIProvider: wikiAPI)
                try listener.start()
                try await listener.waitUntilServing(timeout: .seconds(10))
                guard let port = listener.listeningPort() else {
                    Issue.record("loopback listener reported no bound port")
                    await listener.stop()
                    throw WikiApiFailure(
                        code: .unavailable, reason: .unavailable,
                        message: "no bound port")
                }
                return Harness(
                    kind: kind,
                    client: try AuthorizationClient(loopbackPort: port),
                    socketPath: nil,
                    loopbackPort: port,
                    store: nil,
                    teardown: { [listener] in await listener.stop() })
            }
        }

        /// Mint one valid socket session bearer through the store.
        func validBearer(connectionID: String) throws -> String? {
            guard let store, let listenerSocketPath = socketPath,
                  let offer = store.admissionOffer(
                      socketPath: listenerSocketPath, connectionID: connectionID),
                  let bearer = store.exchange(bootstrapHex: offer.bootstrapCredentialHex)
            else {
                Issue.record("socket admission refused")
                return nil
            }
            return bearer
        }

        func stop() async {
            await teardown()
        }
    }

    // MARK: Shared admission

    @Test("Valid authentication reads the fixture registry on BOTH listeners", arguments: ListenerKind.allCases)
    func authorizedListWikis(kind: ListenerKind) async throws {
        let harness = try await Harness.make(kind: kind)
        defer { Task { await harness.stop() } }

        let reply: WikiAPIListWikisReply
        switch kind {
        case .unixSocket:
            reply = try await harness.client.listWikis(
                bearer: try harness.validBearer(connectionID: "authz-socket"))
        case .loopbackProxy:
            reply = try await harness.client.listWikis(
                proxyCredential: AuthorizationFixture.proxyCredential,
                proxyCaller: AuthorizationFixture.assertedLogin)
        }
        #expect(reply.wikis.count == 1)
        #expect(reply.wikis[0].wikiID.value == AuthorizationFixture.wikiID)
    }

    @Test("Missing authentication fails UNAUTHENTICATED on BOTH listeners", arguments: ListenerKind.allCases)
    func missingAuthenticationFailsUnauthenticated(kind: ListenerKind) async throws {
        let harness = try await Harness.make(kind: kind)
        defer { Task { await harness.stop() } }

        do {
            switch kind {
            case .unixSocket:
                _ = try await harness.client.listWikis(bearer: nil)
            case .loopbackProxy:
                _ = try await harness.client.listWikis(
                    proxyCredential: nil, proxyCaller: AuthorizationFixture.assertedLogin)
            }
            Issue.record("unauthenticated listWikis must fail")
        } catch {
            _ = try requireDetail(error, code: .unauthenticated, reason: .unauthenticated)
        }
    }

    @Test("GetCapabilities echoes the mount's resolved principal on BOTH listeners", arguments: ListenerKind.allCases)
    func capabilitiesEchoResolvedPrincipal(kind: ListenerKind) async throws {
        let harness = try await Harness.make(kind: kind)
        defer { Task { await harness.stop() } }

        let reply: WikiAPIGetCapabilitiesReply
        switch kind {
        case .unixSocket:
            // D9: the local account that runs the daemon, no display name.
            reply = try await harness.client.getCapabilities(
                bearer: try harness.validBearer(connectionID: "authz-caps"))
            #expect(reply.principal.login == NSUserName())
            #expect(!reply.principal.hasDisplayName)
        case .loopbackProxy:
            // The proxy's asserted login, no display name.
            reply = try await harness.client.getCapabilities(
                proxyCredential: AuthorizationFixture.proxyCredential,
                proxyCaller: AuthorizationFixture.assertedLogin)
            #expect(reply.principal.login == AuthorizationFixture.assertedLogin)
            #expect(!reply.principal.hasDisplayName)
        }
        #expect(reply.contractVersion == WikiApiServiceProvider.contractVersion)
    }

    // MARK: Anti-probing (resource scoping), on BOTH listeners

    @Test("A resource from another wiki answers NOT_FOUND on BOTH listeners", arguments: ListenerKind.allCases)
    func resourceFromAnotherWikiFailsNotFound(kind: ListenerKind) async throws {
        let harness = try await Harness.make(kind: kind)
        defer { Task { await harness.stop() } }
        let auth: AuthorizationClient.Auth = switch kind {
        case .unixSocket:
            .socket(try harness.validBearer(connectionID: "authz-scope") ?? "")
        case .loopbackProxy:
            .proxy(
                credential: AuthorizationFixture.proxyCredential,
                caller: AuthorizationFixture.assertedLogin)
        }

        // A PAGE that exists in the fixture wiki, requested under ANOTHER
        // wiki's id: not found, never leaked (contract anti-probing rule).
        do {
            _ = try await harness.client.getPage(
                wikiID: AuthorizationFixture.otherWikiID,
                pageID: AuthorizationFixture.pageID,
                auth: auth)
            Issue.record("cross-wiki page must fail")
        } catch {
            _ = try requireDetail(error, code: .notFound, reason: .pageNotFound)
        }

        // Same rule for a source.
        do {
            _ = try await harness.client.getSource(
                wikiID: AuthorizationFixture.otherWikiID,
                sourceID: AuthorizationFixture.sourceID,
                auth: auth)
            Issue.record("cross-wiki source must fail")
        } catch {
            _ = try requireDetail(error, code: .notFound, reason: .sourceNotFound)
        }

        // Same rule for content.
        do {
            _ = try await harness.client.readContent(
                wikiID: AuthorizationFixture.otherWikiID,
                sourceID: AuthorizationFixture.sourceID,
                auth: auth)
            Issue.record("cross-wiki content must fail")
        } catch {
            _ = try requireDetail(error, code: .notFound, reason: .sourceNotFound)
        }
    }
}

/// The trusted-proxy admission suite (Phase 4): the loopback listener's
/// shared-credential admission — valid requests succeed and echo the
/// asserted login; missing or wrong credentials and a missing assertion fail
/// typed UNAUTHENTICATED; the header keys are configuration.
@Suite("Application server trusted proxy", .serialized, .timeLimit(.minutes(4)))
struct ApplicationServerProxyTests {

    /// One started loopback listener; `configuration` injects the
    /// authenticator so tests can exercise custom header keys.
    private struct Harness {
        let client: AuthorizationClient
        let port: UInt16
        let teardown: @Sendable () async -> Void

        static func make(
            configuration: TrustedProxyAuthenticator.Configuration =
                .init(sharedCredential: AuthorizationFixture.proxyCredential)
        ) async throws -> Harness {
            let wikiAPI = WikiApiServiceProvider(
                authorizer: WikiApiAuthorizer(authenticatingWith: TrustedProxyAuthenticator(
                    configuration: configuration)),
                principal: AuthorizationFixture.proxyPrincipal,
                reads: AuthorizationFixture.reads())
            let listener = ApplicationServerListener(
                configuration: .init(port: 0),
                wikiAPIProvider: wikiAPI)
            try listener.start()
            try await listener.waitUntilServing(timeout: .seconds(10))
            guard let port = listener.listeningPort() else {
                Issue.record("loopback listener reported no bound port")
                await listener.stop()
                throw WikiApiFailure(
                    code: .unavailable, reason: .unavailable, message: "no bound port")
            }
            return Harness(
                client: try AuthorizationClient(loopbackPort: port),
                port: port,
                teardown: { [listener] in await listener.stop() })
        }

        func stop() async {
            await teardown()
        }
    }

    private static let proxy = (
        credential: AuthorizationFixture.proxyCredential,
        caller: AuthorizationFixture.assertedLogin
    )

    @Test("A valid proxy credential and identity assertion echoes the asserted login")
    func validAdmissionEchoesAssertedLogin() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }

        let reply = try await harness.client.getCapabilities(
            proxyCredential: Self.proxy.credential, proxyCaller: Self.proxy.caller)
        #expect(reply.principal.login == Self.proxy.caller)
        #expect(!reply.principal.hasDisplayName)
    }

    @Test("A missing proxy credential fails UNAUTHENTICATED")
    func missingCredentialFailsUnauthenticated() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }

        do {
            _ = try await harness.client.getCapabilities(
                proxyCredential: nil, proxyCaller: Self.proxy.caller)
            Issue.record("missing proxy credential must fail")
        } catch {
            _ = try requireDetail(error, code: .unauthenticated, reason: .unauthenticated)
        }
    }

    @Test("A wrong proxy credential fails UNAUTHENTICATED")
    func wrongCredentialFailsUnauthenticated() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }

        do {
            _ = try await harness.client.getCapabilities(
                proxyCredential: "not-the-shared-credential",
                proxyCaller: Self.proxy.caller)
            Issue.record("wrong proxy credential must fail")
        } catch {
            _ = try requireDetail(error, code: .unauthenticated, reason: .unauthenticated)
        }
    }

    @Test("A missing identity assertion fails UNAUTHENTICATED")
    func missingAssertionFailsUnauthenticated() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }

        do {
            _ = try await harness.client.getCapabilities(
                proxyCredential: Self.proxy.credential, proxyCaller: nil)
            Issue.record("missing identity assertion must fail")
        } catch {
            _ = try requireDetail(error, code: .unauthenticated, reason: .unauthenticated)
        }
    }

    @Test("The header keys are configuration: a custom key deployment admits")
    func customMetadataKeysAreConfiguration() async throws {
        let customCredentialKey = "x-deploy-proxy-secret"
        let customAssertionKey = "x-deploy-authenticated-user"
        let harness = try await Harness.make(configuration: .init(
            credentialMetadataKey: customCredentialKey,
            assertionMetadataKey: customAssertionKey,
            sharedCredential: AuthorizationFixture.proxyCredential))
        defer { Task { await harness.stop() } }

        // The DEFAULT keys carry nothing on this deployment: the credential
        // key is missing → unauthenticated even though the default keys are
        // populated exactly as the documented default deployment expects.
        do {
            _ = try await harness.client.getCapabilities(
                proxyCredential: Self.proxy.credential, proxyCaller: Self.proxy.caller)
            Issue.record("default keys must not be honored under custom keys")
        } catch {
            _ = try requireDetail(error, code: .unauthenticated, reason: .unauthenticated)
        }

        // The CUSTOM keys admit: the deployment's own header names work.
        let reply = try await rawGetCapabilities(port: harness.port) { metadata in
            metadata.addString(AuthorizationFixture.proxyCredential, forKey: customCredentialKey)
            metadata.addString(AuthorizationFixture.assertedLogin, forKey: customAssertionKey)
        }
        #expect(reply.principal.login == AuthorizationFixture.assertedLogin)
    }

    /// One raw GetCapabilities call with caller-built metadata (for
    /// deployments whose configured key names differ from the fixture's).
    private func rawGetCapabilities(
        port: UInt16,
        populate: (inout GRPCCore.Metadata) -> Void
    ) async throws -> WikiAPIGetCapabilitiesReply {
        let transport = try HTTP2ClientTransport.Posix(
            target: .ipv4(address: "127.0.0.1", port: Int(port)),
            transportSecurity: .plaintext)
        let client = GRPCClient(transport: transport)
        let stub = WikiAPIWikiApi.Client(wrapping: client)
        let runTask = Task { [client] in
            // swiftlint:disable:next silent_try_optional
            try? await client.runConnections()
        }
        defer {
            client.beginGracefulShutdown()
            runTask.cancel()
        }
        var metadata = GRPCCore.Metadata()
        populate(&metadata)
        var options = CallOptions.defaults
        options.timeout = .seconds(5)
        return try await stub.getCapabilities(
            request: ClientRequest(message: WikiAPIGetCapabilitiesRequest(), metadata: metadata),
            options: options)
    }

    /// A seam reply that names a DIFFERENT page than the request asked for
    /// is not found — the provider's anti-probing guard, never a leak.
    @Test("A seam reply naming another page fails NOT_FOUND")
    func mismatchedSeamReplyFailsNotFound() async throws {
        var reads = AuthorizationFixture.reads()
        reads.getPage = { _, request in
            // The seam answers with A page — but not the page the request
            // named (a mis-scoped mount). The provider must reject it.
            WikiApiServiceProvider.PageRead(
                reply: .with {
                    $0.page = .with {
                        $0.pageID = AppDaemonPageId.with { $0.value = AuthorizationFixture.secondPageID }
                        $0.title = "Leaked Page"
                    }
                },
                headVersionID: nil)
        }
        let wikiAPI = WikiApiServiceProvider(
            authorizer: WikiApiAuthorizer(authenticatingWith: TrustedProxyAuthenticator(
                configuration: .init(sharedCredential: AuthorizationFixture.proxyCredential))),
            principal: AuthorizationFixture.proxyPrincipal,
            reads: reads)
        let listener = ApplicationServerListener(
            configuration: .init(port: 0), wikiAPIProvider: wikiAPI)
        try listener.start()
        try await listener.waitUntilServing(timeout: .seconds(10))
        defer { Task { await listener.stop() } }
        guard let port = listener.listeningPort() else {
            Issue.record("loopback listener reported no bound port")
            return
        }
        let client = try AuthorizationClient(loopbackPort: port)
        defer { client.close() }

        do {
            _ = try await client.getPage(
                wikiID: AuthorizationFixture.wikiID,
                pageID: AuthorizationFixture.pageID,
                auth: .init(proxyCredential: AuthorizationFixture.proxyCredential,
                            proxyCaller: AuthorizationFixture.assertedLogin))
            Issue.record("a mis-scoped seam reply must fail")
        } catch {
            _ = try requireDetail(error, code: .notFound, reason: .pageNotFound)
        }
    }

    // MARK: - Admitted-caller coexistence (P5)

    /// Two proxy callers — two different asserted logins — work at the same
    /// time through the application listener: each opens an upload, submits a
    /// job, and watches the SAME wiki. Receipts, uploads, and streams stay
    /// distinct because ownership keys on the admitted caller's login (P5);
    /// a constant caller field would collapse every pair into one.
    @Test("Two proxy callers coexist: distinct uploads, receipts, and streams")
    func twoProxyCallersCoexist() async throws {
        let suffix = String(format: "%08llx", UInt64.random(in: 0 ..< UInt64.max))
        let base = URL(fileURLWithPath: "/tmp/wg-proxy-coexist-\(suffix)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer {
            // Best-effort temp cleanup; a leftover dir cannot fail an
            // assertion.
            // swiftlint:disable:next silent_try_optional
            try? FileManager.default.removeItem(at: base)
        }
        let queueStore = try QueueStore(
            databaseURL: base.appendingPathComponent("queue.sqlite", isDirectory: false))
        let uploadSessions = WikiApiUploadSessions()
        let eventHub = WikiApiJobEventHub()
        let engine = WikiApiJobEngine(
            enqueue: { _, request, dedupeKey in
                try queueStore.enqueue(QueueItemRequest(
                    queue: request.queue, wikiID: request.wikiID,
                    payload: request.payload, dedupeKey: dedupeKey,
                    retryOfJobID: request.retryOfJobID)).id
            },
            cancel: { _, itemID in try queueStore.markCancelled(id: itemID) },
            retry: { _, itemID in try queueStore.retryItem(id: itemID) },
            createSource: { _, _ in SourceID(rawValue: ULID.generate()) })
        let wikiAPI = WikiApiServiceProvider(
            authorizer: WikiApiAuthorizer(authenticatingWith: TrustedProxyAuthenticator(
                configuration: .init(sharedCredential: AuthorizationFixture.proxyCredential))),
            principal: AuthorizationFixture.proxyPrincipal,
            reads: AuthorizationFixture.reads(),
            uploads: .sessions(uploadSessions),
            jobs: WikiApiJobOperations.jobs(
                queueStore: queueStore, uploadSessions: uploadSessions,
                engine: engine, eventHub: eventHub))
        let listener = ApplicationServerListener(
            configuration: .init(port: 0), wikiAPIProvider: wikiAPI)
        try listener.start()
        try await listener.waitUntilServing(timeout: .seconds(10))
        defer { Task { await listener.stop() } }
        guard let port = listener.listeningPort() else {
            Issue.record("loopback listener reported no bound port")
            return
        }

        let callerA = try AuthorizationClient(loopbackPort: port)
        let callerB = try AuthorizationClient(loopbackPort: port)
        defer { callerA.close(); callerB.close() }
        let loginA = "proxy-coexist-caller-a"
        let loginB = "proxy-coexist-caller-b"
        let authA = AuthorizationClient.Auth.proxy(
            credential: AuthorizationFixture.proxyCredential, caller: loginA)
        let authB = AuthorizationClient.Auth.proxy(
            credential: AuthorizationFixture.proxyCredential, caller: loginB)

        let wikiID = AuthorizationFixture.wikiID
        // The SAME upload request id and the SAME submission id from BOTH
        // callers — the coexistence case a shared caller identity would
        // collapse into one upload, one receipt, one stream.
        let sharedUploadRequestID = "coexist-shared-upload-request"
        let sharedSubmissionID = ULID.generate()
        let bytes = Data("coexistence upload bytes".utf8)
        let digest = Data(SHA256.hash(data: bytes))

        // Uploads stay distinct: the request-id idempotency key includes the
        // caller login, so the same request id under two logins yields two
        // uploads.
        let beginA = try await callerA.beginUpload(
            wikiID: wikiID, uploadRequestID: sharedUploadRequestID,
            totalBytes: UInt64(bytes.count), auth: authA)
        let beginB = try await callerB.beginUpload(
            wikiID: wikiID, uploadRequestID: sharedUploadRequestID,
            totalBytes: UInt64(bytes.count), auth: authB)
        #expect(beginA.uploadID.value != beginB.uploadID.value)

        // Upload ownership is the caller login: one caller cannot seal the
        // other's upload.
        do {
            _ = try await callerB.finishUpload(
                wikiID: wikiID, uploadID: beginA.uploadID.value, sha256: digest, auth: authB)
            Issue.record("caller B must not seal caller A's upload")
        } catch {
            _ = try requireDetail(error, code: .notFound, reason: .uploadNotFound)
        }

        _ = try await callerA.writeUpload(
            wikiID: wikiID, uploadID: beginA.uploadID.value, data: bytes, auth: authA)
        _ = try await callerB.writeUpload(
            wikiID: wikiID, uploadID: beginB.uploadID.value, data: bytes, auth: authB)
        _ = try await callerA.finishUpload(
            wikiID: wikiID, uploadID: beginA.uploadID.value, sha256: digest, auth: authA)
        _ = try await callerB.finishUpload(
            wikiID: wikiID, uploadID: beginB.uploadID.value, sha256: digest, auth: authB)

        // Both watch streams open BEFORE the submissions, so both
        // registrations coexist on the same wiki while the jobs are created.
        let streamA = callerA.watchJobsOpen(wikiID: wikiID, auth: authA)
        let streamB = callerB.watchJobsOpen(wikiID: wikiID, auth: authB)
        defer { streamA.cancel(); streamB.cancel() }
        for _ in 0 ..< 200 {
            if eventHub.streamCount(wikiID: wikiID) >= 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(eventHub.streamCount(callerLogin: loginA, wikiID: wikiID) == 1)
        #expect(eventHub.streamCount(callerLogin: loginB, wikiID: wikiID) == 1)

        // Receipts stay distinct: the same submission id under two logins is
        // TWO jobs, never one.
        let submitA = try await callerA.submitUploadJob(
            wikiID: wikiID, submissionID: sharedSubmissionID,
            uploadID: beginA.uploadID.value, sha256: digest, auth: authA)
        let submitB = try await callerB.submitUploadJob(
            wikiID: wikiID, submissionID: sharedSubmissionID,
            uploadID: beginB.uploadID.value, sha256: digest, auth: authB)
        #expect(submitA.job.jobID.value != submitB.job.jobID.value)

        // Each caller's read-only lookup sees ONLY its own submission.
        let foundA = try await callerA.findSubmission(
            wikiID: wikiID, submissionID: sharedSubmissionID, auth: authA)
        let foundB = try await callerB.findSubmission(
            wikiID: wikiID, submissionID: sharedSubmissionID, auth: authB)
        #expect(foundA.hasJob)
        #expect(foundB.hasJob)
        #expect(foundA.job.jobID.value == submitA.job.jobID.value)
        #expect(foundB.job.jobID.value == submitB.job.jobID.value)
    }
}
#endif
