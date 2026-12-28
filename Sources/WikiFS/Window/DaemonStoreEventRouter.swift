#if os(macOS)
import Foundation
import WikiCtlCore
import WikiDaemonContract
import WikiDaemonGRPC
import WikiFSCore
import WikiFSEngine
import WikiFSTypes

// Phase 3 slice 3 (plans/daemon-only-access.md 3.2 + 2c): the app's
// store-connection event router. Two transports, one demux:
//
// - STORE events ride the gRPC store stream (`LazyGRPCStoreTransport`,
//   which feeds ``deliverEvent``): every open wiki session's
//   `RemoteWikiStore` registers here when the session factory constructs
//   it; each delivered payload is handed to every live store, whose own
//   envelope decode (two-way disjoint grammars) drops what is not a store
//   event. The stores are held WEAKLY: the sessions own them; a closed
//   session's store drops out lazily.
// - REGISTRY events ride the gRPC events stream (families REGISTRY) through
//   ``startRegistryEvents(bootstrap:)``: the consumer loop hops to the main
//   actor and routes through ``DaemonRegistryEventFeed`` into the
//   `WikiRegistryClient` read cache (`reloadFromDisk`). A store payload
//   fails that decode (no-op), and a registry payload fails the stores'
//   decode (no-op) — the dispatch is deterministic in both directions.
//
// The gRPC consumer re-subscribes with a bounded backoff on any stream end
// (revocation, shutdown, overflow RESYNC_REQUIRED) — the gRPC mirror of the
// old XPC interruption re-registration. Registry events are self-validating
// (each one answers with a full cache re-read), so a missed event while the
// stream is down costs one idempotent reload, never a stale registry view.
//
// Sendable: deliveries arrive on transport-internal tasks; the store set and
// the consumer task are NSLock-guarded, each store's `deliverEvent` is
// internally lock-guarded, and the registry leg hops to the main actor (the
// client is `@MainActor`).
// swiftlint:disable:next unchecked_sendable
final class DaemonStoreEventRouter: @unchecked Sendable {
    /// Bounded reconnect backoff for the registry stream.
    private static let registryResubscribeInterval: Duration = .seconds(1)

    /// Weak boxes for the per-wiki session stores (the sessions own them).
    private struct StoreBox {
        weak var store: RemoteWikiStore?
    }

    private let lock = NSLock()
    private var stores: [ObjectIdentifier: StoreBox] = [:]
    private let registry: WikiRegistryClient
    private var registryConsumerTask: Task<Void, Never>?

    init(registryClient: WikiRegistryClient) {
        self.registry = registryClient
    }

    deinit {
        lock.withLock { registryConsumerTask }?.cancel()
    }

    /// Start the REGISTRY-family gRPC consumer. `bootstrap` re-admits a
    /// session on the same XPC connection when the daemon revoked the old
    /// one. Idempotent.
    func startRegistryEvents(
        bootstrap: @escaping @Sendable () async throws -> AppDaemonSessionClient
    ) {
        lock.lock()
        guard registryConsumerTask == nil else {
            lock.unlock()
            return
        }
        registryConsumerTask = Task { [weak self] in
            await self?.consumeRegistryEvents(bootstrap: bootstrap)
        }
        lock.unlock()
    }

    /// The reconnecting registry consume loop. A stream that ends (the
    /// revocation/shutdown sentinel) or fails typed re-subscribes after the
    /// bounded backoff; every delivered frame answers with a full reload.
    private func consumeRegistryEvents(
        bootstrap: @escaping @Sendable () async throws -> AppDaemonSessionClient
    ) async {
        while !Task.isCancelled {
            do {
                let session = try await bootstrap()
                let stream = session.subscribeRegistryEvents()
                for try await event in stream {
                    let registry = self.registry
                    Task { @MainActor in
                        // Registry events are self-validating: every frame
                        // answers with a full cache re-read, so ordering and
                        // duplication cost nothing.
                        DaemonRegistryEventFeed.route(event, into: registry)
                    }
                }
                // Plain end: revocation or daemon shutdown.
                DebugLog.store("DaemonStoreEventRouter: registry stream ended — resubscribing")
            } catch is CancellationError {
                return
            } catch {
                DebugLog.store("DaemonStoreEventRouter: registry stream failed: \(error.localizedDescription)")
            }
            do {
                try await Task.sleep(for: Self.registryResubscribeInterval)
            } catch {
                return // cancelled during the backoff
            }
        }
    }

    /// Called by the session factory when it constructs a wiki's
    /// `RemoteWikiStore`, so this connection's single sink fans every
    /// delivery out to it. Closed sessions drop out lazily on the next
    /// delivery (weak boxes nil out — no explicit unregister hook exists on
    /// the factory seam).
    func register(store: RemoteWikiStore) {
        lock.withLock { stores[ObjectIdentifier(store)] = StoreBox(store: store) }
    }

    func makeStoreFactories(
        grpc: LazyGRPCStoreTransport,
        degraded: (@Sendable () -> Void)? = nil, recovered: (@Sendable () -> Void)? = nil
    ) -> StorePlugin.StoreOpenFactories {
        .remoteStore { context in
            let store = RemoteWikiStore(transport: grpc, wikiID: WikiID(rawValue: context.wikiID))
            store.onTransportDegraded = degraded
            store.onTransportRecovered = recovered
            self.register(store: store)
            return store
        }
    }

    func storeStreamFailed(wikiID: WikiID? = nil, error: any Error) {
        let liveStores = lock.withLock { stores.values.compactMap(\.store) }
        for store in liveStores where wikiID == nil || store.wikiID == wikiID {
            store.invalidateStoreEventStream(error: error)
        }
    }

    func deliverEvent(_ payload: Data) {
        // Store leg: synchronous, thread-safe, decode-miss = no-op per
        // store (each store only consumes its own grammar, and within it,
        // its own wiki + watermarks).
        let liveStores = lock.withLock {
            stores.values.compactMap(\.store)
        }
        for store in liveStores {
            store.deliverEvent(payload)
        }
        // Registry leg: the client is `@MainActor`, so this hops. Registry
        // events are self-validating (each one answers with a full cache
        // re-read), so delivery ordering and duplication cost nothing.
        let registry = self.registry
        Task { @MainActor in
            DaemonRegistryEventFeed.route(payload, into: registry)
        }
    }
}
#endif
