#if os(macOS)
import CryptoKit
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import SwiftProtobuf
import Testing
@testable import WikiFSCore
@testable import WikiFSEngine
@testable import wikid
import WikiAPIContract
import WikiAPIGRPC
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiFSTypes

/// The `wiki.api.v1` gRPC-Web conformance scenarios
/// (plans/application-server-grpc-web.md Step 6, contract rows U18, U26,
/// U43, U44, U46), driven through the REAL gRPC-Web listener mounted in
/// front of the REAL application listener, both in-process, with the
/// reference client (``GRPCWebReferenceClient``) playing the browser and the
/// phone.
///
/// The OPT-IN gate is the ONLY gate that compiles this target: plain
/// `make test` does not, so every gate for this suite runs through
/// `scripts/test-optin-app-tests-reconciled.sh` (this exact blind spot
/// already cost one CI failure on this stack).
@Suite("WikiApi conformance web", .serialized, .timeLimit(.minutes(10)))
struct WikiApiConformanceWebTests {

    // MARK: - Fixture values

    /// The credential the gRPC-Web listener asserts upstream (its own proxy
    /// credential).
    private static let proxyCredential = "web-conformance-proxy-secret"
    /// The per-caller credential map (P3): the phone and the browser log in
    /// with DIFFERENT secrets and land on DIFFERENT asserted logins.
    private static let callerMapText = "browser:browser-secret\nphone:phone-secret\n"
    /// The wiki id the light harness serves; U18 uses the sandbox's real
    /// wiki id.
    private static let wikiID = "web-conformance-wiki"

    // MARK: - Light harness (U26, U43 + follow-up, U44, U46)

    /// The two-listener fixture, the ``GRPCWebListenerTests`` shape: the
    /// application listener (loopback HTTP/2, real TrustedProxyAuthenticator)
    /// with the gRPC-Web listener in front, both on ephemeral ports, and the
    /// caller-credential map configured in-process.
    private struct Harness {
        let applicationListener: ApplicationServerListener
        let applicationPort: UInt16
        let webListener: GRPCWebListener
        let webPort: UInt16
        let hub: WikiApiJobEventHub

        /// The U46 fixture: the application listener expects a DIFFERENT
        /// proxy credential, so every forwarded call fails typed admission
        /// upstream (Amendment 2's fixture guidance).
        static func mismatchedCredential() async throws -> Harness {
            try await make(applicationCredential: "a-credential-the-listener-does-not-hold")
        }

        static func make(
            applicationCredential: String = WikiApiConformanceWebTests.proxyCredential
        ) async throws -> Harness {
            let proxy = TrustedProxyAuthenticator(
                configuration: .init(sharedCredential: applicationCredential))
            let hub = WikiApiJobEventHub()
            let wikiAPI = WikiApiServiceProvider(
                authorizer: WikiApiAuthorizer(authenticatingWith: proxy),
                principal: { caller in .init(login: caller.login) },
                reads: Self.reads(),
                serverInstanceID: "web-conformance-fixture",
                jobs: Self.jobs(eventHub: hub))
            let applicationListener = ApplicationServerListener(
                configuration: .init(port: 0), // ephemeral; the port is discovered
                wikiAPIProvider: wikiAPI)
            try applicationListener.start()
            try await applicationListener.waitUntilServing(timeout: .seconds(10))
            guard let applicationPort = applicationListener.listeningPort() else {
                Issue.record("application listener reported no bound port")
                await applicationListener.stop()
                throw WikiApiFailure(
                    code: .unavailable, reason: .unavailable, message: "no bound port")
            }
            // The gRPC-Web listener starts only after the application
            // listener reports readiness — the daemon's wiring order, with
            // the ephemeral application port forwarded.
            let webListener = GRPCWebListener(configuration: GRPCWebListener.Configuration(
                port: 0,
                applicationAPIPort: applicationPort,
                proxyCredential: WikiApiConformanceWebTests.proxyCredential,
                callerCredentials: try GRPCWebCallerCredentials.parse(
                    WikiApiConformanceWebTests.callerMapText)))
            try webListener.start()
            try await webListener.waitUntilServing(timeout: .seconds(10))
            guard let webPort = webListener.listeningPort() else {
                Issue.record("grpc-web listener reported no bound port")
                await webListener.stop()
                await applicationListener.stop()
                throw WikiApiFailure(
                    code: .unavailable, reason: .unavailable, message: "no bound port")
            }
            return Harness(
                applicationListener: applicationListener,
                applicationPort: applicationPort,
                webListener: webListener,
                webPort: webPort,
                hub: hub)
        }

        func stop() async {
            // The gRPC-Web listener stops BEFORE the application listener.
            await webListener.stop()
            await applicationListener.stop()
        }

        static func reads() -> WikiApiServiceProvider.Reads {
            var reads = WikiApiServiceProvider.Reads()
            reads.listWikis = { caller in
                AppDaemonListWikisReply.with {
                    $0.wikis = [AppDaemonWikiDescriptor.with {
                        $0.id = AppDaemonWikiId.with {
                            $0.value = WikiApiConformanceWebTests.wikiID
                        }
                        $0.displayName = caller.login
                    }]
                }
            }
            // The U44/U26 typed failure: one page read that fails with the
            // contract's pageNotFound reason and its ErrorDetail.
            reads.getPage = { _, request in
                throw WikiApiFailure(
                    code: .notFound, reason: .pageNotFound,
                    message: "no such page \(request.pageID.value)")
            }
            return reads
        }

        private static func jobs(
            eventHub: WikiApiJobEventHub
        ) -> WikiApiServiceProvider.Jobs {
            // Only the event hub is wired; every operation throws typed so
            // an unexpected call fails honestly.
            @Sendable func unwired(_ operation: String) -> WikiApiFailure {
                WikiApiFailure(
                    code: .unimplemented, reason: .notImplemented, message: operation)
            }
            return WikiApiServiceProvider.Jobs(
                submit: { _, _ in throw unwired("SubmitJob") },
                find: { _, _ in throw unwired("FindSubmission") },
                list: { _, _ in throw unwired("ListJobs") },
                get: { _, _ in throw unwired("GetJob") },
                cancel: { _, _ in throw unwired("CancelJob") },
                retry: { _, _ in throw unwired("RetryJob") },
                listChanges: { _, _ in throw unwired("ListJobChanges") },
                listConflicts: { _, _ in throw unwired("ListJobConflicts") },
                resolve: { _, _ in throw unwired("ResolveJobConflict") },
                conflictText: { _, _ in throw unwired("ConflictText") },
                eventHub: eventHub)
        }
    }

    // MARK: - Shared helpers

    /// Bounded poll for a hub-level condition (a watch registration), so a
    /// test's state writes cannot race its subscriptions.
    private func poll(
        timeout: Duration, _ condition: @Sendable @escaping () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            // swiftlint:disable:next silent_try_optional
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    /// The one reply frame of a successful unary call, decoded. A call that
    /// failed typed (no reply frame, a non-zero trailers block) throws with
    /// the failure's status and decoded reason in the message, so a test
    /// failure names the server's answer.
    private static func unaryReply<Reply: SwiftProtobuf.Message>(
        _ type: Reply.Type, of outcome: GRPCWebResponse
    ) throws -> Reply {
        let payloads = outcome.messagePayloads
        guard let first = payloads.first else {
            var message = "expected exactly one reply frame, got \(payloads.count)"
            if let block = try outcome.trailers(), let status = block.statusCode, status != 0 {
                message += "; the call failed with grpc-status \(status)"
                if let bytes = block.statusDetails,
                   let detail = try? GRPCWebResponse.detail(fromStatusBytes: bytes) {
                    message += " (\(detail.reason)): \(detail.debugDescription)"
                }
            }
            message += "; timeline: \(outcome.timeline.joined(separator: " | "))"
            throw WikiApiFailure(
                code: .internalError, reason: .invalidRequest, message: message)
        }
        guard payloads.count == 1 else {
            throw WikiApiFailure(
                code: .internalError, reason: .invalidRequest,
                message: "expected exactly one reply frame, got \(payloads.count)")
        }
        return try Reply(serializedBytes: first)
    }

    /// The contract's ErrorDetail of a native gRPC failure (the socket or
    /// the application listener): the rich status the RPCError carries.
    private static func nativeDetail(_ error: any Error) throws -> WikiAPIErrorDetail {
        guard let rpcError = error as? RPCError else {
            throw WikiApiFailure(
                code: .internalError, reason: .invalidRequest,
                message: "expected an RPCError, got \(type(of: error))")
        }
        guard let status = try rpcError.unpackGoogleRPCStatus() else {
            throw WikiApiFailure(
                code: .internalError, reason: .invalidRequest,
                message: "the RPC error carried no rich status")
        }
        guard let any = status.details.first?.any else {
            throw WikiApiFailure(
                code: .internalError, reason: .invalidRequest,
                message: "the rich status carried no detail")
        }
        return try WikiAPIErrorDetail(unpackingAny: any)
    }

    /// The GetPage request the U26/U44 fixture fails typed.
    private static func missingPageRequest() -> WikiAPIGetPageRequest {
        WikiAPIGetPageRequest.with {
            $0.wikiID = .with { $0.value = Self.wikiID }
            $0.pageID = .with { $0.value = "missing-page" }
        }
    }

    // MARK: - U44: the body trailer block in both framings

    @Test("U44 a typed unary failure answers with the body trailer block in BOTH framings — the same ErrorDetail decodes from both trailer blocks")
    func typedUnaryFailureTrailerBlockBothFramings() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }

        var detailPerFraming: [WikiAPIErrorDetail] = []
        for framing in [GRPCWebReferenceClient.Framing.binary, .text] {
            let client = GRPCWebReferenceClient(
                port: harness.webPort, callerCredential: "browser-secret")
            let outcome = try await client.call(
                "GetPage", Self.missingPageRequest(), framing: framing)

            // The RAW shape: response headers WITHOUT a status field, then
            // the body's trailers frame.
            #expect(outcome.httpStatus == 200)
            #expect(outcome.headerGRPCStatus == nil)
            #expect(outcome.headers["grpc-status-details-bin"] == nil)
            let frames = outcome.frames
            #expect(frames.count == 1)
            #expect(frames.first?.kind == .trailers)
            let block = try #require(try outcome.trailers())
            #expect(block.statusCode == 5) // notFound
            #expect(block.message == "no such page missing-page")
            let detail = try #require(try outcome.errorDetail())
            #expect(detail.reason == .pageNotFound)
            detailPerFraming.append(detail)
        }
        // The SAME ErrorDetail decodes from both trailer blocks.
        #expect(detailPerFraming.count == 2)
        #expect(detailPerFraming[0] == detailPerFraming[1])
    }

    // MARK: - U46: the trailers-only admission failure

    @Test("U46 a typed unary call that fails before any message answers trailers-only — the response headers carry grpc-status and the detail, and no body follows")
    func admissionFailureTrailersOnly() async throws {
        // The application listener holds a proxy credential the gRPC-Web
        // listener does not: the forwarded call fails typed UNAUTHENTICATED
        // at the application listener (the admission rejection).
        let harness = try await Harness.mismatchedCredential()
        defer { Task { await harness.stop() } }
        let client = GRPCWebReferenceClient(
            port: harness.webPort, callerCredential: "browser-secret")

        let outcome = try await client.call(
            "ListWikis", WikiAPIListWikisRequest(), framing: .binary)

        // The RAW shape: the trailer fields ride the response HEADERS, no
        // body follows.
        #expect(outcome.httpStatus == 200)
        #expect(outcome.headerGRPCStatus == 16) // UNAUTHENTICATED
        #expect(outcome.headers["grpc-message"] != nil)
        let detail = try #require(try outcome.errorDetail())
        #expect(detail.reason == .unauthenticated)
        #expect(outcome.frames.isEmpty)
    }

    // MARK: - U26: the same detail decodes on native gRPC and on gRPC-Web

    @Test("U26 one typed failure decodes the same ErrorDetail from native gRPC (the application listener) and from gRPC-Web")
    func typedFailureDecodesIdenticallyOnNativeAndWeb() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }

        // The gRPC-Web arm (the text framing — the browser's framing).
        let webClient = GRPCWebReferenceClient(
            port: harness.webPort, callerCredential: "browser-secret")
        let webOutcome = try await webClient.call(
            "GetPage", Self.missingPageRequest(), framing: .text)
        let webDetail = try #require(try webOutcome.errorDetail())
        #expect(webDetail.reason == .pageNotFound)

        // The native gRPC arm: the generated client over the REAL
        // application listener, with the trusted-proxy metadata the
        // listener itself asserts.
        let transport = try HTTP2ClientTransport.Posix(
            target: .ipv4(address: "127.0.0.1", port: Int(harness.applicationPort)),
            transportSecurity: .plaintext)
        let client = GRPCClient(transport: transport)
        let stub = WikiAPIWikiApi.Client(wrapping: client)
        let runTask = Task { [client] in
            do { try await client.runConnections() }
            catch is CancellationError {}
            catch { DebugLog.store("web-conformance: native transport died: \(error)") }
        }
        defer {
            client.beginGracefulShutdown()
            runTask.cancel()
        }
        var metadata = GRPCCore.Metadata()
        metadata.addString(Self.proxyCredential, forKey: "x-wiki-proxy-credential")
        metadata.addString("browser", forKey: "x-wiki-proxy-caller")
        var options = CallOptions.defaults
        options.timeout = .seconds(10)
        do {
            _ = try await stub.getPage(
                request: ClientRequest(message: Self.missingPageRequest(), metadata: metadata),
                options: options)
            Issue.record("the native call must fail typed")
        } catch {
            let nativeDetail = try Self.nativeDetail(error)
            #expect(nativeDetail.reason == .pageNotFound)
            // Both transports carry the SAME detail.
            #expect(webDetail == nativeDetail)
        }
    }

    // MARK: - U43: one streamed job hint, then the end of the stream

    @Test("U43 a browser consumes a streamed job hint and the final status through the text framing — one decoded JobEvent, then the trailers frame, then the body ends")
    func browserConsumesOneJobHintThenTheStreamEnds() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = GRPCWebReferenceClient(
            port: harness.webPort, callerCredential: "browser-secret")
        let request = WikiAPIWatchJobsRequest.with {
            $0.wikiID = .with { $0.value = Self.wikiID }
        }
        let capture = WebWatchCapture()
        let watchTask = Task { try await client.watchJobs(request, into: capture) }

        // Wait for the stream's registration (the P5 ownership key: the
        // asserted login).
        let registered = await poll(timeout: .seconds(10)) {
            harness.hub.streamCount(callerLogin: "browser", wikiID: Self.wikiID) == 1
        }
        #expect(registered)

        // One controlled job change delivers ONE JobEvent through the
        // stream. The server-side arm (the mechanism the listener's
        // streaming test shows — NOT a dropped HTTP connection) then ends
        // the upstream watch: the next read reports the irrecoverable gap,
        // the provider fails the stream typed, and the trailers frame
        // carries the final status before the body ends.
        harness.hub.armStreamFailureAfterNextDelivery(wikiID: Self.wikiID)
        harness.hub.append(wikiID: Self.wikiID, jobID: "job-1", revision: 1)
        // Best-effort wait for the client's decode: the hub's read
        // choreography below is SERVER-SIDE (the reader consumes tick 1
        // immediately, so exactly one event is delivered before the gap),
        // and URLSession's receipt of an open chunked response's small
        // frames is not consistently interactive — the frames may arrive
        // together at the body's end, in wire order. The delivery count is
        // asserted after the stream ends.
        _ = await capture.waitForEventCount(1)
        harness.hub.append(wikiID: Self.wikiID, jobID: "job-1", revision: 2)

        // The watch call is watchdog-bounded inside the client; awaiting it
        // cannot hang.
        try await watchTask.value

        // The required observation: one decoded JobEvent, then the end of
        // the stream.
        #expect(capture.events.count == 1)
        #expect(capture.events.first?.jobID.value == "job-1")
        #expect(capture.events.first?.revision == 1)

        // The wire shape of the server-side end: the streaming head carried
        // NO status, the final status rode the trailers frame, and the body
        // ended.
        #expect(capture.responseHeaders?["grpc-status"] == nil)
        let final = try #require(capture.finalTrailers, "the trailers frame must carry the final status")
        #expect(final.statusCode != 0)
        #expect(final.statusDetails != nil)
        let detail = try GRPCWebResponse.detail(fromStatusBytes: try #require(final.statusDetails))
        #expect(detail.reason == .resyncRequired)
        #expect(capture.bodyEnded, "the body must end after the trailers frame")
    }

    // MARK: - U43 follow-up: one message, then a typed failure (U45 semantics)

    @Test("U43 follow-up a stream delivers one message, then a typed failure, through the gRPC-Web listener — the message is delivered intact before the status carries its detail")
    func streamDeliversOneMessageThenTypedFailureThroughWeb() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = GRPCWebReferenceClient(
            port: harness.webPort, callerCredential: "browser-secret")
        let request = WikiAPIWatchJobsRequest.with {
            $0.wikiID = .with { $0.value = Self.wikiID }
        }
        let capture = WebWatchCapture()
        let watchTask = Task { try await client.watchJobs(request, into: capture) }

        let registered = await poll(timeout: .seconds(10)) {
            harness.hub.streamCount(callerLogin: "browser", wikiID: Self.wikiID) == 1
        }
        #expect(registered)

        // The arm is set BEFORE the delivery (the U45 socket test's
        // choreography): the armed read delivers the one message normally,
        // and the read after it reports the irrecoverable gap.
        harness.hub.armStreamFailureAfterNextDelivery(wikiID: Self.wikiID)

        // The first controlled change delivers ONE message; the server-side
        // reader consumes its tick immediately, so exactly one event is
        // delivered before the gap regardless of when URLSession's receipt
        // surfaces it.
        harness.hub.append(wikiID: Self.wikiID, jobID: "job-u45", revision: 1)
        _ = await capture.waitForEventCount(1, budget: 200)

        // THEN the typed failure lands late: the next read reports the gap.
        harness.hub.append(wikiID: Self.wikiID, jobID: "job-u45", revision: 2)

        try await watchTask.value

        // U45's message-then-fail semantics, honest through the new
        // transport: the delivered message survived the failure (exactly
        // one), and the final status carries its typed detail.
        #expect(capture.events.count == 1)
        #expect(capture.events.first?.jobID.value == "job-u45")
        let final = try #require(capture.finalTrailers, "the stream must fail after its one message")
        #expect(final.statusCode == 9) // failedPrecondition
        let detail = try GRPCWebResponse.detail(fromStatusBytes: try #require(final.statusDetails))
        #expect(detail.reason == .resyncRequired)
        #expect(capture.bodyEnded)
    }
}

// MARK: - U18: the durable two-phase fixture

extension WikiApiConformanceWebTests {

    /// The stored sources and their bytes, mirrored for the readContent
    /// source arms and the scripted agent's plan (the same seam shape the
    /// other conformance suites use).
    private final class SourceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var ordered: [SourceID] = []
        private var sources: [String: Data] = [:]

        func create() -> SourceID {
            let id = SourceID(rawValue: ULID.generate())
            lock.withLock {
                ordered.append(id)
                sources[id.rawValue] = Data()
            }
            return id
        }

        func setBytes(_ bytes: Data, for id: SourceID) {
            lock.withLock {
                // A source created outside create() (the engine's
                // createSource seam commits through the store first) still
                // registers in the creation order the scripted agent reads.
                if sources[id.rawValue] == nil { ordered.append(id) }
                sources[id.rawValue] = bytes
            }
        }

        func bytes(for sourceID: String) -> Data? {
            lock.withLock { sources[sourceID] }
        }

        func first() -> SourceID? {
            lock.withLock { ordered.first }
        }
    }

    /// The wiki store the reads read from, swappable at the phase boundary:
    /// phase two reopens the durable store file on a fresh connection and
    /// every read after that flows through the reopened connection.
    private final class StoreBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _store: GRDBWikiStore?

        init(store: GRDBWikiStore?) {
            lock.withLock { _store = store }
        }

        func set(_ store: GRDBWikiStore) {
            lock.withLock { _store = store }
        }

        var store: GRDBWikiStore? {
            lock.withLock { _store }
        }
    }

    /// The scripted ingest run for U18: a planner that writes the five-page
    /// plan, an executor that stages each page through the real wikictl, and
    /// a finalizer that sets the index — the same scripted shape the restart
    /// conformance suite runs through the real dispatch.
    private static func makeU18Backend(sources: SourceBox) -> FakeAgentBackend {
        let titles = (1 ... 5).map { "U18 page \($0)" }
        let index = "# U18 index"
        var planner = FakeSessionBehavior()
        planner.onStart = { profile in
            let context = try #require(profile.runContext)
            let path = try #require(context.stagedSourcePaths.first)
            let pages = titles.map {
                ACPIngestPageAssignment(
                    title: $0,
                    sourceFile: URL(fileURLWithPath: path).lastPathComponent,
                    sourceRanges: "1-600", outline: $0)
            }
            let plan = ACPIngestPlan(
                pages: pages, sourceIDs: [try #require(sources.first()).rawValue])
            try JSONEncoder().encode(plan).write(
                to: context.scratchDirectory.appendingPathComponent("plan.json"))
        }
        var executor = FakeSessionBehavior()
        executor.onStart = { profile in
            let context = try #require(profile.runContext)
            for title in titles {
                try await writeThroughWikictl(context, [
                    "page", "add", "--title", title, "--create-only",
                    "--source", "\(try #require(sources.first()).rawValue):primary",
                ], body: "# \(title)")
            }
        }
        var finalizer = FakeSessionBehavior()
        finalizer.onStart = { profile in
            let context = try #require(profile.runContext)
            try await writeThroughWikictl(context, ["index", "set"], body: index)
        }
        return FakeAgentBackend(behaviors: [planner, executor, finalizer])
    }

    /// The wikictl child invocation the scripted executor uses: the run
    /// context's protected environment, pointed at the fixture's App Group
    /// container.
    private static func writeThroughWikictl(
        _ context: AgentRunContext, _ arguments: [String], body: String
    ) async throws {
        let cli = AgentSandboxProcessTests()
        let file = context.scratchDirectory.appendingPathComponent("body.md")
        try Data(body.utf8).write(to: file)
        var environment = context.protectedEnvironment
        environment["WIKI_APP_GROUP_ID"] = "group.test.ingestion"
        let result = try await cli.run(
            executablePath: cli.wikictlPath(),
            arguments: arguments + ["--body-file", file.path],
            environment: environment)
        try #require(result.status == 0, "\(arguments): \(result.errorText)")
    }

    /// The REAL ingestion provider whose agent is the scripted fake backend
    /// (the restart conformance suite's provider shape).
    private static func makeU18Provider(
        sandbox: AgentSandboxProcessTests.Fixture, queue: QueueStore,
        wikiID: String, backend: FakeAgentBackend
    ) throws -> DaemonQueueIngestionProvider {
        let agent = AgentProvider(
            id: ProviderID(rawValue: "fake-acp"), label: "Fixture",
            command: ["/usr/bin/true"], enabled: true, isDefault: true)
        let config = AgentProvidersConfig(
            providers: [agent], selectedModelIds: ["fake-acp": ModelID(rawValue: "fixture")])
        do { try config.save(to: sandbox.container) }
        catch { Issue.record("fixture agent config save failed: \(error)") }
        let container = sandbox.container
        let wikiStore = sandbox.storeA
        let broker = try #require(sandbox.runBroker)
        let manager = try DaemonScopedRunLeaseManager(
            broker: broker, containerDirectory: container)
        return DaemonQueueIngestionProvider(
            containerDirectory: container,
            storeResolver: { $0.rawValue == wikiID ? wikiStore : nil },
            launcherFactoryResolver: { _ in
                LauncherFactory { _ in
                    let launcher = AgentLauncher()
                    launcher.resolveBackend = { _, _, _, _ in backend }
                    launcher.acpCredentialStore = InMemoryACPCredentialStore()
                    launcher.resolveSelectedProvider = { agent }
                    launcher.resolveProvidersContainerDirectory = { container }
                    launcher.containerDirectory = container
                    launcher.scopedRunLeaseManager = manager
                    launcher.makeQuotaFallbackCoordinator = {
                        QuotaFallbackCoordinator(
                            quotaStateURL: container.appendingPathComponent("quota-state.json"))
                    }
                    return LauncherPair(
                        gate: GenerationGate(laneLimits: [.ingest: 1]), launcher: launcher)
                }
            },
            queueStore: queue,
            resolveSelectedProvider: { agent },
            resolveProviderConfig: { config },
            providerServices: U18ReadyAgentProviderServices() as AgentProviderServices)
    }

    /// The provider-services double whose readiness gate passes: the engine's
    /// dispatch path probes `readiness()` before running a fresh ingestion,
    /// and the scripted fake backend needs that gate to open (the restart
    /// conformance suite's shape, scoped to this suite).
    private struct U18ReadyAgentProviderServices: AgentProviderServices {
        private let unavailable = UnavailableAgentProviderServices()

        func readiness() async -> Bool { true }
        func prepareInteractive(
            providerOverride: ProviderID?, modelOverride: ModelID?,
            configuredThinkingOptionID: ChatConfigurationValueID?,
            priorEffectiveThinkingOptionID: ChatConfigurationValueID?
        ) async throws -> AgentInteractivePreparation {
            try await unavailable.prepareInteractive(
                providerOverride: providerOverride, modelOverride: modelOverride,
                configuredThinkingOptionID: configuredThinkingOptionID,
                priorEffectiveThinkingOptionID: priorEffectiveThinkingOptionID)
        }
        func prepare(
            _ operation: AgentProviderOperationKind, providerOverride: ProviderID?,
            modelOverride: ModelID?, thinkingOverride: String?, queuedWorkUnits: Int?
        ) async throws -> AgentOperationPreparation {
            try await unavailable.prepare(
                operation, providerOverride: providerOverride, modelOverride: modelOverride,
                thinkingOverride: thinkingOverride, queuedWorkUnits: queuedWorkUnits)
        }
        func preparation(
            from token: AgentProviderAttemptToken, stage: AgentProviderStage
        ) async throws -> AgentOperationPreparation {
            try await unavailable.preparation(from: token, stage: stage)
        }
        func fallbackPreparation(
            from token: AgentProviderAttemptToken, stage: AgentProviderStage,
            fallbackProviderID: ProviderID
        ) async throws -> AgentOperationPreparation {
            try await unavailable.fallbackPreparation(
                from: token, stage: stage, fallbackProviderID: fallbackProviderID)
        }
        func prepareSummarization() async throws -> AgentProviderSummaryPreparation {
            try await unavailable.prepareSummarization()
        }
        func discoverCatalog(for provider: AgentProvider) async throws -> ACPProviderCatalogObservation {
            try await unavailable.discoverCatalog(for: provider)
        }
        func modelSummary(text: String, preparation: AgentOperationPreparation) async throws -> String? {
            try await unavailable.modelSummary(text: text, preparation: preparation)
        }
        func release(_ token: AgentProviderAttemptToken) async {
            await unavailable.release(token)
        }
    }

    /// Build one phase's server components over the durable container: the
    /// REAL jobs adapter (queue store + upload sessions + engine seams +
    /// event hub) behind the application listener with the gRPC-Web listener
    /// in front, both on ephemeral ports.
    private static func makeU18ServerComponents(
        container: URL, wikiID: String, storeBox: StoreBox, sources: SourceBox,
        queue: QueueStore, engine: WikiApiJobEngine
    ) async throws -> (application: ApplicationServerListener, web: GRPCWebListener, webPort: UInt16) {
        let proxy = TrustedProxyAuthenticator(
            configuration: .init(sharedCredential: proxyCredential))
        var reads = WikiApiServiceProvider.Reads()
        reads.listWikis = { _ in
            AppDaemonListWikisReply.with {
                $0.wikis = [AppDaemonWikiDescriptor.with {
                    $0.id = AppDaemonWikiId.with { $0.value = wikiID }
                    $0.displayName = "u18-wiki"
                }]
            }
        }
        reads.listPages = { _, request in
            guard request.wikiID.value == wikiID else {
                throw WikiApiFailure.notFound(
                    reason: .wikiNotFound,
                    message: "No open store for wiki \(request.wikiID.value)")
            }
            guard let store = storeBox.store else {
                throw WikiApiFailure(
                    code: .unavailable, reason: .unavailable, message: "no open store")
            }
            let summaries = try store.listPages(sortBy: .lastUpdated)
            return AppDaemonListPagesReply.with {
                $0.pages = summaries.map { summary in
                    AppDaemonPageSummaryRow.with {
                        $0.pageID = .with { $0.value = summary.id.rawValue }
                        $0.title = summary.title
                        $0.createdAt = Google_Protobuf_Timestamp(date: summary.createdAt)
                        $0.updatedAt = Google_Protobuf_Timestamp(date: summary.updatedAt)
                    }
                }
            }
        }
        reads.readContent = { _, requestWikiID, target in
            guard requestWikiID == wikiID else { return nil }
            guard let store = storeBox.store else { return nil }
            // A page body read: the version id pins the exact version the
            // listing discovered; nil names the current head. The same
            // dispatch the production daemon wires.
            if case .pageBody(let pageID, let versionID) = target {
                do {
                    let text: String?
                    if let versionID {
                        text = try store.pageVersionBody(
                            versionID: PageVersionID(rawValue: versionID))
                    } else {
                        text = try store.getPage(id: PageID(rawValue: pageID)).bodyMarkdown
                    }
                    guard let text else { return nil }
                    let bytes = Data(text.utf8)
                    return WikiApiServiceProvider.ContentBytes(
                        data: bytes, totalSize: UInt64(bytes.count))
                } catch {
                    DebugLog.store("web-conformance: pageBody \(pageID) failed: \(error)")
                    return nil
                }
            }
            guard case .sourceContent(let sourceID, nil) = target else { return nil }
            guard let bytes = sources.bytes(for: sourceID) else { return nil }
            return WikiApiServiceProvider.ContentBytes(
                data: bytes, totalSize: UInt64(bytes.count))
        }
        // ONE upload-sessions store shared by the uploads seam and the jobs
        // adapter — SubmitJob resolves the sealed upload through the SAME
        // instance Begin/Write/Finish staged it in.
        let uploadSessions = WikiApiUploadSessions()
        let wikiAPI = WikiApiServiceProvider(
            authorizer: WikiApiAuthorizer(authenticatingWith: proxy),
            principal: { caller in .init(login: caller.login) },
            reads: reads,
            uploads: .sessions(uploadSessions),
            jobs: WikiApiJobOperations.jobs(
                queueStore: queue, uploadSessions: uploadSessions,
                engine: engine, eventHub: WikiApiJobEventHub()))
        let applicationListener = ApplicationServerListener(
            configuration: .init(port: 0), wikiAPIProvider: wikiAPI)
        try applicationListener.start()
        try await applicationListener.waitUntilServing(timeout: .seconds(10))
        guard let applicationPort = applicationListener.listeningPort() else {
            Issue.record("application listener reported no bound port")
            await applicationListener.stop()
            throw WikiApiFailure(
                code: .unavailable, reason: .unavailable, message: "no bound port")
        }
        let webListener = GRPCWebListener(configuration: GRPCWebListener.Configuration(
            port: 0,
            applicationAPIPort: applicationPort,
            proxyCredential: proxyCredential,
            callerCredentials: try GRPCWebCallerCredentials.parse(callerMapText)))
        try webListener.start()
        try await webListener.waitUntilServing(timeout: .seconds(10))
        guard let webPort = webListener.listeningPort() else {
            Issue.record("grpc-web listener reported no bound port")
            await webListener.stop()
            await applicationListener.stop()
            throw WikiApiFailure(
                code: .unavailable, reason: .unavailable, message: "no bound port")
        }
        return (applicationListener, webListener, webPort)
    }

    /// The phone's one document submission through the BINARY framing: a
    /// sealed upload (Begin → Write → Finish) and the SubmitJob that consumes
    /// it with the ingest intent. Returns the job row the server queued.
    private static func phoneSubmitsThroughBinaryFraming(
        webPort: UInt16, wikiID: String, document: Data
    ) async throws -> WikiAPIJob {
        let client = GRPCWebReferenceClient(
            port: webPort, callerCredential: "phone-secret")

        let beginOutcome = try await client.call(
            "BeginUpload",
            WikiAPIBeginUploadRequest.with {
                $0.wikiID = .with { $0.value = wikiID }
                $0.uploadRequestID = "01JU18UPLOADREQUEST000000001"
                $0.displayName = "document.md"
                $0.mediaType = "text/markdown"
                $0.totalBytes = UInt64(document.count)
            },
            framing: .binary)
        #expect(beginOutcome.headerGRPCStatus == nil)
        let begin = try unaryReply(WikiAPIBeginUploadReply.self, of: beginOutcome)
        let uploadID = begin.uploadID.value

        let writeOutcome = try await client.call(
            "WriteUpload",
            WikiAPIWriteUploadRequest.with {
                $0.wikiID = .with { $0.value = wikiID }
                $0.uploadID = .with { $0.value = uploadID }
                $0.offset = 0
                $0.data = document
            },
            framing: .binary)
        let writeBlock = try #require(try writeOutcome.trailers())
        #expect(writeBlock.statusCode == 0)

        let digest = Data(SHA256.hash(data: document))
        let finishOutcome = try await client.call(
            "FinishUpload",
            WikiAPIFinishUploadRequest.with {
                $0.wikiID = .with { $0.value = wikiID }
                $0.uploadID = .with { $0.value = uploadID }
                $0.sha256 = digest
            },
            framing: .binary)
        let finishBlock = try #require(try finishOutcome.trailers())
        #expect(finishBlock.statusCode == 0)

        let submitOutcome = try await client.call(
            "SubmitJob",
            WikiAPISubmitJobRequest.with {
                $0.wikiID = .with { $0.value = wikiID }
                $0.submissionID = .with { $0.value = "01JU18SUBMISSION000000000001" }
                $0.upload = .with {
                    $0.uploadID = .with { $0.value = uploadID }
                    $0.sha256 = digest
                }
                $0.ingest = .init()
            },
            framing: .binary)
        let submitBlock = try #require(try submitOutcome.trailers())
        #expect(submitBlock.statusCode == 0)
        return try unaryReply(WikiAPISubmitJobReply.self, of: submitOutcome).job
    }

    @Test("U18 close the Mac, reboot the server, submit from a phone, read from a browser — the converted output and the wiki changes are found without copying an ID")
    func phoneSubmitsBinaryBrowserReadsTextOverDurableState() async throws {
        // The durable container: the sandbox fixture's App Group container,
        // the real wiki registry, and the sandbox daemon the scripted agent
        // writes through.
        let sandbox = try AgentSandboxProcessTests.Fixture(containerLocation: .tempRoot)
        try sandbox.startDaemon()
        defer { sandbox.cleanup() }
        let wikiID = sandbox.wikiA.id.rawValue
        let queueURL = sandbox.container.appendingPathComponent("conformance-queue.sqlite")
        let wikiURL = sandbox.container.appendingPathComponent(
            "\(sandbox.wikiA.dbFileName)", isDirectory: false)
        let sources = SourceBox()
        let storeBox = StoreBox(store: sandbox.storeA)

        // MARK: Phase one — the phone submits through the binary framing.

        do {
            let queue = try QueueStore(databaseURL: queueURL)
            // Quiesced: the engine is NOT running in phase one, so the
            // queued job survives the "server down" window untouched.
            try queue.setQueueRunState(.ingestion, .paused)
            try queue.setQueueRunState(.extraction, .paused)
            let engine = WikiApiJobEngine(
                enqueue: { _, request, dedupeKey in
                    try queue.enqueue(QueueItemRequest(
                        queue: request.queue, wikiID: request.wikiID,
                        payload: request.payload, dedupeKey: dedupeKey,
                        retryOfJobID: request.retryOfJobID)).id
                },
                cancel: { _, itemID in try queue.markCancelled(id: itemID) },
                retry: { _, itemID in try queue.retryItem(id: itemID) },
                createSource: { _, command in
                    let summary = try storeBox.store?.addSource(
                        filename: command.displayName.isEmpty
                            ? "inline.md" : command.displayName,
                        data: command.bytes)
                    guard let summary else {
                        throw WikiApiFailure(
                            code: .unavailable, reason: .unavailable,
                            message: "no open store")
                    }
                    sources.setBytes(command.bytes, for: summary.id)
                    return summary.id
                })
            let components = try await Self.makeU18ServerComponents(
                container: sandbox.container, wikiID: wikiID, storeBox: storeBox,
                sources: sources, queue: queue, engine: engine)

            // The document clears the large-source threshold (4096 bytes,
            // IngestPlan.tinySourceByteThreshold): only a large source takes
            // the planner → executors → finalizer ladder the scripted agent
            // drives, and only that ladder stages and publishes the pages.
            let document = Data(
                String(repeating: "# U18 uploaded document\n\nThe document body.\n\n", count: 120).utf8)
            let job = try await Self.phoneSubmitsThroughBinaryFraming(
                webPort: components.webPort, wikiID: wikiID, document: document)
            #expect(job.state == .queued)
            // The queue row and the committed source are durable: the store
            // holds the sealed upload's bytes as a source.
            let item = try #require(try queue.item(forJobID: JobID(rawValue: job.jobID.value)))
            #expect(item.state == .queued)

            // Bring the server components down. The gRPC-Web listener stops
            // BEFORE the application listener.
            await components.web.stop()
            await components.application.stop()
        }

        // MARK: Phase two — the same durable state reopens.

        do {
            // Reopen BOTH stores on fresh connections (the restart
            // conformance suites' rebuild-over-durable-state machinery) and
            // point every read at the reopened store.
            let queue = try QueueStore(databaseURL: queueURL)
            let reopenedStore = try GRDBWikiStore(databaseURL: wikiURL)
            storeBox.set(reopenedStore)
            // The real startup sequence: the queues run and the daemon's
            // dispatch takes over the queued submission.
            try queue.setQueueRunState(.ingestion, .running)
            try queue.setQueueRunState(.extraction, .running)
            let engineSeam = WikiApiJobEngine(
                enqueue: { _, request, dedupeKey in
                    try queue.enqueue(QueueItemRequest(
                        queue: request.queue, wikiID: request.wikiID,
                        payload: request.payload, dedupeKey: dedupeKey,
                        retryOfJobID: request.retryOfJobID)).id
                },
                cancel: { _, itemID in try queue.markCancelled(id: itemID) },
                retry: { _, itemID in try queue.retryItem(id: itemID) },
                createSource: { _, command in
                    let summary = try storeBox.store?.addSource(
                        filename: command.displayName.isEmpty
                            ? "inline.md" : command.displayName,
                        data: command.bytes)
                    guard let summary else {
                        throw WikiApiFailure(
                            code: .unavailable, reason: .unavailable,
                            message: "no open store")
                    }
                    sources.setBytes(command.bytes, for: summary.id)
                    return summary.id
                })
            let backend = Self.makeU18Backend(sources: sources)
            let provider = try Self.makeU18Provider(
                sandbox: sandbox, queue: queue, wikiID: wikiID, backend: backend)
            let engine = QueueEngine(
                store: queue,
                workerFactory: QueueIngestionWorkerFactory(
                    provider: provider,
                    emitProgress: { _, _ in }, emitTranscript: { _, _ in },
                    emitUsage: { _, _ in }, emitLiveUsage: { _, _ in },
                    emitLogPaths: { _, _, _ in }, emitPendingPermission: { _, _ in }))
            let components = try await Self.makeU18ServerComponents(
                container: sandbox.container, wikiID: wikiID, storeBox: storeBox,
                sources: sources, queue: queue, engine: engineSeam)
            defer {
                Task {
                    await components.web.stop()
                    await components.application.stop()
                    _ = await engine.shutdownForHandoff()
                }
            }
            await engine.start()
            // The durable run states are .running; the engine's start
            // dispatches — the restart fixture's restart(engineRuns: true)
            // shape, with no resume on top of a running queue.

            // The queued job dispatched on the rebooted server and settled.
            let queued = try #require(try queue.jobs(wikiID: WikiID(rawValue: wikiID)).first)
            let item = try #require(try queue.item(forJobID: queued.id))
            _ = await engine.waitForCompletion(of: item.id, deadline: .seconds(60))
            #expect(try queue.job(for: queued.id)?.state == .succeeded)

            // Store-level settlement evidence: the ingestion's ledger and
            // the wiki the dispatch wrote. Surfaced verbatim on failure so a
            // quiet no-publish names itself.
            let settledItem = try queue.item(forJobID: queued.id)
            #expect(settledItem?.state == .completed, "settled item state: \(String(describing: settledItem?.state))")
            #expect(
                !(settledItem?.payload.sourceIDs.isEmpty ?? true),
                "settled item payload sourceIDs: \(String(describing: settledItem?.payload.sourceIDs))")
            let changes: [JobChangeRecord]
            do {
                changes = try queue.jobChanges(jobID: queued.id)
            } catch {
                DebugLog.store("web-conformance: jobChanges read failed: \(error)")
                changes = []
            }
            let storePages = try reopenedStore.listPages(sortBy: .lastUpdated).map(\.title)
            let storeSources = try reopenedStore.listSources()
            #expect(
                !storePages.isEmpty,
                "post-settle wiki: pages=\(storePages) sources=\(storeSources.count) changes=\(changes)")

            // MARK: The browser reads through the TEXT framing.

            let browser = GRPCWebReferenceClient(
                port: components.webPort, callerCredential: "browser-secret")

            // The job is discovered by listing its wiki — no ID was copied
            // from the phone. (Job-scoped reads stay with the owning caller:
            // the adapter resolves GetJob/changes against the submission's
            // caller, so the browser's discovery is the wiki-scoped listing.)
            let listingOutcome = try await browser.call(
                "ListJobs",
                WikiAPIListJobsRequest.with {
                    $0.wikiID = .with { $0.value = wikiID }
                },
                framing: .text)
            let listing = try Self.unaryReply(WikiAPIListJobsReply.self, of: listingOutcome)
            #expect(listing.jobs.count == 1)
            #expect(listing.jobs.first?.state == .succeeded)

            // The wiki changes are found by listing the wiki itself: the
            // five pages the submission's ingestion published, each found by
            // its title — not by copying an ID.
            let pagesOutcome = try await browser.call(
                "ListPages",
                WikiAPIListPagesRequest.with {
                    $0.wikiID = .with { $0.value = wikiID }
                },
                framing: .text)
            let pages = try Self.unaryReply(WikiAPIListPagesReply.self, of: pagesOutcome)
            #expect(
                pages.pages.count == 5,
                "browser ListPages rows: \(pages.pages.map { $0.title })")
            let pagesByTitle = Dictionary(
                pages.pages.map { ($0.title, $0.pageID.value) },
                uniquingKeysWith: { first, _ in first })
            for number in 1 ... 5 {
                #expect(pagesByTitle["U18 page \(number)"] != nil)
            }

            // The real content of one discovered page, fetched through the
            // discovered reference — the converted output, read through the
            // text framing.
            let discoveredPageID = try #require(pagesByTitle["U18 page 1"])
            let contentOutcome = try await browser.call(
                "ReadContent",
                WikiAPIReadContentRequest.with {
                    $0.wikiID = .with { $0.value = wikiID }
                    $0.reference = .with {
                        $0.pageVersion = .with {
                            $0.pageID = .with { $0.value = discoveredPageID }
                        }
                    }
                    $0.offset = 0
                    $0.limit = 1024 * 1024
                },
                framing: .text)
            let content = try Self.unaryReply(WikiAPIReadContentReply.self, of: contentOutcome)
            let body = String(decoding: content.data, as: UTF8.self)
            #expect(body.contains("U18 page"))
        }
    }
}
#endif
