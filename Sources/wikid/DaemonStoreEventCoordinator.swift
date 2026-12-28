#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiFSCore

// The daemon-side coordinator for the store EVENT CONTRACT. One instance per
// WikiDaemon (created in both inits with the daemon's claimed epoch), it owns
// the per-(epoch, wiki) delivery state that turns the store's local
// `WikiEventBus` emissions into acknowledged, sequence-stamped envelopes:
//
// - Attach: every PREPARED wiki's bus is subscribed exactly once, at the
//   mandatory-bus choke point (`WikiDaemon.wireEventBus` — the same seam the
//   DarwinNotifier bridge rides), so a wiki prepared AFTER a gRPC stream
//   subscribed starts flowing the moment it prepares. Detach mirrors the six
//   `openStores` removal sites (close vs delete — see ``closeWikiDelivery`` /
//   ``forgetWikiDelivery``).
// - Stamp: each emitted `ResourceChangeEvent` batch carries
//   `{epoch, sequence, changeToken, batch}`. `sequence` is the wiki's
//   DELIVERY counter for this epoch — monotonic per wiki, surviving store
//   close/reopen, resetting only when the epoch changes (daemon restart).
//   The changeToken is read by the caller at delivery time (a cheap bounded
//   fold outside any write — never inside the store's `mutate()`).
// - Stream: the gRPC store-event stream (main.swift `storeEvents` producer)
//   walks the bounded per-wiki replay ring through ``startCursor`` /
//   ``nextEvent`` and parks on ``wakeups`` between commits — that cursor walk
//   is the delivery channel since the XPC sink fan-out (the reverse
//   `deliverEvent` channel) was removed with the dead XPC workload surface.
//
// Concurrency: one NSLock guards all state. The bus handler dispatches on the
// main actor; the cursor walk runs on the gRPC stream task.
//
// Sendable invariant: all mutable fields are NSLock-guarded.
// swiftlint:disable:next unchecked_sendable
final class DaemonStoreEventCoordinator: @unchecked Sendable {

    /// The epoch this coordinator stamps envelopes with — the owning
    /// daemon's claimed value. A restarted daemon creates a fresh
    /// coordinator (and epoch), which is what makes a lower restart
    /// sequence unambiguous.
    let epoch: UInt64

    private struct WikiDeliveryState {
        weak var bus: WikiEventBus?
        var subscription: SubscriptionToken?
        /// The per-(epoch, wiki) delivery counter: incremented per stamped
        /// envelope. Starts at 0; the first stamp is sequence 1.
        var stampCounter: UInt64 = 0
        /// Bounded replay ring in sequence order (oldest first).
        var ring: [DaemonStoreEvent] = []
    }

    enum CursorError: Error { case resyncRequired }

    struct Cursor: Sendable {
        let epoch: UInt64
        var sequence: UInt64
    }

    func startCursor(wikiID: WikiID) -> Cursor {
        lock.withLock {
            Cursor(epoch: epoch, sequence: wikis[wikiID.rawValue]?.stampCounter ?? 0)
        }
    }

    func nextEvent(wikiID: WikiID, cursor: inout Cursor) throws -> DaemonStoreEvent? {
        try lock.withLock {
            let state = wikis[wikiID.rawValue]
            guard cursor.epoch == epoch, cursor.sequence <= (state?.stampCounter ?? 0) else {
                throw CursorError.resyncRequired
            }
            guard let state, cursor.sequence < state.stampCounter else { return nil }
            let next = cursor.sequence + 1
            guard let first = state.ring.first, next >= first.sequence else {
                throw CursorError.resyncRequired
            }
            let event = state.ring[Int(next - first.sequence)]
            cursor.sequence = event.sequence
            return event
        }
    }

    private var listeners: [WikiID: [UUID: AsyncStream<Void>.Continuation]] = [:]

    func wakeups(wikiID: WikiID) -> (stream: AsyncStream<Void>, finish: @Sendable () -> Void) {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            self.lock.withLock {
                self.listeners[wikiID]?[id] = nil
                if self.listeners[wikiID]?.isEmpty == true { self.listeners[wikiID] = nil }
            }
        }
        lock.withLock { listeners[wikiID, default: [:]][id] = continuation }
        return (stream, { continuation.finish() })
    }

    private let lock = NSLock()
    private var wikis: [String: WikiDeliveryState] = [:]

    init(epoch: UInt64) {
        self.epoch = epoch
    }

    // MARK: - Bus attach/detach (the WikiDaemon prepare/evict seams)

    /// Record the subscription created for a prepared wiki's bus. Called
    /// from `wireEventBus` (the mandatory-bus choke point) right after the
    /// handler is installed. Re-attach overwrites the previous bus/token
    /// references (one store per wiki at a time) while KEEPING the counters
    /// — sequences survive a close/reopen within one daemon by contract.
    func attach(wikiID: WikiID, bus: WikiEventBus, token: SubscriptionToken) {
        lock.lock()
        defer { lock.unlock() }
        var state = wikis[wikiID.rawValue] ?? WikiDeliveryState()
        state.bus = bus
        state.subscription = token
        wikis[wikiID.rawValue] = state
    }

    /// Close-only detach (client `closeStore`, idle close): stop delivery
    /// and drop the bus/token references, but keep the counters and ring —
    /// a re-prepared wiki continues this epoch's sequence, never a restart.
    func closeWikiDelivery(_ wikiID: WikiID) {
        lock.lock()
        defer { lock.unlock() }
        guard var state = wikis[wikiID.rawValue] else { return }
        if let bus = state.bus, let token = state.subscription {
            bus.unsubscribe(token)
        }
        state.bus = nil
        state.subscription = nil
        wikis[wikiID.rawValue] = state
    }

    /// Deletion detach (wiki removed from the registry + disk): additionally
    /// drop the whole per-wiki state. Wiki ids are ULIDs, so a recreated
    /// wiki is a fresh id with fresh state either way.
    func forgetWikiDelivery(_ wikiID: WikiID) {
        lock.lock()
        defer { lock.unlock() }
        if let state = wikis[wikiID.rawValue] {
            if let bus = state.bus, let token = state.subscription {
                bus.unsubscribe(token)
            }
        }
        wikis[wikiID.rawValue] = nil
    }

    // MARK: - Bus ingest (main actor, from the wireEventBus handler)

    /// Stamp one emitted `ResourceChangeEvent` and retain it in the wiki's
    /// ring, then wake the gRPC store-event streams. The caller read the
    /// change token at delivery time; a failed read passes the sentinel
    /// (``WikiDaemon/errorTokenSentinel``) — the envelope still carries the
    /// event, and the sentinel never matches a cached anchor, so the client
    /// treats it as changed.
    func ingest(
        event: ResourceChangeEvent,
        changeToken: String?
    ) {
        let mirror = DaemonStoreCommandExecutor.mirrorEvent(event)
        lock.lock()
        let key = event.wikiID.rawValue
        var state = wikis[key] ?? WikiDeliveryState()
        state.stampCounter &+= 1
        let envelope = DaemonStoreEventEnvelope(event: DaemonStoreEvent(
            epoch: epoch,
            wikiID: key,
            sequence: state.stampCounter,
            changeToken: changeToken ?? "",
            batch: [mirror]))
        state.ring.append(envelope.event)
        if state.ring.count > DaemonStoreLimits.sinkEventBufferCapacity {
            state.ring.removeFirst(state.ring.count
                - DaemonStoreLimits.sinkEventBufferCapacity)
            DebugLog.store(
                "wikid: store event ring overflow for wiki \(key) — "
                    + "dropped the oldest entry (bounded replay buffer)")
        }
        wikis[key] = state
        let wakeups = listeners[event.wikiID]?.values
        lock.unlock()
        for listener in wakeups ?? [:].values {
            listener.yield(())
        }
    }

    /// Test-support: the ingested stamp counter for one wiki (0 when the
    /// wiki has no delivery state yet). Ingest rides the bus's async
    /// handler tasks, so a commit returning does NOT mean its stamp landed;
    /// tests asserting exact ring contents wait on this counter.
    func ingestedSequenceCount(wikiID: String) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return wikis[wikiID]?.stampCounter ?? 0
    }
}
#endif
