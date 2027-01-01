#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiFSCore

/// Owns the daemon's gRPC surface: the session store, the registry event
/// hub, the service provider, and the Unix-domain-socket listener.
///
/// Wiring (plans/app-daemon-wire-contract.md, first slice):
/// - The listener starts AFTER daemon boot settles; the XPC admission
///   selector answers only after ``waitUntilServing`` succeeded — the
///   endpoint and bootstrap credential go out over XPC only when a client
///   can actually connect.
/// - Admission binds each session to the calling XPC connection's stable id;
///   XPC invalidation revokes that session and terminates its streams
///   (``revokeSession(connectionID:)``), before any staging sweep the
///   exporter already performs.
/// - Teardown order enforced by the listener's ``DaemonGRPCListener/stop``:
///   stop accepting → revoke sessions + close streams + close the hub →
///   unlink under the guard flock → release it.
///
/// If the listener cannot start (path overflow, raced sibling, POSIX
/// failure) the daemon stays up on XPC alone and admission answers the
/// versioned `endpointAvailable == false` reply — visible in the log,
/// never fatal to the rest of the daemon.
// Immutable after init (readiness is a `let` assigned in init); no
// lock is needed for thread safety.
// swiftlint:disable:next unchecked_sendable
final class DaemonGRPCAdmissionCoordinator: @unchecked Sendable {

    let store: DaemonSessionStore
    let hub: DaemonRegistryEventHub
    /// The WatchJobs hub the WikiApi provider serves (nil when the job
    /// ledger failed to open). Shared by both listeners — the socket and the
    /// application-server mount feed the SAME job writes.
    let jobEventHub: WikiApiJobEventHub?
    private let provider: AppDaemonServiceProvider
    private let listener: DaemonGRPCListener
    private let lock = NSLock()
    /// Whether readiness SUCCEEDED (nil while pending). Admission answers
    /// the unavailable reply unless the listener VERIFIED ready — a failed
    /// bind or a readiness timeout is never advertised as a serving
    /// endpoint.
    private var readinessSucceeded: Bool?

    private static let readinessTimeout: Duration = .seconds(10)

    /// Build and START the listener. Throws on guard/ownership failure (a
    /// second live listener must surface here, not vanish into a log).
    /// `wikiAPISourceReads` overrides the WikiApi provider's source seams
    /// (`getSource`, `readContent`); page and registry seams always reuse
    /// the app–daemon read handlers, and the authorization goes through the
    /// ONE shared check (D10) over this coordinator's session store.
    init(
        containerDirectory: URL,
        listWikisHandler: @escaping @Sendable () async throws -> AppDaemonListWikisReply,
        registryMutations: AppDaemonServiceProvider.Handlers? = nil,
        wikiAPISourceReads: ((inout WikiApiServiceProvider.Reads) -> Void)? = nil,
        wikiAPIStoreResolver: (@Sendable (WikiID) -> GRDBWikiStore?)? = nil,
        wikiAPIEnqueueRequest: @escaping @Sendable (
            WikiApiServiceProvider.JobCaller, QueueItemRequest, QueueItemDedupeKey
        ) async throws -> QueueItemID
    ) throws {
        let store = DaemonSessionStore()
        let hub = DaemonRegistryEventHub()
        // The job ledger lives beside the daemon's own queue database (WAL,
        // method-atomic; the daemon opens its own instance later and the
        // two converge). Opening it here lets the WikiApi provider serve
        // the job operations; a failure leaves the reads served and the
        // job ops unwired rather than dead.
        let queueStore: QueueStore?
        do {
            queueStore = try QueueStore(
                databaseURL: containerDirectory.appendingPathComponent(
                    "queue.sqlite", isDirectory: false))
        } catch {
            DebugLog.store(
                "wikid: the WikiApi job ledger store failed to open: \(error)")
            queueStore = nil
        }
        // The WatchJobs hub: served (and `job_watch` advertised) exactly
        // when the job ledger opened and a store resolver is wired — the
        // queue engine's committed state writes feed it through the store's
        // post-commit observer.
        let jobEventHub: WikiApiJobEventHub? = queueStore == nil ? nil : WikiApiJobEventHub()
        let providers = Self.makeProviders(
            store: store, hub: hub, listWikisHandler: listWikisHandler,
            registryMutations: registryMutations, wikiAPISourceReads: wikiAPISourceReads,
            queueStore: queueStore, storeResolver: wikiAPIStoreResolver,
            eventHub: jobEventHub, enqueueRequest: wikiAPIEnqueueRequest)
        let listener = try DaemonGRPCListener(
            containerDirectory: containerDirectory,
            provider: providers.appDaemon,
            wikiAPIProvider: providers.wikiAPI,
            onShutdown: { [hub, store] in
                // Revocation first (no new calls, streams terminated), then
                // the hub (every remaining subscriber ends). The listener
                // unlinks under its guard after this returns.
                store.revokeAll()
                hub.closeAll()
            })
        self.store = store
        self.hub = hub
        self.jobEventHub = jobEventHub
        self.provider = providers.appDaemon
        self.wikiAPIProvider = providers.wikiAPI
        self.listener = listener
        try listener.start()
        readinessTask = Task { [weak self, listener] in
            do {
                try await listener.waitUntilServing(timeout: Self.readinessTimeout)
                self?.lock.withLock { self?.readinessSucceeded = true }
            } catch {
                // A failed bind or readiness timeout keeps admission
                // unavailable — never advertise a dead endpoint.
                DebugLog.store("wikid: gRPC listener failed readiness: \(error)")
                self?.lock.withLock { self?.readinessSucceeded = false }
            }
        }
    }

    let wikiAPIProvider: WikiApiServiceProvider

    static func makeProviders(
        store: DaemonSessionStore, hub: DaemonRegistryEventHub,
        listWikisHandler: @escaping @Sendable () async throws -> AppDaemonListWikisReply,
        registryMutations: AppDaemonServiceProvider.Handlers?,
        wikiAPISourceReads: ((inout WikiApiServiceProvider.Reads) -> Void)?,
        queueStore: QueueStore? = nil,
        storeResolver: (@Sendable (WikiID) -> GRDBWikiStore?)? = nil,
        eventHub: WikiApiJobEventHub? = nil,
        enqueueRequest: @escaping @Sendable (
            WikiApiServiceProvider.JobCaller, QueueItemRequest, QueueItemDedupeKey
        ) async throws -> QueueItemID
    ) -> (appDaemon: AppDaemonServiceProvider, wikiAPI: WikiApiServiceProvider) {
        var handlers = registryMutations ?? AppDaemonServiceProvider.Handlers(listWikis: listWikisHandler)
        handlers.listWikis = listWikisHandler
        let appDaemon = makeProvider(
            store: store, hub: hub, listWikisHandler: listWikisHandler,
            registryMutations: registryMutations)
        let wikiAPI = makeWikiAPIProvider(
            store: store, listWikisHandler: listWikisHandler,
            handlers: handlers, sourceReads: wikiAPISourceReads,
            queueStore: queueStore, storeResolver: storeResolver,
            eventHub: eventHub, enqueueRequest: enqueueRequest)
        return (appDaemon, wikiAPI)
    }

    /// The app–daemon provider alone. `makeProviders` builds both mounts for
    /// the listener; a caller that needs only the app–daemon service (the
    /// hosted gRPC store suites) uses this.
    static func makeProvider(
        store: DaemonSessionStore, hub: DaemonRegistryEventHub,
        listWikisHandler: @escaping @Sendable () async throws -> AppDaemonListWikisReply,
        registryMutations: AppDaemonServiceProvider.Handlers?
    ) -> AppDaemonServiceProvider {
        var handlers = registryMutations ?? AppDaemonServiceProvider.Handlers(listWikis: listWikisHandler)
        handlers.listWikis = listWikisHandler
        return AppDaemonServiceProvider(store: store, hub: hub, handlers: handlers)
    }

    /// The transport-specific authentication mounted IN FRONT of the shared
    /// authorization path (D10, Phase 4). Both shapes feed the same
    /// `WikiApiServiceProvider` dispatch; only the admission decision
    /// differs.
    enum MountAuthentication {
        /// The Unix socket's session bearer; the principal is the local
        /// account that runs the daemon (D9).
        case socketSession
        /// Trusted-proxy admission on the application-server listener; the
        /// principal is the proxy's asserted caller login.
        case trustedProxy(TrustedProxyAuthenticator)
    }

    /// The WikiApi provider mount (D3 + D9 on the socket): the principal is
    /// resolved per request FROM the authenticated session context — the
    /// socket mount yields the local account that runs the daemon
    /// (`NSUserName()`, no display name), the trusted-proxy mount yields the
    /// proxy's asserted login. Authorization goes through the ONE shared
    /// check (D10), and the page/registry seams reuse the same app–daemon
    /// read handlers.
    static func makeWikiAPIProvider(
        store: DaemonSessionStore,
        listWikisHandler: @escaping @Sendable () async throws -> AppDaemonListWikisReply,
        handlers: AppDaemonServiceProvider.Handlers,
        sourceReads: ((inout WikiApiServiceProvider.Reads) -> Void)?,
        queueStore: QueueStore? = nil,
        authentication: MountAuthentication = .socketSession,
        // The per-wiki store resolver and the job event hub: present, the
        // mount serves the conflict operations (through the SAME
        // GRDBWikiStore workspace paths `wikictl workspace resolve` drives)
        // and the WatchJobs stream with the job_watch capability. Both
        // listeners (socket and trusted-proxy) pass the same shapes — the
        // caller context, not the transport, is what differs.
        storeResolver: (@Sendable (WikiID) -> GRDBWikiStore?)? = nil,
        eventHub: WikiApiJobEventHub? = nil,
        // The daemon's OWN queue-engine enqueue (the full QueueItemRequest,
        // ledger-only retryOfJobID included — the wire-shaped enqueueItem
        // handler cannot carry it, and a RetryJob must create its new job
        // with retry_of).
        enqueueRequest: @escaping @Sendable (
            WikiApiServiceProvider.JobCaller, QueueItemRequest, QueueItemDedupeKey
        ) async throws -> QueueItemID
    ) -> WikiApiServiceProvider {
        var reads = WikiApiServiceProvider.Reads(
            listWikis: { _ in try await listWikisHandler() },
            // The default page read serves the app–daemon reply with NO head
            // version id — the Handlers reply shape carries none — so mounts
            // that publish version pins override it via sourceReads with the
            // ONE-dispatch pair (``getPageRead``). nil is the documented
            // absence signal, never a synthesized id.
            getPage: { caller, request in
                WikiApiServiceProvider.PageRead(
                    reply: try await handlers.getPage(caller.daemonScopeContext, request),
                    headVersionID: nil)
            },
            listPages: { caller, request in
                try await handlers.listPages(caller.daemonScopeContext, request) })
        sourceReads?(&reads)
        let callerAuthorizer: WikiApiAuthorizer
        let principal: @Sendable (WikiApiServiceProvider.JobCaller)
            -> WikiApiServiceProvider.Principal
        switch authentication {
        case .socketSession:
            // The admitted caller: the local account login (D9) with the
            // REAL socket connection identifier, resolved from session
            // admission per request (P5).
            callerAuthorizer = WikiApiAuthorizer(store: store)
            principal = { caller in WikiApiServiceProvider.Principal(login: caller.login) }
        case .trustedProxy(let proxy):
            // The admitted caller: the proxy's asserted login (P5).
            callerAuthorizer = WikiApiAuthorizer(authenticatingWith: proxy)
            principal = { caller in WikiApiServiceProvider.Principal(login: caller.login) }
        }
        // One upload session store serves the socket mount (D3: the
        // application-server mount creates its own or shares this one).
        let uploadSessions = WikiApiUploadSessions()
        let jobs: WikiApiServiceProvider.Jobs
        if let queueStore {
            let engine = WikiApiJobOperations.productionEngine(
                handlers: handlers, storeResolver: storeResolver,
                enqueueRequest: enqueueRequest)
            jobs = WikiApiJobOperations.jobs(
                queueStore: queueStore, uploadSessions: uploadSessions,
                engine: engine, eventHub: eventHub)
        } else {
            jobs = .unwired("Jobs")
        }
        return WikiApiServiceProvider(
            authorizer: callerAuthorizer,
            principal: principal,
            reads: reads,
            serverInstanceID: store.daemonInstanceID,
            uploads: .sessions(uploadSessions),
            jobs: jobs)
    }

    private var readinessTask: Task<Void, Never>?

    /// The XPC admission answer for one connection. Never logs
    /// credentials. `connectionIsLive` runs at mint time under the store's
    /// lock (see ``DaemonSessionStore/admissionOffer``) so an XPC
    /// connection that died mid-admission cannot mint an orphan session.
    func admissionReply(
        connectionID: String, connectionIsLive: @escaping @Sendable () -> Bool
    ) async -> Data {
        // Wait out readiness, then require SUCCESS + LIVE state: a
        // listener that never verified serving, has stopped, or whose
        // serving loop died answers the unavailable reply.
        while true {
            let succeeded = lock.withLock { readinessSucceeded }
            if let succeeded {
                if !succeeded || !listener.isServing {
                    return Self.unavailableReply()
                }
                break
            }
            do {
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                return Self.unavailableReply()
            }
        }
        let offer = store.admissionOffer(
            socketPath: listener.socketPath, connectionID: connectionID,
            livenessCheck: connectionIsLive)
        guard let offer else {
            return Self.unavailableReply()
        }
        // Post-mint re-check (shrinks the mint-vs-stop race to the
        // instructions between the store's commit and here): if the
        // listener stopped in that window, revoke the just-minted session
        // rather than handing out a credential for a dead endpoint.
        guard listener.isServing else {
            store.revokeSession(connectionID: connectionID)
            return Self.unavailableReply()
        }
        let reply = DaemonGRPCAdmissionReply(
            endpointAvailable: true,
            socketPath: offer.socketPath,
            bootstrapCredentialHex: offer.bootstrapCredentialHex,
            daemonInstanceID: offer.daemonInstanceID,
            bootstrapValidForSeconds: Double(DaemonSessionStore.bootstrapLifetimeNanoseconds)
                / 1_000_000_000)
        return (DebugLog.trying("JSONEncoder.encode", operation: {
            try JSONEncoder().encode(reply)
        })) ?? Self.unavailableReply()
    }

    private static func unavailableReply() -> Data {
        (DebugLog.trying("JSONEncoder.encode", operation: {
            try JSONEncoder().encode(DaemonGRPCAdmissionReply.unavailable())
        })) ?? Data()
    }

    /// XPC invalidation for one connection: revoke its session (idempotent)
    /// — no new gRPC calls admitted, live streams terminated.
    func revokeSession(connectionID: String) {
        store.revokeSession(connectionID: connectionID)
    }

    /// Terminal teardown before daemon shutdown (see the listener contract).
    func stop() async {
        await listener.stop()
    }
}
#endif
