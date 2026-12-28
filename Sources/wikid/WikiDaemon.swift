import Foundation
import WikiDaemonContract
import WikiFSCore
#if canImport(WikiFSEngine)
import WikiFSEngine
#endif
#if canImport(WikiCtlCore)
import WikiCtlCore
import WikiDaemonGRPCContract
#endif

#if canImport(WikiFSEngine)
private actor ChatHostCreationGate {
    private var waiters: [WikiID: [CheckedContinuation<Void, any Error>]] = [:]
    private var isShuttingDown = false

    func acquire(wikiID: WikiID) async throws -> Bool {
        guard !isShuttingDown else { throw CancellationError() }
        guard waiters[wikiID] != nil else {
            waiters[wikiID] = []
            return true
        }
        try await withCheckedThrowingContinuation { continuation in
            waiters[wikiID, default: []].append(continuation)
        }
        return false
    }

    func finish(wikiID: WikiID, result: Swift.Result<Void, any Error>) {
        let pending = waiters.removeValue(forKey: wikiID) ?? []
        for continuation in pending {
            continuation.resume(with: result)
        }
    }

    func waitForCreation(wikiID: WikiID) async {
        guard waiters[wikiID] != nil else { return }
        do {
            try await withCheckedThrowingContinuation { continuation in
                waiters[wikiID, default: []].append(continuation)
            }
        } catch {
            // The creator reports the error to its request. Removal only waits for settlement.
        }
    }

    func closeAndWait() async {
        isShuttingDown = true
        let wikiIDs = Array(waiters.keys)
        for wikiID in wikiIDs {
            await waitForCreation(wikiID: wikiID)
        }
    }
}
#endif

enum DaemonStoreResolutionError: Error, Equatable, LocalizedError {
    case notPrepared(WikiID)
    case unavailable(WikiID)
    /// The on-disk registry could not be read/decoded. Distinct from
    /// `unavailable` (unknown wiki) and from a valid empty registry: callers
    /// must not treat corruption as "no wikis" (mass deletion).
    case registryUnreadable(String)

    var errorDescription: String? {
        switch self {
        case .notPrepared(let wikiID):
            return "daemon-store-not-prepared: \(wikiID.rawValue)"
        case .unavailable(let wikiID):
            return "daemon-store-unavailable: \(wikiID.rawValue)"
        case .registryUnreadable(let reason):
            return "daemon-registry-unreadable: \(reason)"
        }
    }
}

/// The daemon's in-process state. Holds the live wiki registry + prepared stores.
///
/// `GRDBWikiStore` is `@unchecked Sendable` (method-atomic with an internal
/// recursive lock), so it is safe to hold here and serve from XPC handlers.
/// All cache mutations are serialized on the daemon's dispatch queue.
///
/// See `plans/multi-wiki-daemon.md` §4.2.
final class WikiDaemon: @unchecked Sendable {

    // MARK: - Dependencies

    /// Internal (not private): the Phase 4 extractor family resolves its
    /// package catalog against the daemon's own container — the same directory
    /// every other daemon-side operation reads.
    let containerDirectory: URL
    private let registryPersistence: DaemonRegistryPersistence?
    private let testFixtureMakeStore: ((URL, SourceEmbeddingExecutionPolicy) throws -> WikiStore)?
    /// Test seam for the Phase 4 extractor family: the package catalog the
    /// `extractor sync/fetch` handler reads. Production resolves the daemon's
    /// durable machine catalog (+ its reviewed overlay); a fixture daemon
    /// injects a catalog double so a socket round trip can drive a REAL
    /// sync→enqueue without an installed package. Nil = production.
    let testExtractorCatalog: (any ExtractorPackageCatalogReading)?
    /// Test-only workload invocation recording (P4 gate): fires inside the
    /// daemon's own `DaemonQueueExtractionProvider` so a fixture-daemon test
    /// can prove the provider executed IN THE DAEMON COMPOSITION. `nil` in
    /// every production construction site.
    let testWorkloadInvocationHook: (@Sendable (String, WikiID, SourceID) -> Void)?
    private let daemonChatDiagnostics = DaemonChatDiagnostics()
    #if canImport(WikiFSEngine)
    /// Production owns provider, extraction, and per-wiki store lifetimes here.
    /// Tests that use the synchronous initializer retain the legacy fallback.
    private let profileOwner: DaemonProcessProfileOwner?
    private let legacyAgentProviderServices: MutableAgentProviderServices?
    private let legacyExtractionCompositionOwner: ExtractionCompositionOwner?
    private let chatHostCreationGate = ChatHostCreationGate()
    #endif

    // MARK: - gRPC workload endpoint (plans/app-daemon-wire-contract.md)

    /// The gRPC admission coordinator installed by the daemon HOST after boot
    /// (``installGRPCAdmissionCoordinator``). Nil keeps the daemon XPC-only
    /// (listener failed to start, or a host that chose not to serve gRPC).
    /// Guarded by `queue`; written once at boot before any client connects.
    #if canImport(WikiDaemonGRPC)
    private var grpcCoordinator: DaemonGRPCAdmissionCoordinator?
    #endif

    // MARK: - State (accessed on `queue`)

    private let queue = DispatchQueue(label: "com.selfdrivingwiki.wikid")

    // MARK: - Scoped managed runs (plans/agent-sandbox-scoping.md §5/§7)

    /// The scoped-run lease manager installed by the daemon HOST at boot
    /// (``installScopedRunLeaseManager``) — the in-process broker-backed
    /// actor. Nil (tests, app hosts) keeps every launch unscoped. Guarded by
    /// `queue`; written once at boot before any wiki prepares, read from
    /// launcher-configuration sites.
    private var scopedRunLeaseManager: DaemonScopedRunLeaseManager?

    /// Install the broker-backed lease manager. Idempotent: the FIRST install
    /// wins (the manager owns one registry; a second install would orphan it).
    func installScopedRunLeaseManager(_ manager: DaemonScopedRunLeaseManager) {
        queue.sync {
            guard scopedRunLeaseManager == nil else {
                DebugLog.agent("scoped run: manager already installed — ignoring re-install")
                return
            }
            scopedRunLeaseManager = manager
            DebugLog.agent("scoped run: lease manager installed — managed launches will register scoped runs")
        }
    }

    /// The installed manager, if any.
    func scopedRunManager() -> DaemonScopedRunLeaseManager? {
        queue.sync { scopedRunLeaseManager }
    }

    /// Revoke every live scoped run (daemon shutdown). No-op without a
    /// manager; otherwise hands off to the manager's revoke-all.
    func revokeAllScopedRuns() async {
        guard let manager = queue.sync(execute: { scopedRunLeaseManager }) else { return }
        await manager.revokeAll()
    }

    /// Wrap a resolved launcher factory so EVERY launcher it hands out carries
    /// the scoped-run lease manager (the ingestion queue resolver and the chat
    /// host both build launchers per run/session — the manager must ride each
    /// one). Without a manager (nil), the base factory passes through
    /// unchanged.
    func scopedRunConfiguredFactory(
        _ baseFactory: LauncherFactory
    ) -> LauncherFactory {
        guard let manager = queue.sync(execute: { scopedRunLeaseManager }) else {
            return baseFactory
        }
        return LauncherFactory { wikiID in
            let pair = baseFactory(wikiID: wikiID)
            pair.launcher.scopedRunLeaseManager = manager
            return pair
        }
    }

    private var registry: WikiRegistry

    // MARK: - Daemon epoch + store-family executor (Phase 2b)

    /// The process-global monotonic counter behind ``daemonEpoch``. Each
    /// WikiDaemon instance claims the next value at init, so a restarted
    /// daemon always presents an epoch greater than any previously served
    /// epoch: a stamped store mutation naming an older epoch is a typed
    /// rejection, never a silent replay (plan 2a mutation outcome semantics).
    private static let epochCounter = DaemonEpochCounter()

    /// The epoch this daemon instance serves. Store mutation submissions pin
    /// it (`DaemonMutationStamp.expectedEpoch`); a mismatch is a typed
    /// rejection. Read after the counter claim in both initializers, so it
    /// never aliases a previous instance's value.
    let daemonEpoch: UInt64

    /// The Phase 2b store-family executor, created lazily under `queue`. The
    /// daemon owns it (its outcome ledger and staged-payload table live as
    /// long as the daemon); the executor holds the daemon WEAKLY, so there is
    /// no retain cycle and ownership stays test-friendly.
    private var storeExecutorStorage: DaemonStoreCommandExecutor?
    let searchUpgradeRunner: DaemonSearchUpgradeRunner

    /// The executor for the structured store family (`family: .store`), the
    /// daemon-side half of plans/daemon-only-access.md Phase 2b. One instance
    /// per daemon: its mutation-outcome ledger and staged-payload table are
    /// daemon-scoped state.
    func storeCommandExecutor() -> DaemonStoreCommandExecutor {
        if let executor = queue.sync(execute: { storeExecutorStorage }) {
            return executor
        }
        return queue.sync {
            if let executor = storeExecutorStorage { return executor }
            let executor = DaemonStoreCommandExecutor(daemon: self)
            storeExecutorStorage = executor
            return executor
        }
    }

    /// The projection service (Phase 6, plans/daemon-only-access.md): the
    /// daemon-side half of the READ-ONLY `projection` family the File
    /// Provider extension reads its tree from over the domain socket. Shares
    /// the store executor's daemon-scoped committed-handle table so an
    /// oversized projection reply downloads through the same bounded,
    /// TTL-swept `payloadRead` seam. No per-instance mutable state of its
    /// own; one accessor keeps every dispatcher wiring the same instance.
    func projectionService() -> DaemonProjectionService {
        DaemonProjectionService(
            daemon: self, staging: storeCommandExecutor().payloadStaging)
    }

    /// One structured store operation over XPC (plan 2b slice 1): the JSON
    /// `DaemonStoreRequest` bytes in, the JSON `DaemonDomainReply` envelope
    /// bytes out (its `payload` carries the `DaemonStoreReply`) — the SAME
    /// shape the domain-socket path returns, so the client shim decodes one
    /// reply shape on both transports. Typed failures ride INSIDE the store
    /// reply, and the final envelope is frame-size pre-flighted (an
    /// oversized reply is a typed error, never a truncation).
    ///
    /// `sinkRegistrationID` carries the calling XPC connection's event-sink
    /// registration id so the daemon-scoped `sinkHandshake` can correlate
    /// with the sink that connection exported (Phase 2c); the domain-socket
    /// path passes nil.
    ///
    /// `connectionID` (slice 2) keys the staged-payload table to the calling
    /// XPC connection so its invalidation handler can sweep that
    /// connection's uploads
    /// (``dropStoreUploads(connectionID:)``); nil = unkeyed (domain socket).
    func storeOperationData(
        wikiID: String, request: Data, sinkRegistrationID: UUID? = nil,
        connectionID: String? = nil
    ) async -> Data {
        let domainRequest = DaemonDomainRequest(
            requestID: "xpc-\(ULID.generate())", family: .store,
            operation: "store", payload: request)
        let domainReply = await storeCommandExecutor()
            .handleStoreOperation(
                domainRequest, expectedWikiID: wikiID,
                sinkRegistrationID: sinkRegistrationID,
                connectionID: connectionID)
        do {
            return try DaemonStoreFrameSizing.encodeValidatedReply(domainReply)
        } catch {
            DebugLog.store(
                "wikid: store reply exceeded the frame cap: \(error)")
            let rejected = DaemonStoreReply(
                result: nil,
                error: .unexpected(
                    "the encoded reply exceeded the transport frame cap — "
                        + "narrow the read or read the bulk through "
                        + "payloadRead"))
            let fallback: Data
            do {
                fallback = try DaemonStoreWire.encode(rejected)
            } catch {
                // Encode of this fixed-shape value cannot fail; an empty body
                // is the honest "no reply" and the client surfaces it.
                DebugLog.store("wikid: frame-cap rejection encode failed: \(error)")
                fallback = Data()
            }
            return fallback
        }
    }

    /// The disconnect sweep for one XPC connection's staged store uploads
    /// (slice 2): drops every staged upload AND committed handle the
    /// connection keyed at `payloadBegin`, exactly as
    /// ``DaemonPayloadStagingStore/dropUploads(connectionID:)`` defines.
    /// The exporter's invalidation handler calls this beside its sink
    /// unregister so a dead client's partial uploads never ride out the
    /// TTL.
    func dropStoreUploads(connectionID: String) {
        storeCommandExecutor().payloadStaging.dropUploads(
            connectionID: connectionID)
    }

    #if canImport(WikiFSEngine)
    private var preparedServices: [WikiID: AppServices] = [:]
    private var preparationEpochs: [WikiID: UInt64] = [:]
    #endif
    private var deletingWikiIDs: Set<WikiID> = []
    private var openStores: [WikiID: GRDBWikiStore] = [:]
    private var shutdownTask: Task<Void, Never>?
    #if canImport(WikiFSEngine)
    private let creationTaskRegistry = DaemonCreationTaskRegistry()
    private var creationCoordinator: DaemonWikiCreationCoordinator?
    #endif

    /// The per-connection event-sink proxies the daemon pushes live workload
    /// events to. Populated by `listener(_:shouldAcceptNewConnection:)` when
    /// the app exports its `WikiDaemonEventSink` conformer on the connection.
    /// Events are pushed to these via `pushQueueEvent`/`pushChatEnvelope`.
    /// Held weakly so an invalidated connection's proxy is freed (the #878 leak fix).
    /// macOS-only — `WikiDaemonEventSink` is an `@objc` XPC protocol.
    #if os(macOS)
    /// A strong wrapper for the per-connection event-sink proxy.
    /// Events are pushed to these via `pushQueueEvent`/`pushChatEnvelope`.
    /// The daemon must hold these STRONGLY because XPC proxies passed as
    /// arguments are deallocated if not retained. To avoid leaks, they are
    /// removed via `unregisterEventSink` when the XPC connection is invalidated.
    private struct RegisteredEventSink {
        let id = UUID()
        let sink: WikiDaemonEventSink
    }

    private var eventSinks: [RegisteredEventSink] = []

    /// The Phase 2c store-event coordinator (``DaemonStoreEventCoordinator``):
    /// per-(epoch, wiki) delivery counters, the bounded replay ring, and the
    /// sink handshake phases behind the store EVENT CONTRACT. Created with
    /// the daemon's claimed epoch in both inits; lock-guarded internally, so
    /// the daemon queue, the bus's main-actor handlers, and the store
    /// executor path all touch it directly.
    let storeEvents: DaemonStoreEventCoordinator
    #endif

    // MARK: - Workload host scaffold (Phase 0)

    #if canImport(WikiFSEngine)
    /// The sole queue RPC admission and ownership boundary.
    private let daemonQueueHostBox = DaemonQueueHostBox()

    var daemonQueueHost: DaemonQueueHost {
        daemonQueueHostBox.getOrCreate { makeDaemonQueueHost() }
    }

    private func makeDaemonQueueHost() -> DaemonQueueHost {
        // Claim from the daemon epoch counter so a restarted daemon's queue
        // ownership epoch differs from the one a surviving app still expects
        // — the constant-1 default left that resolution impossible (the app
        // retried admission forever; see DaemonTransportAppCoordinator).
        let initialEpoch = QueueOwnershipEpoch(rawValue: Self.epochCounter.claimNext())
        return DaemonQueueHost(initialEpoch: initialEpoch) { [weak self] in
            guard let self else {
                throw QueueRPCError(code: .unavailable, message: "Daemon queue host was released")
            }
            return try await self.buildQueueResources()
        }
    }
    #endif

    /// Whether the daemon can host workloads (macOS + WikiFSEngine linked).
    /// On Linux, this is always `false` — the workload host is compiled out.
    var canHostWorkloads: Bool {
        #if canImport(WikiFSEngine)
        return true
        #else
        return false
        #endif
    }

    #if os(macOS)
    func signedExtractorProbeData(request data: Data) async -> Data {
        let decoded: SignedWikiDExtractorProbeRequest?
        do {
            decoded = try JSONDecoder().decode(SignedWikiDExtractorProbeRequest.self, from: data)
        } catch {
            DebugLog.extraction("signed extractor probe rejected malformed request: \(error)")
            decoded = nil
        }
        let requestID = decoded?.requestID.prefix(128).description ?? "invalid"
        var packageResolved = false
        var privateDirectory = false
        var exchangeSucceeded = false
        var groupTerminated = false
        var childTerminated = false
        var diagnostics: [String] = []

        guard let decoded,
              decoded.version == SignedWikiDExtractorProbeRequest.currentVersion,
              !decoded.requestID.isEmpty,
              decoded.requestID.count <= 128 else {
            diagnostics.append("invalid request")
            return encodeSignedExtractorProbeReply(
                requestID: requestID,
                packageResolved: false,
                privateDirectory: false,
                exchangeSucceeded: false,
                groupTerminated: false,
                childTerminated: false,
                diagnostics: diagnostics)
        }

        let fileManager = FileManager.default
        let operationDirectory = containerDirectory
            .appendingPathComponent("extractors/v1/operations/wikid-signed-probe", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer {
            do {
                try fileManager.removeItem(at: operationDirectory)
            } catch {
                DebugLog.extraction("signed extractor probe cleanup failed: \(error.localizedDescription)")
            }
        }

        do {
            guard let packageDirectory = ReviewedExtractorPackageResources.packageDirectory(
                named: "SignedWikiDExtractorFixture") else {
                throw SignedExtractorProbeFailure("reviewed fixture package is missing")
            }
            let executable = packageDirectory.appendingPathComponent(
                "bin/extractor-process-fixture", isDirectory: false)
            guard fileManager.isExecutableFile(atPath: executable.path) else {
                throw SignedExtractorProbeFailure("reviewed fixture executable is missing")
            }
            packageResolved = true

            try fileManager.createDirectory(
                at: operationDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            guard chmod(operationDirectory.path, 0o700) == 0 else {
                throw SignedExtractorProbeFailure("operation directory mode setup failed")
            }
            let attributes = try fileManager.attributesOfItem(atPath: operationDirectory.path)
            privateDirectory = (attributes[.posixPermissions] as? NSNumber)?.uint16Value == 0o700
            guard privateDirectory else {
                throw SignedExtractorProbeFailure("operation directory is not private")
            }

            let environment = ["LANG": "C.UTF-8", "LC_ALL": "C.UTF-8"]
            let successInput = try JSONEncoder().encode(
                SignedExtractorFixtureRequest(requestID: decoded.requestID, mode: "success")) + Data([0x0A])
            let successHandle = try RaceFreeProcessGroupRunner.launch(.init(
                executableURL: executable,
                environment: environment,
                currentDirectoryURL: operationDirectory,
                standardInput: successInput,
                stdoutLimit: 16 * 1024,
                stderrLimit: 4 * 1024))
            let success = try await successHandle.result(timeout: .seconds(5))
            exchangeSucceeded = success.terminationStatus == 0
                && validateSignedExtractorFrames(success.stdout, requestID: decoded.requestID)
            guard exchangeSucceeded else {
                throw SignedExtractorProbeFailure("fixture protocol exchange failed")
            }

            let holdInput = try JSONEncoder().encode(
                SignedExtractorFixtureRequest(requestID: decoded.requestID, mode: "holdWithChild")) + Data([0x0A])
            let holdHandle = try RaceFreeProcessGroupRunner.launch(.init(
                executableURL: executable,
                environment: environment,
                currentDirectoryURL: operationDirectory,
                standardInput: holdInput,
                stdoutLimit: 16 * 1024,
                stderrLimit: 4 * 1024))
            let childPID = try await signedExtractorChildPID(
                from: holdHandle.stdoutChunks,
                requestID: decoded.requestID,
                timeout: .seconds(5))
            try await holdHandle.terminateVerifiedGroup()
            _ = try await holdHandle.result(timeout: .seconds(5))
            groupTerminated = await signedExtractorProcessIsGone(holdHandle.processID)
            childTerminated = await signedExtractorProcessIsGone(childPID)
            if !groupTerminated { diagnostics.append("fixture group leader remained live") }
            if !childTerminated { diagnostics.append("fixture child remained live") }
        } catch {
            diagnostics.append(String(error.localizedDescription.prefix(256)))
        }

        return encodeSignedExtractorProbeReply(
            requestID: decoded.requestID,
            packageResolved: packageResolved,
            privateDirectory: privateDirectory,
            exchangeSucceeded: exchangeSucceeded,
            groupTerminated: groupTerminated,
            childTerminated: childTerminated,
            diagnostics: Array(diagnostics.prefix(8)))
    }
    #endif

    // MARK: - Init

    /// Explicit synchronous test and Linux compatibility boundary.
    init(
        containerDirectory: URL,
        testFixtureMakeStore: @escaping (URL, SourceEmbeddingExecutionPolicy) throws -> WikiStore,
        extractionAssembly: ExtractionCompositionOwner.AssemblyFactory? = nil,
        testExtractorCatalog: (any ExtractorPackageCatalogReading)? = nil,
        testWorkloadInvocationHook: (@Sendable (String, WikiID, SourceID) -> Void)? = nil,
        testEmbeddingModel: @escaping @Sendable () -> SourceEmbeddingModel? = { nil }
    ) {
        let claimedEpoch = Self.epochCounter.claimNext()
        self.daemonEpoch = claimedEpoch
        #if os(macOS)
        self.storeEvents = DaemonStoreEventCoordinator(epoch: claimedEpoch)
        self.searchUpgradeRunner = DaemonSearchUpgradeRunner(currentModel: testEmbeddingModel)
        #endif
        self.containerDirectory = containerDirectory
        self.registryPersistence = nil
        self.testFixtureMakeStore = testFixtureMakeStore
        self.testExtractorCatalog = testExtractorCatalog
        self.testWorkloadInvocationHook = testWorkloadInvocationHook
        self.registry = WikiRegistry.load(from: containerDirectory)
        // P3.3: the legacy v0 import is daemon-owned — one shot at daemon
        // start when the registry view is empty (the app's first-run branch
        // is a no-op in remote mode). Init is the pre-serving serialized
        // boundary: nothing serves until it returns, and every later registry
        // mutation runs on `queue`, so no concurrent writer can interleave.
        // Idempotent: the empty-registry gate plus the target-absent guard
        // make re-runs no-ops.
        if registry.isEmpty {
            DaemonLegacyWikiImporter.migrateLegacyWikiIfNeeded(
                into: &registry, containerDirectory: containerDirectory)
        }
        #if canImport(WikiFSEngine)
        self.profileOwner = nil
        let providerServices = MutableAgentProviderServices()
        self.legacyAgentProviderServices = providerServices
        let extractionCredentialStore = KeychainExtractionCredentialStore()
        let acpCredentialStore = KeychainACPCredentialStore()
        // This compatibility boundary resolves the same process extraction
        // graph production uses, so no target builds a second backend resolver.
        let extractionOwner = ExtractionCompositionOwner(
            assemble: extractionAssembly ?? {
                let input = ExtractionProcessInput(
                    services: MutableExtractionServices(),
                    readConfiguration: { ExtractionConfig.load(from: containerDirectory) },
                    readCredential: { extractionCredentialStore.secret($0) },
                    resolveACP: { configuration in
                        // #1368: resolve the login-shell PATH ONCE per
                        // provider resolution — it both finds the provider's
                        // command and rides the extraction profile into the
                        // child, so the ACP extraction spawn gets the same
                        // PATH a chat spawn does instead of the daemon's
                        // minimal one.
                        let loginShellPATH = await PathPreflight.loginShellPATH()
                        return ACPExtractionClient.resolveProvider(
                            containerDirectory: containerDirectory,
                            acpProviderId: configuration.acpProviderId,
                            acpCredentialStore: acpCredentialStore,
                            searchPath: loginShellPATH)
                    },
                    httpFetcher: URLSessionRequestFetcher(),
                    packageContainerDirectory: containerDirectory,
                    packageProcessRole: .daemon)
                let context = try await ProcessExtractionContext.assemble(
                    layout: try ExtractorPackageStoreLayout(
                        appGroupContainerRoot: containerDirectory,
                        processRole: .daemon))
                _ = await context.reconcileNow()
                return ProcessExtractionRuntimeHandle(
                    try await ProcessExtractionServices.assemble(context: context, input: input))
            })
        self.legacyExtractionCompositionOwner = extractionOwner
        Task { await extractionOwner.start() }
        #endif
    }

    #if canImport(WikiFSEngine)
    init(
        containerDirectory: URL,
        profileOwner: DaemonProcessProfileOwner,
        storeBootstrap: StoreBootstrap = StoreBootstrap(),
        registryPersistence: DaemonRegistryPersistence = DaemonRegistryPersistence()
    ) {
        let claimedEpoch = Self.epochCounter.claimNext()
        self.daemonEpoch = claimedEpoch
        #if os(macOS)
        self.storeEvents = DaemonStoreEventCoordinator(epoch: claimedEpoch)
        self.searchUpgradeRunner = DaemonSearchUpgradeRunner()
        #endif
        self.containerDirectory = containerDirectory
        self.registryPersistence = registryPersistence
        self.testFixtureMakeStore = nil
        self.testExtractorCatalog = nil
        self.testWorkloadInvocationHook = nil
        self.registry = WikiRegistry.load(from: containerDirectory)
        // P3.3: same daemon-owned legacy v0 import as the fixture init —
        // one shot at daemon start, empty-registry gated, pre-serving.
        if registry.isEmpty {
            DaemonLegacyWikiImporter.migrateLegacyWikiIfNeeded(
                into: &registry, containerDirectory: containerDirectory)
        }
        self.profileOwner = profileOwner
        self.legacyAgentProviderServices = nil
        self.legacyExtractionCompositionOwner = nil
        self.creationCoordinator = DaemonWikiCreationCoordinator(
            containerDirectory: containerDirectory,
            bootstrap: storeBootstrap,
            persistDescriptor: { [weak self] descriptor in
                guard let self else { throw CancellationError() }
                try self.persistCreatedDescriptor(descriptor, persistence: registryPersistence)
            },
            removeDescriptor: { [weak self] wikiID in
                guard let self else { throw CancellationError() }
                try self.removePersistedDescriptor(wikiID, persistence: registryPersistence)
            },
            prepareProfile: { [weak self] wikiID in
                guard let self else { throw CancellationError() }
                _ = try await self.prepareAndResolveWikiServices(wikiID: wikiID)
            },
            removeProfile: { [weak self] wikiID in
                guard let self else { return }
                _ = self.queue.sync { self.beginWikiDeletionLocked(wikiID) }
                await self.removeWikiProfile(wikiID)
            },
            deleteArtifacts: { [weak self] wikiID in
                guard let self else { return }
                self.finishWikiDeletionWhenDrained(wikiID: wikiID)
            })
    }

    func start() async throws {
        if let profileOwner { _ = try await profileOwner.start() }
    }

    @discardableResult
    func prepareAndResolveWikiServices(wikiID: WikiID) async throws -> AppServices {
        // Coherence gate BEFORE any profile boot or store open — both create
        // the database file, so a deleted wiki must be refused (and evicted)
        // here, not just at the RPC boundary. Callers that reach this
        // directly (chat-host creation, the wiki-creation coordinator) get
        // the same guarantee as `prepareWiki`.
        try await reconcileForOperation(wikiID)
        let admission = queue.sync { () -> (AppServices?, UInt64) in
            (preparedServices[wikiID], preparationEpochs[wikiID, default: 0])
        }
        if let services = admission.0 { return services }
        guard let profileOwner else {
            throw DaemonStoreResolutionError.notPrepared(wikiID)
        }
        let services = try await profileOwner.wiki(wikiID: wikiID)
        // Narrow test seam: the window between boot completion and admission
        // publish is exactly where an app-side delete can land. Nil in
        // production; set by tests to make the race deterministic.
        if let testPreAdmissionHook {
            await testPreAdmissionHook(wikiID)
        }
        guard let store = services.store as? GRDBWikiStore else {
            throw DaemonStoreResolutionError.unavailable(wikiID)
        }
        guard let admitted = try publishPreparedServices(
            services,
            store: store,
            wikiID: wikiID,
            admissionEpoch: admission.1) else {
            // Admission rejected — the wiki was deleted on disk while the
            // profile booted. Clean up NOW (booted profile + any recreated
            // database are ours alone; nothing was admitted) instead of
            // leaving them for a hypothetical next operation.
            await evictDeletedWiki(wikiID)
            throw DaemonStoreResolutionError.unavailable(wikiID)
        }
        return admitted
    }

    /// Publish freshly booted services into the daemon's caches. Returns
    /// `nil` when admission is rejected (the wiki is gone from a successful
    /// disk read) — the caller owns immediate cleanup. Still THROWS on epoch
    /// loss (a concurrent removal/eviction owns that cleanup).
    private func publishPreparedServices(
        _ services: AppServices,
        store: GRDBWikiStore,
        wikiID: WikiID,
        admissionEpoch: UInt64
    ) throws -> AppServices? {
        try queue.sync { () -> AppServices? in
            guard !deletingWikiIDs.contains(wikiID),
                  preparationEpochs[wikiID, default: 0] == admissionEpoch else {
                throw DaemonStoreResolutionError.unavailable(wikiID)
            }
            // Admission re-check: the coherence gate above ran BEFORE the
            // profile boot, and the app can delete the wiki on disk while
            // that boot is in flight. A disk read that SUCCEEDS without the
            // id rejects admission; an unreadable file proves nothing about
            // deletion, so admission proceeds on the memory view.
            switch reconcileRegistry(wikiID) {
            case .deleted, .missing:
                return nil
            case .present, .adopted, .unreadable:
                break
            }
            if let existing = preparedServices[wikiID] { return existing }
            wireEventBus(on: store, wikiID: wikiID)
            cacheStore(store, wikiID: wikiID)
            preparedServices[wikiID] = services
            return services
        }
    }

    // MARK: - Registry coherence (cross-process create/rename/delete)
    //
    // The app owns `wikis.json` and rewrites it out-of-process on every
    // create/rename/delete (`WikiRegistryClient` — no daemon RPC, no
    // registry-level Darwin notification), while this daemon loads its
    // registry once at init. Invariant: every registry-consulting daemon
    // boundary reflects the on-disk registry before acting — create/rename
    // are adopted (disk wins; the app is the primary writer), a deletion
    // proven by a successful read evicts all daemon-held resources for the
    // id before any store open can recreate the database, and an unreadable
    // registry is distinct from a valid empty one (corruption never
    // masquerades as deletion or emptiness; already-serving wikis keep
    // serving). A MISSING file is a fresh install only while the daemon
    // knows no wikis; after that it is unreadable — the app's delete path
    // rewrites the file without the row rather than removing it, so a
    // vanished file must never read as "all wikis deleted".
    //
    // Honest window: the check-then-act against a file another process
    // rewrites is NOT atomic, and no global read/open filesystem lock is
    // taken. A deletion that lands while a profile boots is caught by the
    // admission re-check and cleaned up immediately; one that lands between
    // service publish and chat-host install is caught by the install fence
    // (admission epoch + disk recheck) and torn down; one that lands after
    // admission leaves a serving wiki that the next registry-consulting
    // operation evicts. What remains is only the instant between any fence's
    // disk read and its action — it settles at the next boundary without
    // operator action.

    /// Id-scoped reconcile of the in-memory registry against the on-disk one.
    /// Must be called on the daemon queue. Never awaits, never evicts — the
    /// caller owns the consequence.
    private func reconcileRegistry(_ wikiID: WikiID) -> RegistryCoherence {
        let disk: WikiRegistry
        switch readDiskRegistry() {
        case .loaded(let loaded):
            disk = loaded
        case .unreadable(let reason):
            DebugLog.store("wikid: registry unreadable — keeping in-memory view: \(reason)")
            return .unreadable(reason)
        }
        guard let diskDescriptor = disk.descriptor(id: wikiID) else {
            // Deletion detection must not depend on the in-memory registry
            // alone: the read views (listWikis/resolveWiki) adopt the on-disk
            // registry and drop deleted descriptors without being able to
            // await eviction. The daemon's own lifecycle caches are the
            // durable witness — services or a chat host would not exist for
            // a wiki that never registered.
            let daemonHoldsResources = registry.descriptor(id: wikiID) != nil
                || preparedServices[wikiID] != nil
                || openStores[wikiID] != nil
                || chatHosts[wikiID] != nil
            return daemonHoldsResources ? .deleted : .missing
        }
        guard let memoryDescriptor = registry.descriptor(id: wikiID) else {
            registry.add(diskDescriptor)
            DebugLog.store(
                "wikid: registry adopted late-registered wiki \(wikiID.rawValue) (\(disk.wikis.count) wiki(s) on disk)")
            return .adopted
        }
        if memoryDescriptor != diskDescriptor {
            registry.add(diskDescriptor)
            DebugLog.store(
                "wikid: registry adopted updated descriptor for \(wikiID.rawValue) "
                + "('\(memoryDescriptor.displayName)' → '\(diskDescriptor.displayName)')")
            return .adopted
        }
        return .present
    }

    private enum RegistryCoherence: Sendable, Equatable {
        /// Memory already matches disk for this id.
        case present
        /// Memory was created or refreshed from disk (create/rename adopt).
        case adopted
        /// Disk (read successfully) no longer lists an id memory knows.
        case deleted
        /// Neither memory nor disk knows the id.
        case missing
        /// wikis.json could not be read/decoded — memory untouched. The
        /// payload is the failure description for logging/diagnostics.
        case unreadable(String)
    }

    /// Read-view helper: replace the in-memory registry with the on-disk one
    /// when it reads successfully (serving the app's create/rename/delete
    /// truth), or keep memory and log when unreadable. Never evicts services —
    /// deletion teardown happens at the async operation boundaries, not in a
    /// list lookup. Must be called on the daemon queue.
    private func adoptDiskRegistryIfReadable(reason: String) {
        switch readDiskRegistry() {
        case .loaded(let disk):
            if disk != registry {
                DebugLog.store("wikid: \(reason) — adopted on-disk registry (\(disk.wikis.count) wiki(s))")
                registry = disk
            }
        case .unreadable(let why):
            DebugLog.store("wikid: \(reason) — registry unreadable (\(why)), serving in-memory view")
        }
    }

    private enum DiskRegistryRead {
        case loaded(WikiRegistry)
        case unreadable(String)
    }

    /// Read the on-disk registry for reconcile/adoption. A MISSING file is a
    /// valid empty registry only while the daemon knows no wikis (fresh
    /// install). Once the daemon holds descriptors or serving state, a
    /// missing file is UNREADABLE instead: the app's deletion path rewrites
    /// the file WITHOUT the row (the file still exists) before touching
    /// database files, so a vanished file is never the app deleting wikis —
    /// reading it as "all wikis deleted" would mass-evict serving wikis and
    /// destroy their databases over what may be a transient loss (failed
    /// save, backup tooling). Must be called on the daemon queue.
    private func readDiskRegistry() -> DiskRegistryRead {
        let loaded: WikiRegistry
        do {
            loaded = try WikiRegistry.loadStrictly(from: containerDirectory)
        } catch {
            return .unreadable(String(describing: error))
        }
        if loaded.isEmpty, (!registry.isEmpty || holdsAnyWikiResources()) {
            let path = containerDirectory.appendingPathComponent(WikiRegistry.fileName, isDirectory: false).path
            if !FileManager.default.fileExists(atPath: path) {
                return .unreadable(
                    "registry file missing while the daemon knows \(registry.wikis.count) wiki(s)")
            }
        }
        return .loaded(loaded)
    }

    private func holdsAnyWikiResources() -> Bool {
        !preparedServices.isEmpty || !openStores.isEmpty || !chatHosts.isEmpty
    }

    /// Tear down every daemon-held resource for a wiki a successful disk read
    /// proves deleted: epoch bump (fences concurrent admissions), chat-host
    /// removal + shutdown, prepared/open service release, child profile
    /// removal, registry memory row, and any database files a racing boot
    /// recreated (ULIDs are never reused, so an id's artifacts can never
    /// belong to a future wiki). Idempotent; safe from any boundary.
    ///
    /// GATE-FREE BY DESIGN: callers can run under the chat-host creation gate
    /// (chat-host creation reaches this through `prepareAndResolveWikiServices`
    /// and the rejected-install path), and the gate cannot distinguish its
    /// own creator — waiting on it there would self-deadlock. The epoch bump
    /// is the fence instead: an in-flight creation whose admission predates
    /// the bump fails at publish or at the install fence and never installs a
    /// chat host, so no zombie host can outlive a deletion.
    private func evictDeletedWiki(_ wikiID: WikiID) async {
        let eviction = queue.sync { () -> (Bool, DaemonChatHost?) in
            guard beginWikiDeletionLocked(wikiID) else { return (false, nil) }
            preparationEpochs[wikiID, default: 0] &+= 1
            return (true, chatHosts.removeValue(forKey: wikiID))
        }
        guard eviction.0 else { return }
        let chatHost = eviction.1
        await chatHost?.shutdown()
        let searchRuntime: DaemonSearchRuntime? = queue.sync { () -> DaemonSearchRuntime? in
            preparationEpochs[wikiID, default: 0] &+= 1
            preparedServices.removeValue(forKey: wikiID)
            openStores.removeValue(forKey: wikiID)
            #if os(macOS)
            // Deletion detach: stop delivery and drop the per-wiki event
            // state (Phase 2c).
            storeEvents.forgetWikiDelivery(wikiID)
            #endif
            registry.remove(id: wikiID)
            return searchRuntimes.removeValue(forKey: wikiID)
        }
        await searchRuntime?.shutdown()
        await profileOwner?.removeWiki(wikiID)
        do {
            try await finishWikiDeletion(wikiID: wikiID)
        } catch {
            DebugLog.store("wikid: artifact cleanup for deleted wiki \(wikiID.rawValue) failed: \(error)")
        }
        DebugLog.store("wikid: evicted services for deleted wiki \(wikiID.rawValue)")
    }

    /// Boundary reconcile for the throwing async seams: `prepareWiki` and
    /// `prepareAndResolveWikiServices` (chat-host creation and the
    /// wiki-creation coordinator reach the latter directly, so the gate lives
    /// in both). Adopts create/rename, fails unknown wikis, evicts deleted
    /// ones, and fails distinctly on an unreadable registry — while leaving
    /// already-admitted services serving through an unreadable registry
    /// (corruption must not disturb live wikis).
    private func reconcileForOperation(_ wikiID: WikiID) async throws {
        let outcome = queue.sync {
            deletingWikiIDs.contains(wikiID) ? RegistryCoherence.missing : reconcileRegistry(wikiID)
        }
        switch outcome {
        case .present, .adopted:
            return
        case .missing:
            throw DaemonStoreResolutionError.unavailable(wikiID)
        case .deleted:
            await evictDeletedWiki(wikiID)
            throw DaemonStoreResolutionError.unavailable(wikiID)
        case .unreadable(let reason):
            let alreadyServing = queue.sync {
                preparedServices[wikiID] != nil || openStores[wikiID] != nil || chatHosts[wikiID] != nil
            }
            if alreadyServing { return }
            throw DaemonStoreResolutionError.registryUnreadable(reason)
        }
    }

    func prepareWiki(_ wikiID: WikiID) async throws {
        // Coherence gate FIRST: a deleted wiki must fail before any profile
        // boot or store open (both create the database file), and an
        // app-created/renamed wiki must be visible before resolution.
        try await reconcileForOperation(wikiID)
        if profileOwner != nil {
            _ = try await prepareAndResolveWikiServices(wikiID: wikiID)
        } else {
            try prepareInjectedStore(wikiID: wikiID)
        }
    }

    func removeWikiProfile(_ wikiID: WikiID) async {
        await chatHostCreationGate.waitForCreation(wikiID: wikiID)
        let chatHost = queue.sync { () -> DaemonChatHost? in
            preparationEpochs[wikiID, default: 0] &+= 1
            return chatHosts.removeValue(forKey: wikiID)
        }
        await chatHost?.shutdown()
        // Same atomic retirement as closeStore: the runtime stays in the map
        // while it shuts down (fast `stopped` failures, never writer-lock
        // contention), the pending construction slot stays reserved, and
        // admission waits on the barrier. The child profile is released only
        // after the retirement fully settles.
        let retirement: Task<Void, Never> = queue.sync { () -> Task<Void, Never> in
            #if os(macOS)
            searchUpgradeRunner.retire(wikiID: wikiID)
            #endif
            preparedServices.removeValue(forKey: wikiID)
            openStores.removeValue(forKey: wikiID)
            #if os(macOS)
            // Deletion detach (remove-profile path of the delete
            // coordinator): stop delivery and drop the per-wiki event state
            // (Phase 2c).
            storeEvents.forgetWikiDelivery(wikiID)
            #endif
            let runtime = searchRuntimes[wikiID]
            let pendingTask = searchRuntimeTasks[wikiID]
            let priorRetirement = searchRetirements[wikiID]
            let retirement = Task { [weak self] in
                await priorRetirement?.value
                if let pendingTask {
                    do {
                        _ = try await pendingTask.value
                    } catch {
                        // Fenced or genuinely failed construction — logged
                        // upstream by the construction itself.
                    }
                }
                await runtime?.shutdown()
                guard let self else { return }
                self.queue.sync {
                    if let current = searchRuntimes[wikiID], current === runtime {
                        searchRuntimes[wikiID] = nil
                    }
                    if searchRuntimeTasks[wikiID] == pendingTask {
                        searchRuntimeTasks[wikiID] = nil
                    }
                }
            }
            searchRetirements[wikiID] = retirement
            return retirement
        }
        await retirement.value
        queue.sync {
            if searchRetirements[wikiID] == retirement {
                searchRetirements[wikiID] = nil
            }
        }
        await profileOwner?.removeWiki(wikiID)
    }

    private func processServices() async throws -> DaemonProcessServices? {
        try await profileOwner?.services()
    }

    private func runtimeServices() async throws -> (
        provider: any AgentProviderServices,
        extraction: any ExtractionServices,
        tools: ToolRuntime?
    ) {
        if let services = try await processServices() {
            return (services.agentProvider, services.extraction, services.tools)
        }
        guard let provider = legacyAgentProviderServices,
              let extraction = legacyExtractionCompositionOwner?.services else {
            throw QueueRPCError(code: .unavailable, message: "Daemon runtime services are unavailable")
        }
        return (provider, extraction, nil)
    }
    #endif

    func shutdown() async {
        let task = queue.sync { () -> Task<Void, Never> in
            if let shutdownTask { return shutdownTask }
            let task = Task { [weak self] in
                guard let self else { return }
                self.stopHeartbeat()
                #if os(macOS)
                self.searchUpgradeRunner.shutdown()
                #endif
                #if canImport(WikiFSEngine)
                await self.creationCoordinator?.beginShutdown()
                await self.creationTaskRegistry.cancelAndWait()
                let status = await self.daemonQueueHost.status()
                do {
                    _ = try await self.daemonQueueHost.relinquish(expectedEpoch: status.epoch)
                } catch {
                    DebugLog.store("wikid: queue shutdown did not settle cleanly: \(error)")
                }
                await self.chatHostCreationGate.closeAndWait()
                let chatHosts = self.queue.sync { () -> [DaemonChatHost] in
                    let hosts = Array(self.chatHosts.values)
                    self.chatHosts.removeAll()
                    return hosts
                }
                for chatHost in chatHosts {
                    await chatHost.shutdown()
                }
                let pendingSearchTasks = self.queue.sync { () -> [Task<DaemonSearchRuntime, Error>] in
                    let tasks = Array(self.searchRuntimeTasks.values)
                    self.searchRuntimeTasks.removeAll()
                    return tasks
                }
                for task in pendingSearchTasks {
                    // A construction finishing during shutdown is shut down
                    // with everything else; a FAILED construction at shutdown
                    // is expected (the daemon is going away) and only logged.
                    do {
                        let runtime = try await task.value
                        await runtime.shutdown()
                    } catch {
                        DebugLog.store(
                            "wikid: pending search construction abandoned at shutdown: \(error)")
                    }
                }
                // Snapshot AFTER the constructions settled so one that landed
                // during the drain cannot escape this pass.
                let searchRuntimes = self.queue.sync { () -> [DaemonSearchRuntime] in
                    let runtimes = Array(self.searchRuntimes.values)
                    self.searchRuntimes.removeAll()
                    return runtimes
                }
                for searchRuntime in searchRuntimes {
                    await searchRuntime.shutdown()
                }
                // Settle any in-flight close/remove retirements so their
                // writers are released before the process exits.
                let searchRetirements = self.queue.sync { () -> [Task<Void, Never>] in
                    let retirements = Array(self.searchRetirements.values)
                    self.searchRetirements.removeAll()
                    return retirements
                }
                for retirement in searchRetirements {
                    await retirement.value
                }
                if let profileOwner = self.profileOwner {
                    await profileOwner.shutdown()
                } else if let extractionOwner = self.legacyExtractionCompositionOwner {
                    await extractionOwner.shutdown()
                }
                #endif
            }
            shutdownTask = task
            return task
        }
        await task.value
    }

    // MARK: - Liveness heartbeat (#878 BLOCKER 1.2)

    /// The background heartbeat task. Stored so tests can cancel it.
    private var heartbeatTask: Task<Void, Never>?

    #if os(macOS)
    /// Heartbeat interval: 60 s in production. Overridable for tests.
    var heartbeatInterval: Duration = .seconds(60)
    #else
    var heartbeatInterval: UInt64 = 60_000_000_000
    #endif

    /// Narrow test seam for the deletion-during-prepare race: invoked after
    /// the wiki profile boot completes and before admission is published —
    /// the exact window an app-side delete can land in. Nil in production;
    /// set only by tests (see `WikiDaemonWorkloadHostTests`).
    var testPreAdmissionHook: (@Sendable (WikiID) async -> Void)?

    /// Narrow test seam for the deletion-after-publish race: invoked after
    /// services are admitted and the chat host is constructed, immediately
    /// before the fenced install. Nil in production.
    var testPreInstallHook: (@Sendable (WikiID) async -> Void)?

    /// Start a recurring liveness heartbeat that logs every 60 s:
    /// `wikid: heartbeat — active sessions=N, queue items=M`.
    ///
    /// The heartbeat is visible in Console.app (`log show` on the
    /// `com.selfdrivingwiki.debug` subsystem) so an operator can confirm at a
    /// glance that the daemon is alive and see its current load. Idempotent —
    /// calling twice cancels the prior task.
    func startHeartbeat() {
        heartbeatTask?.cancel()
        #if os(macOS)
        let interval = heartbeatInterval
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                // Task.sleep only throws CancellationError — expected, not actionable.
                // swiftlint:disable:next silent_try_optional
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { break }
                await self.emitHeartbeat()
            }
        }
        #else
        let intervalNs = heartbeatInterval
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                // Task.sleep only throws CancellationError — expected, not actionable.
                // swiftlint:disable:next silent_try_optional
                try? await Task.sleep(nanoseconds: intervalNs)
                guard !Task.isCancelled, let self else { break }
                await self.emitHeartbeat()
            }
        }
        #endif
    }

    /// Stop the heartbeat (e.g. for tests).
    func stopHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
    }

    /// Emit one heartbeat log line with current session + queue counts.
    func emitHeartbeat() async {
        let sessionCount = queue.sync {
            #if os(macOS)
            return eventSinks.count
            #else
            return 0
            #endif
        }
        #if canImport(WikiFSEngine)
        let activeCount: Int
        let recentCount: Int
        do {
            let result = try await daemonQueueHost.perform { engine in
                await engine.snapshot()
            }
            activeCount = result.value.activeItems.count
            recentCount = result.value.recentItems.count
        } catch {
            activeCount = 0
            recentCount = 0
            DebugLog.store("wikid: heartbeat queue unavailable: \(error)")
        }
        DebugLog.store("wikid: heartbeat — active sessions=\(sessionCount), queue=\(activeCount) active / \(recentCount) recent")
        #else
        DebugLog.store("wikid: heartbeat — active sessions=\(sessionCount), queue=0 active / 0 recent")
        #endif
    }

    // MARK: - Registry

    func listWikis() -> Data {
        queue.sync {
            // Read view: serve the app's on-disk truth (fresh wikis + renames
            // done app-side appear without a daemon restart).
            adoptDiskRegistryIfReadable(reason: "listWikis")
            return (DebugLog.trying("JSONEncoder.encode", operation: { try JSONEncoder().encode(registry.wikis) })) ?? Data()
        }
    }

    #if canImport(WikiFSEngine)
    func startCreateWikiTask(name: String) async -> Task<Data?, Never> {
        let taskID = UUID()
        let task = Task<Data?, Never> { [weak self] in
            guard let self else { return nil }
            let result = await self.createWiki(name: name)
            await self.creationTaskRegistry.remove(id: taskID)
            return result
        }
        await creationTaskRegistry.insert(task, id: taskID)
        return task
    }

    func createWiki(name: String) async -> Data? {
        guard profileOwner != nil, let creationCoordinator else {
            DebugLog.store("wikid: production create requested without a profile owner")
            return nil
        }
        do {
            let descriptor = try await creationCoordinator.createWiki(name: name)
            // Registry event (Phase 3 slice 2): the daemon's wikis.json
            // mutation answers with a wikid.registry-event.v1 payload. Called
            // OUTSIDE any queue.sync block (the helper snapshots the sink
            // table on the queue).
            deliverRegistryEvent(
                .created, wikiID: descriptor.id, displayName: descriptor.displayName)
            return try JSONEncoder().encode(descriptor)
        } catch {
            DebugLog.store("wikid: createWiki failed: \(error)")
            return nil
        }
    }
    #endif

    static func descriptorAfterHomeSeed(
        _ descriptor: WikiDescriptor,
        listPages: () throws -> [WikiPageSummary],
        createHome: () throws -> PageID
    ) -> WikiDescriptor {
        do {
            guard try listPages().isEmpty else { return descriptor }
            let homeID = try createHome()
            guard descriptor.homePageID == nil else { return descriptor }
            var updated = descriptor
            updated.homePageID = homeID
            return updated
        } catch {
            DebugLog.store("wikid: Home seeding failed for \(descriptor.id): \(error)")
            return descriptor
        }
    }

    /// Synchronous test/Linux compatibility boundary. Production uses
    /// `createWiki(name:) async` with `StoreBootstrap` and child profiles.
    func testFixtureCreateWiki(name: String) -> Data? {
        // The registry mutation + its event stay split: the queue.sync block
        // performs the mutation, the event is delivered AFTER the block
        // returns (the emit helper snapshots the sink table on the queue —
        // nesting would deadlock).
        let created: (data: Data?, descriptor: WikiDescriptor?) = queue.sync { () -> (Data?, WikiDescriptor?) in
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = trimmed.isEmpty ? "Untitled Wiki" : trimmed
            let descriptor = WikiDescriptor.make(displayName: displayName)

            // Open + seed the DB (runs the bootstrap ladder — pages, system prompt, search tables)
            let dbURL = databaseURL(forWikiID: descriptor.id)
            do {
                guard let testFixtureMakeStore else { return (nil, nil) }
                let store = try testFixtureMakeStore(dbURL, .daemonManaged) as? GRDBWikiStore
                if let store {
                    wireEventBus(on: store, wikiID: descriptor.id)
                    cacheStore(store, wikiID: descriptor.id)
                } else {
                    openStores[descriptor.id] = nil
                }
            } catch {
                DebugLog.store("wikid: createWiki failed for \(descriptor.id): \(error)")
                return (nil, nil)
            }

            if let store = openStores[descriptor.id] {
                registry.add(Self.descriptorAfterHomeSeed(
                    descriptor,
                    listPages: { try store.listPages(sortBy: .newestFirst) },
                    createHome: {
                        // Bootstrap is a user action, not a legacy import (#797).
                        try store.createPage(title: "Home", createdBy: PageAuthor.user.rawValue).id
                    }))
            } else {
                registry.add(descriptor)
            }

            DebugLog.trying("registry.save", operation: { try registry.save(to: containerDirectory) })
            let data = DebugLog.trying("JSONEncoder.encode", operation: {
                try JSONEncoder().encode(registry.descriptor(id: descriptor.id) ?? descriptor)
            })
            return (data, registry.descriptor(id: descriptor.id) ?? descriptor)
        }
        if let descriptor = created.descriptor {
            deliverRegistryEvent(
                .created, wikiID: descriptor.id, displayName: descriptor.displayName)
        }
        return created.data
    }

    #if canImport(WikiFSEngine)
    func deleteWiki(id wikiID: WikiID) async -> Bool {
        guard profileOwner != nil, let creationCoordinator else {
            DebugLog.store("wikid: production delete requested without a profile owner")
            return false
        }
        guard let registryPersistence else { return false }
        await creationCoordinator.awaitCreationSettlement(wikiID: wikiID)
        guard queue.sync(execute: { beginWikiDeletionLocked(wikiID) }) else { return false }
        await removeWikiProfile(wikiID)
        do {
            do {
                try removePersistedDescriptor(wikiID, persistence: registryPersistence)
            } catch {
                clearDeletionFence(wikiID)
                throw error
            }
            try await finishWikiDeletion(wikiID: wikiID)
            // Registry event (Phase 3 slice 2) — outside any queue.sync block.
            deliverRegistryEvent(.deleted, wikiID: wikiID, displayName: nil)
            return true
        } catch {
            DebugLog.store("wikid: deleteWiki failed for \(wikiID.rawValue): \(error)")
            return false
        }
    }
    #endif

    private func removeFixtureWiki(id wikiID: WikiID) -> Bool {
        queue.sync {
            guard beginWikiDeletionLocked(wikiID) else { return false }
            #if os(macOS)
            storeEvents.forgetWikiDelivery(wikiID)
            #endif
            openStores.removeValue(forKey: wikiID)
            registry.remove(id: wikiID)
            DebugLog.trying("registry.save", operation: { try registry.save(to: containerDirectory) })
            return true
        }
    }

    func testFixtureDeleteWiki(id wikiID: WikiID) -> Bool {
        guard removeFixtureWiki(id: wikiID) else { return false }
        finishWikiDeletionWhenDrained(wikiID: wikiID)
        deliverRegistryEvent(.deleted, wikiID: wikiID, displayName: nil)
        return true
    }

    func renameWiki(id wikiID: WikiID, name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // Same mutation/event split as the fixture create/delete above.
        let renamed: Bool = queue.sync { () -> Bool in
            guard !trimmed.isEmpty else { return false }
            switch reconcileRegistry(wikiID) {
            case .missing, .deleted:
                // Sync seam — it cannot await the deletion teardown; the async
                // boundaries (prepare/open) own eviction. Refuse the rename.
                return false
            case .unreadable(let reason):
                // Renaming from memory then saving would overwrite the corrupt
                // file with an unverified view — refuse instead.
                DebugLog.store("wikid: renameWiki \(wikiID.rawValue) — registry unreadable, refusing: \(reason)")
                return false
            case .present, .adopted:
                break
            }
            registry.rename(id: wikiID, to: trimmed)
            DebugLog.trying("registry.save", operation: { try registry.save(to: containerDirectory) })
            return true
        }
        if renamed {
            deliverRegistryEvent(.renamed, wikiID: wikiID, displayName: trimmed)
        }
        return renamed
    }

    func resolveWiki(selector: String) -> Data? {
        queue.sync {
            // Read view: resolve against the app's on-disk truth so both ULID
            // and display-name selectors see app-side renames/creations.
            adoptDiskRegistryIfReadable(reason: "resolveWiki")
            // Mirrors WikiResolver.descriptor(forSelector:): ULID first, then displayName
            let descriptor = registry.descriptor(id: WikiID(rawValue: selector))
                ?? registry.wikis.first { $0.displayName == selector }
            return descriptor.flatMap { desc in DebugLog.trying("JSONEncoder.encode", operation: { try JSONEncoder().encode(desc) }) }
        }
    }

    // MARK: Registry over the CLI socket (Phase 2 of plans/cli-domain-commands.md)

    /// `createWiki` for the socket dispatcher: the production coordinator
    /// path when a profile owner exists (full bootstrap + child profile),
    /// the synchronous fixture seam otherwise (tests and Linux). Mirrors the
    /// `openStore` split. `nil` = creation failed; the dispatcher turns that
    /// into a typed `operationFailed`.
    #if canImport(WikiFSEngine)
    func createWikiOverSocket(name: String) async -> Data? {
        if profileOwner != nil {
            return await createWiki(name: name)
        }
        return testFixtureCreateWiki(name: name)
    }

    /// `deleteWiki` for the socket dispatcher: the production path (await
    /// creation settlement, full eviction — search runtime shutdown, child
    /// profile removal, registry row, database artifacts) when a profile
    /// owner exists, the fixture seam otherwise.
    func deleteWikiOverSocket(id wikiID: WikiID) async -> Bool {
        if profileOwner != nil {
            return await deleteWiki(id: wikiID)
        }
        guard removeFixtureWiki(id: wikiID) else { return false }
        do {
            try await finishWikiDeletion(wikiID: wikiID)
        } catch {
            DebugLog.store("wikid: fixture wiki deletion failed: \(error)")
            return false
        }
        deliverRegistryEvent(.deleted, wikiID: wikiID, displayName: nil)
        return true
    }
    #else
    func createWikiOverSocket(name: String) -> Data? {
        testFixtureCreateWiki(name: name)
    }

    func deleteWikiOverSocket(id wikiID: WikiID) -> Bool {
        testFixtureDeleteWiki(id: wikiID)
    }
    #endif

    // MARK: - Store lifecycle

    func openStore(wikiID: WikiID) async -> Bool {
        do {
            try await prepareWiki(wikiID)
            _ = try resolvePreparedStore(wikiID: wikiID)
            return true
        } catch {
            DebugLog.store("wikid: openStore failed for \(wikiID.rawValue): \(error)")
            return false
        }
    }

    /// Open failure the gRPC route can map without losing meaning: an
    /// unknown wiki is CODE_WIKI_NOT_FOUND, everything else keeps its
    /// typed store error (CODE_STORE_OPEN_FAILED / CODE_STORE_SQLITE per
    /// the typed-failures table). The Bool form above stays for legacy
    /// callers.
    enum StoreOpenFailure: Error {
        case wikiNotFound
        case store(DaemonStoreError)
    }

    func openStoreTyped(wikiID: WikiID) async -> Result<Void, StoreOpenFailure> {
        guard registry.descriptor(id: wikiID) != nil else {
            return .failure(.wikiNotFound)
        }
        do {
            try await prepareWiki(wikiID)
            _ = try resolvePreparedStore(wikiID: wikiID)
            return .success(())
        } catch {
            DebugLog.store("wikid: openStore failed for \(wikiID.rawValue): \(error)")
            return .failure(.store(.open(String(describing: error))))
        }
    }

    func closeStore(wikiID: WikiID) async {
        #if canImport(WikiFSEngine)
        // The search runtime is derived state (recreated from the store on
        // the next query), so a client session close releases it even while
        // production profile-backed services stay prepared.
        //
        // The retirement is registered ATOMICALLY with the fence: the runtime
        // STAYS in the map while it shuts down (in-flight queries fail
        // `stopped` fast instead of contending on the writer lock), the
        // pending construction slot stays reserved until its candidate is
        // released, and admission during the close awaits the barrier instead
        // of seeing a half-torn-down state and starting a competing writer.
        let retirement: Task<Void, Never> = queue.sync { () -> Task<Void, Never> in
            // Fence any in-flight construction: its install check sees the
            // bumped epoch and rejects (shutting its candidate down).
            preparationEpochs[wikiID, default: 0] &+= 1
            if preparedServices[wikiID] == nil {
                openStores.removeValue(forKey: wikiID)
                #if os(macOS)
                searchUpgradeRunner.retire(wikiID: wikiID)
                // Close-only detach: stop delivery but KEEP the per-wiki
                // counters/ring — a re-prepared wiki continues this epoch's
                // sequence (Phase 2c).
                storeEvents.closeWikiDelivery(wikiID)
                #endif
            }
            let runtime = searchRuntimes[wikiID]
            let pendingTask = searchRuntimeTasks[wikiID]
            let priorRetirement = searchRetirements[wikiID]
            let retirement = Task { [weak self] in
                await priorRetirement?.value
                if let pendingTask {
                    do {
                        _ = try await pendingTask.value
                    } catch {
                        // Fenced rejection — the expected post-close outcome.
                    }
                }
                await runtime?.shutdown()
                guard let self else { return }
                // Identity-conditional release: a reopen that raced this
                // retirement may already hold newer state we must not drop.
                self.queue.sync {
                    if let current = searchRuntimes[wikiID], current === runtime {
                        searchRuntimes[wikiID] = nil
                    }
                    if searchRuntimeTasks[wikiID] == pendingTask {
                        searchRuntimeTasks[wikiID] = nil
                    }
                }
            }
            searchRetirements[wikiID] = retirement
            return retirement
        }
        await retirement.value
        // The retirement's own barrier entry vacates after it settles (a
        // newer retirement, if any, is left in place).
        queue.sync {
            if searchRetirements[wikiID] == retirement {
                searchRetirements[wikiID] = nil
            }
        }
        #else
        queue.sync {
            openStores.removeValue(forKey: wikiID)
        }
        #endif
    }

    /// Resolve a store only after its wiki services have been prepared.
    /// Synchronous queue/chat closures use this cache-only seam and never open
    /// SQLite or await a profile while holding the daemon queue.
    func resolvePreparedStore(wikiID: WikiID) throws -> GRDBWikiStore {
        try queue.sync {
            guard let store = openStores[wikiID] else {
                throw DaemonStoreResolutionError.notPrepared(wikiID)
            }
            return store
        }
    }

    /// The wiki store for one Phase 3 domain-command execution
    /// (plans/cli-domain-commands.md). Production admits the wiki's prepared
    /// services — the same profile boot every other per-wiki operation goes
    /// through (`prepareAndResolveWikiServices`); the fixture path (tests,
    /// `testFixtureMakeStore`) admits the injected store. This is the ONLY
    /// store source for the command families: no direct SQLite opens.
    func domainCommandStore(wikiID: WikiID) async throws -> WikiStore {
        #if canImport(WikiFSEngine)
        if profileOwner != nil {
            let services = try await prepareAndResolveWikiServices(wikiID: wikiID)
            return services.store
        }
        #endif
        try prepareInjectedStore(wikiID: wikiID)
        return try resolvePreparedStore(wikiID: wikiID)
    }

    /// The durable per-wiki queue read behind `wikictl job list/get` (Phase 3
    /// of plans/cli-domain-commands.md). `queueSnapshot` is a bounded
    /// active+recent window for UI bootstrap; job inspection needs the FULL
    /// terminal history, which is what `QueueStore.loadItems(wikiID:)` reads.
    /// The queue store opens READ-ONLY beside the engine's writer connection —
    /// the same WAL pattern the transcribe completion poll uses — and a
    /// missing queue database is an empty list, never a file creation. The
    /// wiki leg (a source counts as extraction-completed when a processed-
    /// markdown HEAD exists) reads through ``domainCommandStore(wikiID:)``.
    func queueWikiItems(
        wikiID: WikiID,
        itemID: QueueItemID?
    ) async throws -> (items: [QueueItem], completedSourceIDs: Set<SourceID>) {
        let allItems: [QueueItem]
        if FileManager.default.fileExists(atPath: queueDatabaseURL.path) {
            let queueStore = try QueueStore(readOnlyDatabaseURL: queueDatabaseURL)
            defer { queueStore.close() }
            allItems = try queueStore.loadItems(wikiID: wikiID)
        } else {
            allItems = []
        }
        let selected = itemID.map { id in allItems.filter { $0.id == id } } ?? allItems
        var completedSourceIDs = Set<SourceID>()
        if !selected.isEmpty {
            let store = try await domainCommandStore(wikiID: wikiID)
            for sourceID in Set(selected.flatMap(\.payload.sourceIDs)) {
                if try await store.processedMarkdownHead(sourceID: sourceID) != nil {
                    completedSourceIDs.insert(sourceID)
                }
            }
        }
        return (selected, completedSourceIDs)
    }

    /// The one-item queue state snapshot behind the transcribe completion wait
    /// (Phase 5 of plans/cli-domain-commands.md). The CLI polls this over the
    /// socket with a sleep between calls instead of holding its own read-only
    /// queue connection open for the job's duration — the queue store opens
    /// HERE, read-only beside the engine's writer (the same WAL pattern
    /// `queueWikiItems` uses), and each answer is a complete snapshot, so a
    /// poll round trip is as short as any other queue read. An unknown item is
    /// a typed `notFound`: the durable terminal history is never deleted, so a
    /// missing row mid-wait is a genuine anomaly, not a "still running".
    func queueItemState(
        itemID: QueueItemID
    ) async throws -> (state: String, error: String?) {
        guard FileManager.default.fileExists(atPath: queueDatabaseURL.path) else {
            throw DaemonDomainError(
                code: .notFound,
                message: "no queue item matching \(itemID.rawValue)")
        }
        let queueStore = try QueueStore(readOnlyDatabaseURL: queueDatabaseURL)
        defer { queueStore.close() }
        guard let item = try queueStore.getItem(itemID) else {
            throw DaemonDomainError(
                code: .notFound,
                message: "no queue item matching \(itemID.rawValue)")
        }
        return (state: item.state.rawValue, error: item.error)
    }

    /// The queue item's OWNING wiki, or nil when no row matches — the
    /// authorization lookup for item-only scoped queue requests (plans/
    /// agent-sandbox-scoping.md §6: knowledge of an item id is not access;
    /// the owning wiki resolves BEFORE authorization). The queue store opens
    /// HERE, read-only beside the engine's writer — the same WAL pattern
    /// `queueItemState` uses — so the lookup is one short read.
    func queueItemOwningWiki(itemID: QueueItemID) async throws -> WikiID? {
        guard FileManager.default.fileExists(atPath: queueDatabaseURL.path) else {
            return nil
        }
        let queueStore = try QueueStore(readOnlyDatabaseURL: queueDatabaseURL)
        defer { queueStore.close() }
        return try queueStore.getItem(itemID)?.wikiID
    }

    private func preparedStoreIfAvailable(wikiID: WikiID) -> GRDBWikiStore? {
        do {
            return try resolvePreparedStore(wikiID: wikiID)
        } catch {
            DebugLog.store("wikid: prepared store unavailable for \(wikiID.rawValue): \(error)")
            return nil
        }
    }

    /// The prepared store for one wiki when one is open, for the WikiApi
    /// socket source reads (GetSource, ReadContent source arms). nil when
    /// the wiki's store is not open; the seam answers the typed not-found.
    func wikiAPIStoreIfPrepared(wikiID: WikiID) -> GRDBWikiStore? {
        preparedStoreIfAvailable(wikiID: wikiID)
    }

    private func prepareInjectedStore(wikiID: WikiID) throws {
        try queue.sync {
            guard !deletingWikiIDs.contains(wikiID) else {
                throw DaemonStoreResolutionError.unavailable(wikiID)
            }
            if openStores[wikiID] != nil { return }
            guard registry.descriptor(id: wikiID) != nil else {
                throw DaemonStoreResolutionError.unavailable(wikiID)
            }
            guard let testFixtureMakeStore,
                  let store = try testFixtureMakeStore(databaseURL(forWikiID: wikiID), .daemonManaged) as? GRDBWikiStore else {
                throw DaemonStoreResolutionError.unavailable(wikiID)
            }
            wireEventBus(on: store, wikiID: wikiID)
            cacheStore(store, wikiID: wikiID)
        }
    }

    /// Sentinel returned by ``changeToken(wikiID:)`` when reading the store's
    /// change token throws. A genuine change token is always colon-joined
    /// integers (e.g. `"0:0:0:…"`), so this is syntactically distinguishable
    /// from a real "no changes" token — and it never matches a previously
    /// cached anchor, so callers (the File Provider enumerator) treat it as
    /// "changed" and re-sync rather than silently skipping an update (#487).
    /// Contrast with `""`, which means the wikiID is unknown (not registered).
    static let errorTokenSentinel = "<<changeToken-read-error>>"

    func changeToken(wikiID: WikiID) async -> String {
        switch queue.sync(execute: { reconcileRegistry(wikiID) }) {
        case .deleted:
            await evictDeletedWiki(wikiID)
            return ""
        case .missing:
            return ""
        case .unreadable(let reason):
            // Keep live wikis serving; only report the sentinel when nothing
            // is admitted (the File Provider treats it as "changed").
            let alreadyServing = queue.sync {
                preparedServices[wikiID] != nil || openStores[wikiID] != nil
            }
            if !alreadyServing {
                DebugLog.store("wikid: changeToken for \(wikiID.rawValue) — registry unreadable: \(reason)")
                return Self.errorTokenSentinel
            }
        case .present, .adopted:
            break
        }
        do {
            try await prepareWiki(wikiID)
            let store = try resolvePreparedStore(wikiID: wikiID)
            return try store.changeToken().rawString
        } catch {
            DebugLog.store("wikid: changeToken() failed for \(wikiID.rawValue): \(error)")
            return Self.errorTokenSentinel
        }
    }

    // MARK: - Internal

    #if canImport(WikiFSEngine)
    private func persistCreatedDescriptor(
        _ descriptor: WikiDescriptor,
        persistence: DaemonRegistryPersistence
    ) throws {
        try queue.sync {
            registry.add(descriptor)
            do {
                try persistence.save(registry, containerDirectory)
            } catch {
                registry.remove(id: descriptor.id)
                throw error
            }
        }
    }

    private func removePersistedDescriptor(
        _ wikiID: WikiID,
        persistence: DaemonRegistryPersistence
    ) throws {
        try queue.sync {
            let removed = registry.descriptor(id: wikiID)
            registry.remove(id: wikiID)
            do {
                try persistence.save(registry, containerDirectory)
            } catch {
                if let removed { registry.add(removed) }
                throw error
            }
            preparedServices.removeValue(forKey: wikiID)
            openStores.removeValue(forKey: wikiID)
            #if os(macOS)
            // Deletion detach: stop delivery and drop the per-wiki event
            // state (Phase 2c).
            storeEvents.forgetWikiDelivery(wikiID)
            #endif
        }
    }
    #endif

    /// Call on the daemon queue before releasing references to the store.
    private func beginWikiDeletionLocked(_ wikiID: WikiID) -> Bool {
        guard deletingWikiIDs.insert(wikiID).inserted else { return false }
        #if os(macOS)
        searchUpgradeRunner.retire(wikiID: wikiID)
        #endif
        return true
    }

    private func clearDeletionFence(_ wikiID: WikiID) {
        queue.sync { _ = deletingWikiIDs.remove(wikiID) }
    }

    private func finishWikiDeletion(wikiID: WikiID) async throws {
        #if os(macOS)
        guard await searchUpgradeRunner.waitForRetirement(wikiID: wikiID) else {
            DebugLog.store("wikid: deferring artifact cleanup for \(wikiID.rawValue) while embedding work drains")
            finishWikiDeletionWhenDrained(wikiID: wikiID)
            return
        }
        #endif
        defer { clearDeletionFence(wikiID) }
        try deleteDatabaseArtifacts(wikiID: wikiID)
    }

    private func finishWikiDeletionWhenDrained(wikiID: WikiID) {
        #if os(macOS)
        if searchUpgradeRunner.hasJobs(wikiID: wikiID) {
            Task.detached(priority: .utility) { [self] in
                guard await searchUpgradeRunner.drain(wikiID: wikiID) else { return }
                removeDeletedWikiArtifacts(wikiID)
            }
            return
        }
        #endif
        removeDeletedWikiArtifacts(wikiID)
    }

    private func removeDeletedWikiArtifacts(_ wikiID: WikiID) {
        defer { clearDeletionFence(wikiID) }
        do {
            try deleteDatabaseArtifacts(wikiID: wikiID)
        } catch {
            DebugLog.store("wikid: artifact cleanup for deleted wiki \(wikiID.rawValue) failed: \(error)")
        }
    }

    private func deleteDatabaseArtifacts(wikiID: WikiID) throws {
        let databaseURL = databaseURL(forWikiID: wikiID)
        let fileManager = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            let path = databaseURL.path + suffix
            guard fileManager.fileExists(atPath: path) else { continue }
            try fileManager.removeItem(atPath: path)
        }
        // The derived Tantivy index directory is intentionally NOT removed
        // here: a pending construction candidate may hold the index writer
        // (it is fenced, not awaited, in the gate-free eviction path), and
        // deleting files under a live writer recreates the destructive race
        // this daemon avoids everywhere else. Retention is safe — the
        // directory is keyed to a ULID that is never reused.
    }

    private func databaseURL(forWikiID id: WikiID) -> URL {
        containerDirectory.appendingPathComponent("\(id.rawValue).sqlite", isDirectory: false)
    }

    /// Attach a per-wiki `WikiEventBus` to `store` whose all-events listener
    /// forwards every committed mutation to a Darwin change notification.
    ///
    /// The daemon's stores live in a separate process from the app, so the
    /// store's own `ResourceChangeEvent` emissions (from `mutate()`) can't
    /// reach the app directly. This wiring bridges them: each event →
    /// `DarwinNotifier.postChange()` → the app's `WikiChangeBridge`
    /// receives the cross-process Darwin notification → coalesces → reloads.
    ///
    /// Without it, daemon-only writes that never pass through an agent
    /// `onUnlock` callback (summarizer writes, queue-extraction completion,
    /// chat-message appends) emit into a nil bus and the app never learns about
    /// them (#871 follow-up): persisted chat summaries stayed invisible and
    /// completed queue items never refreshed the Activity window. Idempotent —
    /// a no-op if the store already carries a bus.
    ///
    /// `eventBus` stays optional on `GRDBWikiStore` itself because `wikictl`
    /// and the File Provider's read-only open intentionally run busless. The
    /// daemon, however, treats a busless store as a programming error: the
    /// trailing `assert` is the **mandatory-bus invariant** — it fires in debug
    /// builds if wiring was skipped or the assignment didn't stick.
    private func wireEventBus(on store: GRDBWikiStore, wikiID: WikiID) {
        if store.eventBus == nil {
            let bus = WikiEventBus(wikiID: wikiID)
            #if os(macOS)
            // The store EVENT CONTRACT tap (Phase 2c): every committed
            // mutation ALSO becomes a stamped deliverEvent envelope. The
            // change token is read at DELIVERY time (post-commit, cheap
            // bounded fold — never inside the write); a failed read ships
            // the sentinel (#487 rule: never matches a cached anchor). The
            // store is captured weakly — an emit whose handler lands after
            // an eviction skips the token read instead of resurrecting the
            // store, and that window's delivery is covered by the client's
            // change-token reconciliation.
            let token = bus.subscribe(nil) { [weak self, weak store] event in
                DarwinNotifier.postChange()
                guard let self, let store else { return }
                let deliveredToken: String
                do {
                    deliveredToken = try store.changeToken().rawString
                } catch {
                    DebugLog.store(
                        "wikid: store-event token read failed for "
                            + "\(wikiID.rawValue): \(error)")
                    deliveredToken = Self.errorTokenSentinel
                }
                let proxies = self.eventSinkProxies()
                _ = self.storeEvents.ingest(
                    event: event, changeToken: deliveredToken,
                    proxies: proxies)
            }
            store.eventBus = bus
            storeEvents.attach(wikiID: wikiID, bus: bus, token: token)
            #else
            bus.subscribe(nil) { event in
                DarwinNotifier.postChange()
            }
            store.eventBus = bus
            #endif
        }
        assert(
            store.eventBus != nil,
            "Daemon store must have a WikiEventBus attached — DarwinNotifier will never fire without it")
    }

    /// Cache `store` under `wikiID` in `openStores`. The **sole sanctioned
    /// insertion point** — enforces the daemon invariant that every held store
    /// carries a change bus (#871 follow-up), so a future store-creation path
    /// that forgets to call `wireEventBus` still trips the assert the moment it
    /// tries to cache the store. Removals (`closeStore`/`deleteWiki`) bypass
    /// this. Do NOT assign `openStores[...] = ...` directly elsewhere.
    @discardableResult
    private func cacheStore(_ store: GRDBWikiStore, wikiID: WikiID) -> GRDBWikiStore {
        assert(
            store.eventBus != nil,
            "Daemon store must have a WikiEventBus attached — DarwinNotifier will never fire without it")
        openStores[wikiID] = store
        #if os(macOS)
        searchUpgradeRunner.register(wikiID: wikiID, store: store) { [weak self] in
            await self?.configureSearchEmbeddings()
        }
        #endif
        return store
    }

    #if os(macOS)
    private func configureSearchEmbeddings() async {
        #if canImport(WikiFSEngine)
        if profileOwner != nil {
            do {
                if let provider = try await processServices()?.embeddings {
                    await provider.configure()
                }
            } catch {
                DebugLog.store("wikid: embedding provider unavailable: \(error)")
            }
            return
        }
        #endif
        await EmbeddingService.configure()
    }
    #endif

    // MARK: - Search (daemon-owned per-wiki search runtime)

    #if canImport(WikiFSEngine)
    /// One search runtime per wiki. Each runtime is the SOLE writer of its
    /// wiki's Tantivy index directory; released on close/delete/shutdown.
    private var searchRuntimes: [WikiID: DaemonSearchRuntime] = [:]
    /// Singleflight construction. The construction task acquires the Tantivy
    /// index writer, so it MUST be cached here before any await — concurrent
    /// cold callers share one candidate instead of racing two writer
    /// acquisitions (which would fail with the index directory lock busy).
    private var searchRuntimeTasks: [WikiID: Task<DaemonSearchRuntime, Error>] = [:]
    /// Per-wiki retirement barrier: a close/remove in flight. Admission
    /// awaits it and re-resolves afterwards, so a reopened wiki never races
    /// the retiring runtime's writer — one owner across close/reopen.
    private var searchRetirements: [WikiID: Task<Void, Never>] = [:]

    /// Resolve (or build) the per-wiki search runtime. Cold requests dedup
    /// on the cached construction task; every concurrent caller receives the
    /// same runtime.
    func ensureSearchRuntime(wikiID: WikiID) async throws -> DaemonSearchRuntime {
        // Registry coherence BEFORE the cached-runtime return: a wiki deleted
        // on disk must not keep serving search from its cached runtime.
        try await reconcileForOperation(wikiID)
        // ONE admission block resolves everything: a construction that
        // completes (and vacates the task slot) between two separate checks
        // must surface as the installed runtime, never as a second candidate
        // — two candidates would contend on the index directory lock.
        enum Resolution {
            case runtime(DaemonSearchRuntime)
            case task(Task<DaemonSearchRuntime, Error>)
            case retiring(Task<Void, Never>)
        }
        func admit() -> Resolution {
            queue.sync { () -> Resolution in
                if let retiring = searchRetirements[wikiID] { return .retiring(retiring) }
                if let existing = searchRuntimes[wikiID] { return .runtime(existing) }
                if let cached = searchRuntimeTasks[wikiID] { return .task(cached) }
                // The admission epoch is read inside the block, BEFORE the
                // task can await anything, so an eviction/close that lands
                // during construction fences the install.
                let admissionEpoch = preparationEpochs[wikiID, default: 0]
                let operation = Task<DaemonSearchRuntime, Error> { [weak self] in
                    guard let self else { throw DaemonStoreResolutionError.unavailable(wikiID) }
                    return try await self.constructAndInstallSearchRuntime(
                        wikiID: wikiID,
                        admissionEpoch: admissionEpoch)
                }
                searchRuntimeTasks[wikiID] = operation
                return .task(operation)
            }
        }
        // One bounded retry: a fenced failure (close/evict won the race) is
        // resolved by re-admitting after the fence — the retirement barrier
        // guarantees the previous writer is gone before the fresh
        // construction starts. A second consecutive failure is genuine and
        // surfaces to the caller.
        for attempt in 0..<2 {
            switch admit() {
            case .runtime(let runtime):
                return runtime
            case .retiring(let retirement):
                await retirement.value
            case .task(let operation):
                do {
                    let runtime = try await operation.value
                    // The finished task vacates the singleflight slot; the
                    // identity comparison never removes a newer slot.
                    clearSearchRuntimeTask(wikiID: wikiID, operation: operation)
                    return runtime
                } catch {
                    clearSearchRuntimeTask(wikiID: wikiID, operation: operation)
                    guard attempt == 0, error is DaemonStoreResolutionError else {
                        throw error
                    }
                    // Fenced by a concurrent close/evict — re-admit fresh.
                }
            }
        }
        throw DaemonStoreResolutionError.unavailable(wikiID)
    }

    private func clearSearchRuntimeTask(wikiID: WikiID, operation: Task<DaemonSearchRuntime, Error>) {
        queue.sync {
            if searchRuntimeTasks[wikiID] == operation {
                searchRuntimeTasks[wikiID] = nil
            }
        }
    }

    private func constructAndInstallSearchRuntime(
        wikiID: WikiID,
        admissionEpoch: UInt64
    ) async throws -> DaemonSearchRuntime {
        // Acquires the index directory writer — exactly once per wiki, via
        // the singleflight slot above.
        let candidate = try await makeSearchRuntime(wikiID: wikiID)
        enum InstallOutcome {
            case installed
            case duplicate(DaemonSearchRuntime)
            case rejected
        }
        let outcome: InstallOutcome = queue.sync {
            if let winner = searchRuntimes[wikiID] { return .duplicate(winner) }
            guard preparationEpochs[wikiID, default: 0] == admissionEpoch else { return .rejected }
            switch reconcileRegistry(wikiID) {
            case .deleted, .missing:
                return .rejected
            case .present, .adopted, .unreadable:
                break
            }
            searchRuntimes[wikiID] = candidate
            return .installed
        }
        switch outcome {
        case .installed:
            return candidate
        case .duplicate(let winner):
            // The loser's writer is released immediately; the winner serves.
            await candidate.shutdown()
            return winner
        case .rejected:
            await candidate.shutdown()
            throw DaemonStoreResolutionError.unavailable(wikiID)
        }
    }

    private func makeSearchRuntime(wikiID: WikiID) async throws -> DaemonSearchRuntime {
        if profileOwner != nil {
            // Production: the coherence gate + store admission ride the
            // profile preparation (unchanged). The identity + content source
            // are built DIRECTLY from the admitted store below — the
            // composition-supplied search factory left with the app's local
            // Tantivy assembly (P5); the index-directory layout is unchanged
            // (`SearchRuntimeIdentity` resolves the same
            // `search-index/<wikiID>` path the factory's config used to
            // carry: the daemon container directory).
            try await prepareAndResolveWikiServices(wikiID: wikiID)
        }
        let store = try resolvePreparedStore(wikiID: wikiID)
        return try DaemonSearchRuntime(
            wikiID: wikiID,
            indexDirectory: SearchRuntimeIdentity(
                wikiID: wikiID,
                containerDirectory: containerDirectory).indexDirectory,
            contentSource: StoreBackedTantivyContentSource(store: store),
            tokenReader: Self.storeTokenReader(store),
            baselineReader: Self.storeBaselineReader(store),
            baselineWriter: Self.storeBaselineWriter(store))
    }

    /// Change-token reader over the admitted store. The store is
    /// method-atomic (`@unchecked Sendable`); the strong capture is bounded
    /// by the runtime's own lifetime — every release path drops both.
    private static func storeTokenReader(
        _ store: GRDBWikiStore
    ) -> @Sendable () async throws -> String {
        { [store] in
            try store.changeToken().rawString
        }
    }

    /// Baseline persistence in `wiki_metadata` — the NO-EMIT seam: writes
    /// there emit no bus event and the table is outside the change token's
    /// folds, so persisting the baseline never perturbs the token itself.
    private static func storeBaselineReader(
        _ store: GRDBWikiStore
    ) -> @Sendable () async throws -> String? {
        { [store] in
            try store.getMetadata(DaemonSearchRuntime.baselineMetadataKey)
        }
    }

    private static func storeBaselineWriter(
        _ store: GRDBWikiStore
    ) -> @Sendable (String) async throws -> Void {
        { [store] value in
            try store.setMetadata(DaemonSearchRuntime.baselineMetadataKey, value: value)
        }
    }

    /// The unified search/autocomplete RPC handler. Decodes the versioned
    /// request, resolves the per-wiki runtime, and ALWAYS answers with a
    /// JSON `SearchRPCReply` (failures carry its `error`).
    func searchData(request data: Data) async -> Data {
        let request: SearchRPCRequest
        do {
            request = try SearchRPCWire.decode(data)
        } catch let error as SearchRPCError {
            return encodeSearchReply(.failure(error.code, error.message))
        } catch {
            return encodeSearchReply(.failure(.invalidRequest, String(describing: error)))
        }
        let wikiID = WikiID(rawValue: request.wikiID)
        do {
            let runtime = try await ensureSearchRuntime(wikiID: wikiID)
            let hits: [SearchRPCHit]
            switch request.operation {
            case .search(let query, let rawKinds, let limit):
                let kinds = try DaemonSearchWireMapping.kinds(rawKinds)
                let results = try await runtime.search(
                    query: query,
                    kinds: kinds,
                    limit: max(0, limit))
                hits = DaemonSearchWireMapping.hits(results)
            case .autocomplete(let partial, let rawKinds, let rawDistance, let limit):
                let kinds = try DaemonSearchWireMapping.kinds(rawKinds)
                let results = try await runtime.autocomplete(
                    partial: partial,
                    kinds: kinds,
                    distance: UInt8(clamping: rawDistance),
                    limit: max(0, limit))
                hits = DaemonSearchWireMapping.hits(results)
            }
            return encodeSearchReply(.success(hits))
        } catch let error as DaemonSearchRequestError {
            return encodeSearchReply(.failure(.invalidRequest, error.debugDescription))
        } catch {
            DebugLog.store("wikid: search failed for wiki \(request.wikiID): \(error)")
            return encodeSearchReply(
                .failure(Self.searchErrorCode(for: error), String(describing: error)))
        }
    }

    private static func searchErrorCode(for error: Error) -> SearchRPCErrorCode {
        if error is DaemonSearchLifecycleError { return .unavailable }
        switch error {
        case DaemonStoreResolutionError.notPrepared,
             DaemonStoreResolutionError.unavailable,
             DaemonStoreResolutionError.registryUnreadable:
            return .unavailable
        default:
            return .operationFailed
        }
    }

    private func encodeSearchReply(_ reply: SearchRPCReply) -> Data {
        do {
            return try SearchRPCWire.encode(reply)
        } catch {
            DebugLog.store("wikid: search reply encoding failed: \(error)")
            return Data()
        }
    }

    /// Test/diagnostic seam: the live per-wiki runtime, if any. Lets tests
    /// assert single-owner behavior through object identity.
    func activeSearchRuntimeForTesting(wikiID: WikiID) -> DaemonSearchRuntime? {
        queue.sync { searchRuntimes[wikiID] }
    }
    #endif

    // MARK: - Event sink management (Phase 0)

    /// Register an event-sink proxy for a connection. The daemon holds it strongly
    /// to ensure the proxy's lifetime. Returns a unique ID that the caller
    /// must use to unregister the sink when the connection is invalidated.
    #if os(macOS)
    @discardableResult
    func registerEventSink(_ sink: WikiDaemonEventSink) -> UUID {
        let registration = RegisteredEventSink(sink: sink)
        let total = queue.sync { () -> Int in
            eventSinks.append(registration)
            // The coordinator buffers this sink's events until its
            // acknowledged `sinkHandshake` completes (Phase 2c).
            storeEvents.sinkRegistered(registration.id)
            return eventSinks.count
        }
        DebugLog.store("wikid: event sink registered, total=\(total)")
        return registration.id
    }

    /// Unregister an event-sink proxy by its registration ID. Called when
    /// the XPC connection is invalidated.
    func unregisterEventSink(id: UUID) {
        let total = queue.sync { () -> Int in
            eventSinks.removeAll { $0.id == id }
            storeEvents.sinkUnregistered(id)
            return eventSinks.count
        }
        DebugLog.store("wikid: event sink unregistered, remaining=\(total)")
    }

    /// All currently-registered event-sink proxies. Used by the workload
    /// host's completion-polling pattern (registration readiness).
    var registeredEventSinks: [WikiDaemonEventSink] {
        queue.sync { eventSinks.map(\.sink) }
    }

    /// All currently-registered event-sink proxies with their registration
    /// ids. The store-event coordinator paths decide per-id delivery
    /// (handshake phase), so they need the id paired with the proxy.
    func eventSinkProxies() -> [(id: UUID, sink: WikiDaemonEventSink)] {
        queue.sync { eventSinks.map { (id: $0.id, sink: $0.sink) } }
    }

    // MARK: - gRPC workload endpoint (plans/app-daemon-wire-contract.md)

    #if canImport(WikiDaemonGRPC)
    /// Install the gRPC admission coordinator (the host owns the listener
    /// lifecycle). Written once at boot, before any client connects.
    func installGRPCAdmissionCoordinator(_ coordinator: DaemonGRPCAdmissionCoordinator) {
        queue.sync { grpcCoordinator = coordinator }
    }

    /// The XPC admission reply for one connection (JSON
    /// `DaemonGRPCAdmissionReply`). Answers the versioned
    /// `endpointAvailable == false` reply when no coordinator is installed.
    /// `connectionIsLive` runs at mint time (see the coordinator). The
    /// bootstrap credential rides only in this reply — never logged.
    func grpcAdmissionData(
        connectionID: String, connectionIsLive: @escaping @Sendable () -> Bool
    ) async -> Data {
        let coordinator = queue.sync { grpcCoordinator }
        guard let coordinator else {
            return (DebugLog.trying("JSONEncoder.encode", operation: {
                try JSONEncoder().encode(DaemonGRPCAdmissionReply.unavailable())
            })) ?? Data()
        }
        return await coordinator.admissionReply(
            connectionID: connectionID, connectionIsLive: connectionIsLive)
    }

    /// XPC invalidation for one connection: revoke its gRPC session
    /// (idempotent). No new gRPC calls are admitted and live streams
    /// terminate before the exporter's staging sweep runs.
    func revokeGRPCSession(connectionID: String) {
        let coordinator = queue.sync { grpcCoordinator }
        coordinator?.revokeSession(connectionID: connectionID)
    }

    /// Terminal gRPC teardown before daemon shutdown: stop accepting,
    /// revoke sessions, close streams, unlink under the guard, release it.
    func stopGRPC() async {
        let coordinator = queue.sync { grpcCoordinator }
        await coordinator?.stop()
    }
    #endif

    // MARK: - Registry events (Phase 3 slice 2)

    /// Deliver one registry-event envelope to every LIVE sink: the daemon's
    /// `wikis.json` mutations answer with a `wikid.registry-event.v1` payload
    /// that the app's registry client answers by re-reading the file (its
    /// read-cache refresh). Delivery rides the store-event coordinator's
    /// live-phase gating (post-handshake sinks); changes landing before a
    /// handshake are reconciled by the client's bootstrap read and the reload
    /// after every lifecycle reply.
    ///
    /// MUST be called OUTSIDE any `queue.sync` block — this helper snapshots
    /// the sink table on the queue itself, and nesting would deadlock.
    private func deliverRegistryEvent(
        _ kind: DaemonRegistryEventKind, wikiID: WikiID, displayName: String?
    ) {
        #if os(macOS)
        let proxies = eventSinkProxies()
        _ = storeEvents.deliverRegistryEvent(
            DaemonRegistryEvent(
                kind: kind, wikiID: wikiID.rawValue, displayName: displayName),
            proxies: proxies)
        // Same event, second transport: the gRPC hub (plans/app-daemon-wire-
        // contract.md). Self-validating family — no watermark, no replay.
        #if canImport(WikiDaemonGRPC)
        let hub = queue.sync { grpcCoordinator?.hub }
        hub?.publish(
            kind: kind, wikiIDRawValue: wikiID.rawValue, displayName: displayName)
        #endif
        #endif
    }

    // MARK: - Search-upgrade progress (P5.2)

    /// Deliver one search-upgrade progress envelope to every LIVE sink (the
    /// daemon-side embedding backfill's progress surface — see
    /// ``DaemonSearchUpgradeRunner``). Delivery-only: no watermark, no
    /// replay ring; the terminal event resolves the client's sheet state.
    ///
    /// MUST be called OUTSIDE any `queue.sync` block (same reason as
    /// ``deliverRegistryEvent``).
    func deliverSearchUpgradeEvent(_ event: DaemonSearchUpgradeEvent) {
        #if os(macOS)
        let proxies = eventSinkProxies()
        _ = storeEvents.deliverSearchUpgradeEvent(event, proxies: proxies)
        #endif
    }

    // MARK: - Store event contract (Phase 2c)

    /// Serve the daemon-scoped `sinkHandshake` (plan 2c): one watermark per
    /// PREPARED wiki `{wikiID, changeToken, lastSequence}` plus this
    /// daemon's epoch, then complete the requesting sink's handshake —
    /// replay its bounded pre-handshake ring (`sequence > lastSequence`) and
    /// flip it live.
    ///
    /// `sinkRegistrationID` is the event-sink registration id of the XPC
    /// connection that issued the handshake (threaded from the exporter);
    /// `nil` means no sink correlation (the domain-socket path has no
    /// reverse-push channel yet) — the watermarks are still answered, but
    /// nothing flips and nothing replays.
    ///
    /// The handshake NEVER resolves a store: the token fold is a cheap
    /// bounded read over the already-prepared stores, snapshot under the
    /// daemon queue and executed outside it.
    func grpcSinkHandshake() throws -> DaemonSinkHandshakeReply {
        let prepared = queue.sync { openStores.sorted { $0.key.rawValue < $1.key.rawValue } }
        let watermarks = try prepared.map { wikiID, store in
            // Read the cursor first so a concurrent write is eligible for replay.
            let cursor = storeEvents.startCursor(wikiID: wikiID)
            return DaemonSinkHandshakeWatermark(
                wikiID: wikiID.rawValue, changeToken: try store.changeToken().rawString,
                lastSequence: cursor.sequence)
        }
        return DaemonSinkHandshakeReply(daemonEpoch: daemonEpoch, perWiki: watermarks)
    }

    func sinkHandshake(sinkRegistrationID: UUID?) -> DaemonSinkHandshakeReply {
        let prepared: [(wikiID: String, store: GRDBWikiStore)] = queue.sync {
            openStores
                .sorted { $0.key.rawValue < $1.key.rawValue }
                .map { ($0.key.rawValue, $0.value) }
        }
        var tokens: [String: String] = [:]
        var preparedIDs: [String] = []
        for entry in prepared {
            preparedIDs.append(entry.wikiID)
            do {
                tokens[entry.wikiID] = try entry.store.changeToken().rawString
            } catch {
                DebugLog.store(
                    "wikid: sink handshake token read failed for "
                        + "\(entry.wikiID): \(error)")
                tokens[entry.wikiID] = Self.errorTokenSentinel
            }
        }
        let handshake = storeEvents.completeHandshake(
            sinkID: sinkRegistrationID,
            preparedWikiIDs: preparedIDs,
            proxies: eventSinkProxies())
        // The reply reports the PRE-FLUSH watermark (the delivery counter at
        // handshake time): replayed ring entries carry sequence > this
        // value, so the client's "drop sequence <= watermark" rule accepts
        // exactly the replay and nothing else.
        let perWiki = preparedIDs.map { wikiID in
            DaemonSinkHandshakeWatermark(
                wikiID: wikiID,
                changeToken: tokens[wikiID] ?? Self.errorTokenSentinel,
                lastSequence: handshake[wikiID] ?? 0)
        }
        return DaemonSinkHandshakeReply(
            daemonEpoch: daemonEpoch, perWiki: perWiki)
    }
    #endif

    // MARK: - Workload host (Phase 0 — scaffold)

    /// The `queue.sqlite` URL inside the container directory.
    private var queueDatabaseURL: URL {
        containerDirectory.appendingPathComponent("queue.sqlite", isDirectory: false)
    }

    #if canImport(WikiFSEngine)
    func performQueueOperation<Value: Sendable>(
        _ operation: @escaping @Sendable (QueueEngine) async throws -> Value
    ) async throws -> DaemonQueueOperationResult<Value> {
        try await daemonQueueHost.perform(operation)
    }

    func relinquishQueue(
        expectedEpoch: QueueOwnershipEpoch
    ) async throws -> QueueRelinquishmentSuccess {
        try await daemonQueueHost.relinquish(expectedEpoch: expectedEpoch)
    }

    func queueHostStatus() async -> (
        epoch: QueueOwnershipEpoch,
        hostState: QueueDaemonHostState
    ) {
        await daemonQueueHost.status()
    }

    private func buildQueueResources() async throws -> DaemonQueueResources {
        let runtime = try await runtimeServices()
        let extractionServices = runtime.extraction

        let storeResolver: @Sendable (WikiID) -> GRDBWikiStore? = { [weak self] wikiID in
            self?.preparedStoreIfAvailable(wikiID: wikiID)
        }
        let queueStore = try QueueStore(databaseURL: queueDatabaseURL)
        let extractionProvider = DaemonQueueExtractionProvider(
            extractionServices: extractionServices,
            storeResolver: storeResolver,
            openStore: { [weak self] wikiID in
                guard let self else { return false }
                _ = await self.openStore(wikiID: wikiID)
                return self.preparedStoreIfAvailable(wikiID: wikiID) != nil
            },
            queueStore: queueStore,
            // Follow-on format routes enqueue through the engine so their
            // dispatch scan runs immediately (no wait for an unrelated
            // engine event to notice the bare store row). The request's
            // dedupe key rides the XPC payload unchanged, so a repeat insert
            // converges on one row.
            engineEnqueue: { [weak self] request in
                guard let self else {
                    // The daemon went away mid-follow-on; surface it as the
                    // cancellation it effectively is.
                    throw CancellationError()
                }
                return try await self.performQueueOperation { engine in
                    try await engine.enqueue(request)
                }.value
            },
            // P4 gate: test-only invocation recording (nil in production).
            recordWorkloadInvocation: self.testWorkloadInvocationHook)
        let dir = containerDirectory
        let ingestionProvider = DaemonQueueIngestionProvider(
            containerDirectory: dir,
            storeResolver: storeResolver,
            launcherFactoryResolver: { [weak self] wikiID in
                guard let self else {
                    throw DaemonStoreResolutionError.unavailable(wikiID)
                }
                // §5: every launcher the daemon hosts carries the scoped-run
                // lease manager, so ingestion runs register + revoke through
                // the in-process broker.
                let baseFactory = try await self.prepareAndResolveWikiServices(wikiID: wikiID).launcherFactory
                return self.scopedRunConfiguredFactory(baseFactory)
            },
            queueStore: queueStore,
            resolveSelectedProvider: {
                AgentProvidersConfig.loadOrSeed(from: dir).selectedProvider()
            },
            resolveProviderConfig: {
                AgentProvidersConfig.loadOrSeed(from: dir)
            },
            providerServices: runtime.provider)

        let outputChannel = QueueWorkerOutputChannel(store: queueStore)
        let extractionFactory = QueueExtractionWorkerFactory(
            provider: extractionProvider,
            emitProgress: { [outputChannel] id, line in
                outputChannel.emitProgress(itemID: id, line: line)
            })
        let ingestionFactory = QueueIngestionWorkerFactory(
            provider: ingestionProvider,
            emitProgress: { [outputChannel] id, line in
                outputChannel.emitProgress(itemID: id, line: line)
            },
            emitTranscript: { [outputChannel] id, event in
                outputChannel.emitTranscript(attemptID: id, event: event)
            },
            emitUsage: { [outputChannel] id, usage in
                outputChannel.emitUsage(itemID: id, usage: usage)
            },
            emitLiveUsage: { [outputChannel] id, usage in
                outputChannel.emitLiveUsage(itemID: id, usage: usage)
            },
            emitLogPaths: { [outputChannel] id, logURL, debugURL in
                outputChannel.emitRunPaths(itemID: id, logURL: logURL, debugURL: debugURL)
            },
            emitPendingPermission: { [outputChannel] id, permission in
                outputChannel.emitPendingPermission(itemID: id, permission: permission)
            })
        let workerFactory = CompositeWorkerFactory(factories: [
            .extraction: extractionFactory,
            .ingestion: ingestionFactory,
        ])
        // Real limits: configured AgentProvidersConfig.maxConcurrent must
        // actually reach the engine's ingestion admission (see
        // QueueEngineConfig.daemonConfig(agents:) for the mapping and its
        // tests); extraction stays at the named defaults.
        let engineConfig = QueueEngineConfig.daemonConfig(
            agents: AgentProvidersConfig.loadOrSeed(from: containerDirectory))
        let engine: QueueEngine
        if let tools = runtime.tools {
            engine = QueueEngine(
                store: queueStore,
                config: engineConfig,
                workerFactory: workerFactory,
                workerExecutor: CordisQueueWorkerExecutor(runtime: tools),
                outputChannel: outputChannel)
        } else {
            // The synchronous daemon initializer is test/compatibility-only.
            engine = QueueEngine(
                store: queueStore,
                config: engineConfig,
                workerFactory: workerFactory,
                outputChannel: outputChannel)
        }
        let forwardingStream = outputChannel.events(onSubscribed: {})
        let forwardingTask = Task { [weak self] in
            for await event in forwardingStream {
                self?.pushQueueEvent(event)
            }
        }
        await engine.start()
        return DaemonQueueResources(
            engine: engine,
            store: queueStore,
            forwardingTask: forwardingTask)
    }

    // MARK: - Chat host (Phase C)

    #if canImport(WikiFSEngine)
    /// One chat host per prepared wiki. Each host owns one launcher pair for its
    /// session lifetime; no host can route work into another wiki's store.
    private var chatHosts: [WikiID: DaemonChatHost] = [:]

    func distinctLauncherPairIdentitiesForTesting(
        wikiID: WikiID
    ) async throws -> (
        firstGate: ObjectIdentifier,
        firstLauncher: ObjectIdentifier,
        secondGate: ObjectIdentifier,
        secondLauncher: ObjectIdentifier
    ) {
        let services = try await prepareAndResolveWikiServices(wikiID: wikiID)
        return await MainActor.run {
            let first = services.launcherFactory(wikiID: wikiID)
            let second = services.launcherFactory(wikiID: wikiID)
            return (
                ObjectIdentifier(first.gate),
                ObjectIdentifier(first.launcher),
                ObjectIdentifier(second.gate),
                ObjectIdentifier(second.launcher)
            )
        }
    }

    func ensureChatHost(wikiID: WikiID) async throws -> DaemonChatHost {
        // Registry coherence BEFORE the cached-host return: without it, a
        // wiki deleted on disk keeps serving chat operations from its cached
        // host until daemon shutdown.
        try await reconcileForOperation(wikiID)
        if let host = queue.sync(execute: { chatHosts[wikiID] }) {
            return host
        }
        if try await chatHostCreationGate.acquire(wikiID: wikiID) {
            do {
                try await createChatHost(wikiID: wikiID)
                await chatHostCreationGate.finish(wikiID: wikiID, result: .success(()))
            } catch {
                await chatHostCreationGate.finish(wikiID: wikiID, result: .failure(error))
                throw error
            }
        }
        guard let host = queue.sync(execute: { chatHosts[wikiID] }) else {
            throw DaemonStoreResolutionError.unavailable(wikiID)
        }
        return host
    }

    private func createChatHost(wikiID: WikiID) async throws {
        if queue.sync(execute: { chatHosts[wikiID] != nil }) {
            return
        }

        let services = try await prepareAndResolveWikiServices(wikiID: wikiID)
        let runtime = try await runtimeServices()
        let launcherPair = await MainActor.run {
            // §5: the chat host's launcher carries the scoped-run lease
            // manager.
            let pair = services.launcherFactory(wikiID: wikiID)
            pair.launcher.scopedRunLeaseManager = scopedRunManager()
            return pair
        }
        let storeResolver: @Sendable (WikiID) -> GRDBWikiStore? = { [weak self] requestedWikiID in
            guard requestedWikiID == wikiID else { return nil }
            return self?.preparedStoreIfAvailable(wikiID: requestedWikiID)
        }

        let host = await MainActor.run {
            DaemonChatHost(
                containerDirectory: containerDirectory,
                launcherPair: launcherPair,
                storeResolver: storeResolver,
                pushEvent: { [weak self] envelope in
                    self?.pushChatEnvelope(envelope)
                },
                diagnosticTrace: daemonChatDiagnostics,
                providerServices: runtime.provider,
                makeLauncher: { [weak self] in
                    // §5: replacement launchers carry the lease manager too.
                    let base = services.launcherFactory(wikiID: wikiID).launcher
                    if let manager = self?.scopedRunManager() {
                        base.scopedRunLeaseManager = manager
                    }
                    return base
                })
        }
        try Task.checkCancellation()

        // Fence the admission epoch captured at service admission (the value
        // `publishPreparedServices` verified): any eviction that ran while the
        // host constructed bumps it and must reject this install.
        let admissionEpoch = queue.sync { preparationEpochs[wikiID, default: 0] }
        // Narrow test seam: the window between service publish and host
        // install is where an app-side delete can land. Nil in production.
        if let testPreInstallHook {
            await testPreInstallHook(wikiID)
        }

        enum InstallOutcome {
            case installed
            case duplicate
            case rejected
        }
        let outcome = queue.sync { () -> InstallOutcome in
            if chatHosts[wikiID] != nil { return .duplicate }
            guard preparationEpochs[wikiID, default: 0] == admissionEpoch else {
                return .rejected
            }
            switch reconcileRegistry(wikiID) {
            case .deleted, .missing:
                return .rejected
            case .present, .adopted, .unreadable:
                break
            }
            chatHosts[wikiID] = host
            return .installed
        }
        switch outcome {
        case .installed:
            break
        case .duplicate:
            // Another task won the slot; it owns the installed host.
            await host.shutdown()
        case .rejected:
            // The wiki was deleted (or its admission fenced out) while the
            // host constructed. Shut the new host down and run the full
            // gate-free eviction — safe under the creation gate this path
            // runs within.
            await host.shutdown()
            await evictDeletedWiki(wikiID)
            throw DaemonStoreResolutionError.unavailable(wikiID)
        }
    }
    #endif

    /// Start a chat. Returns JSON `ChatStartReply`. Async because the chat
    /// host constructs an `AgentLauncher` on the main actor.
    func startChatData(request: Data) async -> Data {
        #if canImport(WikiFSEngine)
        do {
            let req = try JSONDecoder().decode(ChatStartRequest.self, from: request)
            try await prepareWiki(req.wikiID)
            let host = try await ensureChatHost(wikiID: req.wikiID)
            let chatID = try await host.startChat(
                wikiID: req.wikiID, firstMessage: req.firstMessage,
                providerId: req.providerId,
                modelId: req.modelId,
                configuredThinkingOptionID: req.configuredThinkingOptionID)
            let reply = ChatStartReply(chatID: chatID, error: nil)
            return (DebugLog.trying("JSONEncoder.encode", operation: { try JSONEncoder().encode(reply) })) ?? Data()
        } catch {
            let reply = ChatStartReply(chatID: nil, error: error.localizedDescription)
            return (DebugLog.trying("JSONEncoder.encode", operation: { try JSONEncoder().encode(reply) })) ?? Data()
        }
        #else
        return Data()
        #endif
    }

    /// Submit one typed chat turn. Returns JSON `ChatSubmitReply`.
    func submitChatTurnData(request: Data) async -> Data {
        #if canImport(WikiFSEngine)
        do {
            let req = try JSONDecoder().decode(ChatSubmitRequest.self, from: request)
            try await prepareWiki(req.wikiID)
            let host = try await ensureChatHost(wikiID: req.wikiID)
            let chatID = try await host.submitTurn(req)
            let reply = ChatSubmitReply(chatID: chatID, error: nil)
            return (DebugLog.trying("JSONEncoder.encode", operation: { try JSONEncoder().encode(reply) })) ?? Data()
        } catch {
            let reply = ChatSubmitReply(chatID: nil, error: error.localizedDescription)
            return (DebugLog.trying("JSONEncoder.encode", operation: { try JSONEncoder().encode(reply) })) ?? Data()
        }
        #else
        return Data()
        #endif
    }

    /// Continue a chat. Returns JSON `ChatErrorReply`.
    func continueChatData(request: Data) async -> Data {
        #if canImport(WikiFSEngine)
        do {
            let req = try JSONDecoder().decode(ChatContinueRequest.self, from: request)
            try await prepareWiki(req.wikiID)
            let host = try await ensureChatHost(wikiID: req.wikiID)
            try await host.continueChat(wikiID: req.wikiID, chatID: req.chatID, message: req.message)
            let reply = ChatErrorReply(error: nil)
            return (DebugLog.trying("JSONEncoder.encode", operation: { try JSONEncoder().encode(reply) })) ?? Data()
        } catch {
            let reply = ChatErrorReply(error: error.localizedDescription)
            return (DebugLog.trying("JSONEncoder.encode", operation: { try JSONEncoder().encode(reply) })) ?? Data()
        }
        #else
        return Data()
        #endif
    }

    /// Send a follow-up turn. Returns JSON `ChatErrorReply`.
    func sendChatMessageData(request: Data) async -> Data {
        #if canImport(WikiFSEngine)
        do {
            let req = try JSONDecoder().decode(ChatMessageRequest.self, from: request)
            let host = try await ensureChatHost(wikiID: req.wikiID)
            try await host.sendChatMessage(chatID: req.chatID, message: req.message)
            let reply = ChatErrorReply(error: nil)
            return (DebugLog.trying("JSONEncoder.encode", operation: { try JSONEncoder().encode(reply) })) ?? Data()
        } catch {
            let reply = ChatErrorReply(error: error.localizedDescription)
            return (DebugLog.trying("JSONEncoder.encode", operation: { try JSONEncoder().encode(reply) })) ?? Data()
        }
        #else
        return Data()
        #endif
    }

    /// Stop a chat in its explicitly named wiki.
    func stopChatData(request: Data) async {
        #if canImport(WikiFSEngine)
        guard let req = DebugLog.trying("decode ChatStopRequest", operation: {
            try JSONDecoder().decode(ChatStopRequest.self, from: request)
        }) else { return }
        if let host = await DebugLog.trying("ensureChatHost", operation: {
            try await ensureChatHost(wikiID: req.wikiID)
        }) {
            await host.stopChat(chatID: req.chatID)
        }
        #endif
    }

    /// Get the authoritative chat sync snapshot. Returns JSON
    /// `ChatSyncSnapshotEnvelope` data.
    func chatSessionStateData(request: Data) async -> Data {
        #if canImport(WikiFSEngine)
        do {
            let req = try JSONDecoder().decode(ChatSessionStateRequest.self, from: request)
            let host = try await ensureChatHost(wikiID: req.wikiID)
            let state = try await host.chatSessionState(chatID: req.chatID)
            return (DebugLog.trying("encode chat sync snapshot envelope", operation: {
                try ChatSyncSnapshotEnvelope(snapshot: state).encodedData()
            })) ?? Data()
        } catch {
            DebugLog.agent("WikiDaemon.chatSessionStateData failed: \(error)")
            return Data()
        }
        #else
        return Data()
        #endif
    }

    /// Validates the version at the daemon's XPC boundary before handing out a
    /// redacted, process-local trace. Invalid requests still receive a typed
    /// version-failure snapshot rather than an ambiguous empty `Data` reply.
    func chatDiagnosticSnapshotData(request: Data) async -> Data {
        do {
            let decoded = try JSONDecoder().decode(ChatDiagnosticSnapshotRequest.self, from: request)
            try decoded.validatingVersion()
            let chat = decoded.chat
            await daemonChatDiagnostics.record(
                stage: .syncAcceptance,
                outcome: .accepted,
                correlation: .init(chat: chat),
                detail: "diagnostic-snapshot-request"
            )
            let snapshot = await daemonChatDiagnostics.snapshot(chat: chat)
            // The caller may successfully copy this artifact but fail before
            // the reset acknowledgement returns. Retire the key now while the
            // ring remains available for that retry.
            await daemonChatDiagnostics.rotateFingerprintKeyPreservingRecords()
            return try JSONEncoder().encode(snapshot)
        } catch {
            DebugLog.agent("WikiDaemon.chatDiagnosticSnapshotData rejected request: \(error)")
            let snapshot = await daemonChatDiagnostics.versionFailureSnapshot()
            do {
                return try JSONEncoder().encode(snapshot)
            } catch {
                DebugLog.agent("WikiDaemon.chatDiagnosticSnapshotData failed to encode version failure: \(error)")
                return Data()
            }
        }
    }

    /// The typed diagnostics export the gRPC GetChatDiagnostics handler
    /// serves: the same record → snapshot → fingerprint-rotation sequence the
    /// XPC boundary runs, plus the fresh export binding the reset
    /// acknowledgement must echo.
    func chatDiagnosticExport(chat: ChatDiagnosticCorrelation.Value?) async
        -> (snapshot: ChatDiagnosticSnapshotEnvelope, processIdentity: String, exportReference: String) {
        await daemonChatDiagnostics.record(
            stage: .syncAcceptance,
            outcome: .accepted,
            correlation: .init(chat: chat),
            detail: "diagnostic-snapshot-request"
        )
        return await daemonChatDiagnostics.exportSnapshot(chat: chat)
    }

    /// The version-failure snapshot for an unsupported request version,
    /// exactly as the legacy XPC boundary answers.
    func chatDiagnosticVersionFailureSnapshot() async -> ChatDiagnosticSnapshotEnvelope {
        await daemonChatDiagnostics.versionFailureSnapshot()
    }

    /// The bound reset the gRPC ResetChatDiagnostics handler serves: drain
    /// the ring only when the acknowledgement echoes the outstanding export.
    func chatDiagnosticResetAcknowledging(
        processIdentity: String,
        exportReference: String
    ) async throws {
        try await daemonChatDiagnostics.resetAcknowledging(
            processIdentity: processIdentity,
            exportReference: exportReference)
    }

    func resetChatDiagnosticsData(request: Data) async -> Data {
        do {
            let decoded = try JSONDecoder().decode(ChatDiagnosticResetRequest.self, from: request)
            try decoded.validatingVersion()
            await daemonChatDiagnostics.resetAfterSuccessfulExport()
            return Data("{\"ok\":true}".utf8)
        } catch {
            DebugLog.agent("WikiDaemon.resetChatDiagnosticsData rejected request: \(error)")
            return Data()
        }
    }

    /// Resolve a chat permission.
    func resolveChatPermissionData(request: Data) async {
        #if canImport(WikiFSEngine)
        if let req = DebugLog.trying("JSONDecoder.decode", operation: {
            try JSONDecoder().decode(ChatPermissionResolveRequest.self, from: request)
        }), let host = await DebugLog.trying("ensureChatHost", operation: {
            try await ensureChatHost(wikiID: req.wikiID)
        }) {
            await host.resolvePermission(
                chatID: req.chatID, optionId: req.optionId, approve: req.approve)
        }
        #endif
    }

    /// Set a chat config option. Returns JSON `ChatErrorReply`.
    func setChatConfigOptionData(request: Data) async -> Data {
        #if canImport(WikiFSEngine)
        do {
            let req = try JSONDecoder().decode(ChatConfigOptionRequest.self, from: request)
            let host = try await ensureChatHost(wikiID: req.wikiID)
            try await host.setChatConfigOption(
                chatID: req.chatID, option: req.option, value: req.value)
            let reply = ChatErrorReply(error: nil)
            return (DebugLog.trying("JSONEncoder.encode", operation: { try JSONEncoder().encode(reply) })) ?? Data()
        } catch {
            let reply = ChatErrorReply(error: error.localizedDescription)
            return (DebugLog.trying("JSONEncoder.encode", operation: { try JSONEncoder().encode(reply) })) ?? Data()
        }
        #else
        return Data()
        #endif
    }
    #else
    /// On Linux (no WikiFSEngine), returns an empty JSON snapshot.
    func queueSnapshotData() async -> Data {
        Data()
    }
    #endif

    // MARK: - Event forwarding

    #if os(macOS)
    /// Encode a `QueueEvent` as a `QueueEventEnvelope`, JSON-encode it to
    /// `Data`, and call `deliverEvent` on all registered event sinks. This is
    /// the sole path by which engine events reach the app over XPC.
    func pushQueueEvent(_ event: QueueEvent) {
        #if canImport(WikiFSEngine)
        guard let envelope = QueueEventEnvelope(from: event) else {
            DebugLog.store("wikid: pushQueueEvent — failed to create envelope")
            return
        }
        let data: Data
        do {
            data = try JSONEncoder().encode(envelope)
        } catch {
            DebugLog.store("wikid: pushQueueEvent — JSON encode failed for kind=\(envelope.kind.rawValue): \(error)")
            return
        }
        let sinks = queue.sync {
            eventSinks.map(\.sink)
        }
        // Same event, second transport: the gRPC hub (plans/app-daemon-wire-
        // contract.md). Publishes regardless of XPC sink presence — a gRPC
        // subscriber (the app's queue stream) must not depend on whether an
        // XPC sink happened to register.
        #if canImport(WikiDaemonGRPC)
        let hub = queue.sync { grpcCoordinator?.hub }
        if let protoEvent = AppDaemonQueueEvent(envelope: envelope) {
            hub?.publish(queueEvent: protoEvent)
        }
        #endif
        // The empty-sinks case is the diagnostic that matters (the #871 symptom:
        // events produced with nowhere to go) — keep it unconditional. The
        // normal success path is high-frequency (one log per event) so it goes
        // through `DebugLog.verbose`, which only emits when the verbose flag is
        // on (#872).
        if sinks.isEmpty {
            DebugLog.store("wikid: pushQueueEvent kind=\(envelope.kind.rawValue) — no sinks registered (drop)")
        } else {
            DebugLog.verbose("wikid: pushQueueEvent kind=\(envelope.kind.rawValue) sinks=\(sinks.count)")
        }
        for sink in sinks {
            sink.deliverEvent(data)
        }
        #endif
    }

    /// Encode a chat `QueueEventEnvelope` to `Data` and call `deliverEvent`
    /// on all registered event sinks. The sole path by which chat events
    /// reach the app over XPC.
    func pushChatEnvelope(_ envelope: QueueEventEnvelope) {
        let data: Data
        do {
            data = try JSONEncoder().encode(envelope)
        } catch {
            DebugLog.store("wikid: pushChatEnvelope — JSON encode failed for kind=\(envelope.kind.rawValue): \(error)")
            return
        }
        let sinks = queue.sync {
            eventSinks.map(\.sink)
        }
        // Same event, second transport: the gRPC hub. Only the versioned
        // `chatSyncUpdate` kind is servable; legacy kinds are dropped after
        // logging (see ``makeChatProtoEvent``).
        #if canImport(WikiDaemonGRPC)
        let hub = queue.sync { grpcCoordinator?.hub }
        if let protoEvent = AppDaemonChatEvent(envelope: envelope) {
            hub?.publish(chatEvent: protoEvent)
        }
        #endif
        // Same split as `pushQueueEvent`: empty-sinks drop is unconditional
        // (signal-worthy — chat events lost), success is verbose-only (#872).
        // `chatID` is included because chat envelopes are per-conversation and
        // correlating a drop to its chat is the whole point of this diagnostic.
        if sinks.isEmpty {
            DebugLog.store("wikid: pushChatEnvelope kind=\(envelope.kind.rawValue) chatID=\(envelope.chatID?.rawValue ?? "nil") — no sinks registered (drop)")
        } else {
            DebugLog.verbose("wikid: pushChatEnvelope kind=\(envelope.kind.rawValue) chatID=\(envelope.chatID?.rawValue ?? "nil") sinks=\(sinks.count)")
        }
        for sink in sinks {
            sink.deliverEvent(data)
        }
    }
    #endif
}

#if os(macOS)
private struct SignedExtractorFixtureRequest: Encodable {
    let version = 1
    let requestID: String
    let mode: String
}

private struct SignedExtractorFixtureFrame: Decodable {
    let version: Int
    let requestID: String
    let kind: String
    let childPID: Int32?
    let success: Bool?
}

private struct SignedExtractorProbeFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private func validateSignedExtractorFrames(_ data: Data, requestID: String) -> Bool {
    let lines = data.split(separator: 0x0A, omittingEmptySubsequences: true)
    guard lines.count == 2 else { return false }
    let progress: SignedExtractorFixtureFrame
    let result: SignedExtractorFixtureFrame
    do {
        progress = try JSONDecoder().decode(SignedExtractorFixtureFrame.self, from: Data(lines[0]))
        result = try JSONDecoder().decode(SignedExtractorFixtureFrame.self, from: Data(lines[1]))
    } catch {
        DebugLog.extraction("signed extractor probe rejected malformed fixture frames: \(error)")
        return false
    }
    return progress.version == 1
        && progress.requestID == requestID
        && progress.kind == "progress"
        && result.version == 1
        && result.requestID == requestID
        && result.kind == "result"
        && result.success == true
}

private func signedExtractorChildPID(
    from stream: AsyncStream<Data>,
    requestID: String,
    timeout: Duration
) async throws -> Int32 {
    try await withThrowingTaskGroup(of: Int32.self) { group in
        group.addTask {
            var buffer = Data()
            for await chunk in stream {
                buffer.append(chunk)
                guard let newline = buffer.firstIndex(of: 0x0A) else { continue }
                let line = Data(buffer[..<newline])
                let frame: SignedExtractorFixtureFrame
                do {
                    frame = try JSONDecoder().decode(SignedExtractorFixtureFrame.self, from: line)
                } catch {
                    throw SignedExtractorProbeFailure("fixture child progress frame is malformed")
                }
                guard frame.version == 1,
                      frame.requestID == requestID,
                      frame.kind == "progress",
                      let childPID = frame.childPID,
                      childPID > 1 else {
                    throw SignedExtractorProbeFailure("fixture child progress frame is invalid")
                }
                return childPID
            }
            throw SignedExtractorProbeFailure("fixture child progress frame is missing")
        }
        group.addTask {
            try await Task.sleep(for: timeout)
            throw SignedExtractorProbeFailure("fixture child progress frame timed out")
        }
        let first = try await group.next()
        group.cancelAll()
        guard let first else {
            throw SignedExtractorProbeFailure("fixture child progress frame is missing")
        }
        return first
    }
}

private func signedExtractorProcessIsGone(_ processID: Int32) async -> Bool {
    guard let positivePID = ProcessSignalSafety.PositivePID(rawValue: processID) else { return true }
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(2))
    while clock.now < deadline {
        if ProcessIdentityObservation.observe(processID: positivePID) == nil { return true }
        do {
            try await Task.sleep(for: .milliseconds(20))
        } catch {
            return false
        }
    }
    return ProcessIdentityObservation.observe(processID: positivePID) == nil
}

private func encodeSignedExtractorProbeReply(
    requestID: String,
    packageResolved: Bool,
    privateDirectory: Bool,
    exchangeSucceeded: Bool,
    groupTerminated: Bool,
    childTerminated: Bool,
    diagnostics: [String]
) -> Data {
    let reply = SignedWikiDExtractorProbeReply(
        requestID: requestID,
        reviewedPackageResolved: packageResolved,
        operationDirectoryIsPrivate: privateDirectory,
        protocolExchangeSucceeded: exchangeSucceeded,
        processGroupTerminated: groupTerminated,
        fixtureChildTerminated: childTerminated,
        diagnostics: diagnostics)
    do {
        return try JSONEncoder().encode(reply)
    } catch {
        DebugLog.extraction("signed extractor probe could not encode its reply: \(error)")
        return Data()
    }
}
#endif
