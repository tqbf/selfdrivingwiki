#if os(macOS)
import Foundation
import GRPCCore
import WikiDaemonGRPCContract

/// The in-memory job event log behind `WatchJobs` (contract § Events): a
/// bounded per-wiki ring of change hints with an `(epoch, sequence)` cursor,
/// plus per-stream registrations.
///
/// Registration is keyed by a UNIQUE per-stream identifier (a UUID minted at
/// subscribe time), never by `DaemonSessionStore.SessionContext.credentialHex`
/// — a proxy-admitted call reuses that context with a CONSTANT
/// `credentialHex` (`TrustedProxyAuthenticator`), so a key on that field
/// would make every proxy caller's streams collide. Each stream carries the
/// caller login it was opened for; two callers' streams on the same wiki are
/// two independent registrations that each receive every event.
///
/// Bounded by construction: the log retains at most ``capacity`` events per
/// wiki (oldest trimmed first), and each stream's pending signal is a
/// single coalesced tick (`.bufferingNewest(1)`). A stream whose cursor
/// falls behind the retained window is BEHIND RETENTION: its next read
/// fails `REASON_RESYNC_REQUIRED` (the contract's irrecoverable gap — the
/// client repeats the ListJobs → subscribe sequence). The log never grows
/// unbounded, and a stream registration that stops draining cannot enlarge
/// anything: ticks collapse to one.
///
/// The epoch starts at a per-instance random value, so a cursor minted by a
/// previous daemon process can never accidentally validate against the new
/// (empty) log — the client resyncs, as the contract requires for an epoch
/// change.
    // The invariant that makes `@unchecked Sendable` safe: `logs` and
    // `streams` are accessed only under `lock`, and `epoch` is a `let`
    // minted once per process.
    // swiftlint:disable:next unchecked_sendable
    public final class WikiApiJobEventHub: @unchecked Sendable {

    /// One change hint: the position it occupies, the job it names, and the
    /// job revision the server has on record (the hint carries no state).
    public struct Event: Sendable, Equatable {
        public let sequence: UInt64
        public let jobID: String
        public let revision: UInt64
    }

    /// A cursor position in one wiki's log.
    public struct Position: Sendable, Equatable {
        public let epoch: UInt64
        public let sequence: UInt64
    }

    /// The retained event window per wiki. Sized so a polling-free client
    /// that briefly stalls still resumes; beyond it, resync is the only
    /// honest answer.
    public static let capacity = 4096

    private struct WikiLog {
        var events: [Event] = []
        var nextSequence: UInt64 = 1
    }

    /// One registered stream: who it belongs to, which wiki it watches, and
    /// the coalesced tick channel its reader loop awaits.
    // The invariant that makes `@unchecked Sendable` safe: `isClosed` is
    // only touched under `closeLock`, and every other field is a `let`.
    // swiftlint:disable:next unchecked_sendable
    public final class WatchStream: @unchecked Sendable {
        /// The unique per-stream registration key (never a session
        /// credential — see the class comment).
        public let id = UUID()
        /// The authenticated caller this stream was opened for.
        public let callerLogin: String
        public let wikiID: String
        /// Coalesced wake-up signal: one tick per burst, whatever the burst
        /// size. The log position — not the tick count — is the delivery
        /// truth.
        fileprivate let ticks: AsyncStream<Void>.Continuation?
        /// Guards `isClosed`: set when the stream's reader has consumed its
        /// registration and the RPC is over; appends after this skip the
        /// tick (yielding into a finished stream is a crash).
        private let closeLock = NSLock()
        fileprivate var isClosed = false

        fileprivate init(callerLogin: String, wikiID: String, ticks: AsyncStream<Void>.Continuation?) {
            self.callerLogin = callerLogin
            self.wikiID = wikiID
            self.ticks = ticks
        }

        /// End the tick channel; the reader loop's `for await` returns.
        fileprivate func finish() {
            closeLock.lock()
            let alreadyClosed = isClosed
            isClosed = true
            closeLock.unlock()
            if !alreadyClosed {
                ticks?.finish()
            }
        }
    }

    private let lock = NSLock()
    /// One random value per process: the log's epoch. It never changes
    /// while this instance lives; a fresh daemon process mints a new one,
    /// so a stale cursor fails the epoch check (the contract's resync rule).
    private let epoch: UInt64
    private var logs: [String: WikiLog] = [:]
    private var streams: [String: [UUID: WatchStream]] = [:]

    public init() {
        // A fresh process means a fresh (empty) log; a random epoch makes
        // any cursor from a previous process fail the epoch check instead
        // of silently validating against a rewritten log.
        self.epoch = UInt64.random(in: 1 ... UInt64.max)
    }

    // MARK: - Appends (fed by the QueueStore's post-commit observer)

    /// Append one change hint for a job and wake every registered watcher
    /// of that wiki. Called after the state write committed.
    public func append(wikiID: String, jobID: String, revision: UInt64) {
        var wake: [WatchStream] = []
        lock.withLock {
            var log = logs[wikiID] ?? WikiLog()
            let event = Event(sequence: log.nextSequence, jobID: jobID, revision: revision)
            log.nextSequence += 1
            log.events.append(event)
            if log.events.count > Self.capacity {
                log.events.removeFirst(log.events.count - Self.capacity)
            }
            logs[wikiID] = log
            wake = (streams[wikiID]?.values.map { $0 }) ?? []
        }
        for stream in wake {
            stream.ticks?.yield(())
        }
    }

    // MARK: - Cursor positions

    /// The log position taken immediately before a listing reads its first
    /// page (the `snapshot_cursor` of `ListJobsReply`, present when the
    /// server advertises `job_watch`).
    public func currentPosition(wikiID: String) -> Position {
        lock.withLock {
            Position(epoch: epoch, sequence: (logs[wikiID]?.nextSequence ?? 1) - 1)
        }
    }

    // MARK: - Stream lifecycle

    /// Validate a resume cursor and open a stream ATOMICALLY with the replay
    /// snapshot: under one lock, the cursor is checked, the replay events
    /// are read, and the registration lands — so no event can fall between
    /// the replay and the live tail. The returned `startSequence` is the
    /// position captured AT REGISTRATION: the stream's reader must seed its
    /// cursor from it, never from a second position read (which could land
    /// after an event that arrived in between and drop it — a gap-free
    /// violation).
    ///
    /// An absent cursor starts at the end of the log (no replay). A cursor
    /// whose epoch differs (log dropped or rewritten — restart, or a
    /// different server instance) or whose sequence is older than the
    /// retained window (client too far behind) fails `REASON_RESYNC_REQUIRED`:
    /// the contract's typed irrecoverable-gap answer, and the client repeats
    /// the ListJobs → subscribe sequence.
    ///
    /// `postRegistrationHook` is a TEST SEAM: invoked after the registration
    /// lands and the lock is released, before the provider's next statement.
    /// A test that publishes an event through it reproduces the exact
    /// interleaving the gap-free guarantee forbids losing — an append inside
    /// the provider's post-open window, before any event is consumed. Set
    /// during test setup, before any stream opens; read under the hub lock.
    private var postRegistrationHookStorage: (@Sendable () -> Void)?

    /// Set the test seam (see the property docs above).
    public func setPostRegistrationHook(_ hook: (@Sendable () -> Void)?) {
        lock.withLock { postRegistrationHookStorage = hook }
    }

    private func takePostRegistrationHook() -> (@Sendable () -> Void)? {
        lock.withLock { postRegistrationHookStorage }
    }

    /// TEST SEAM for the listing's snapshot window: the reader a ListJobs
    /// listing invokes AFTER its snapshot position is taken and BEFORE its
    /// first page is read. A test that appends an event through it
    /// reproduces the exact interleaving contract § Events forbids losing —
    /// a change landing between the `snapshot_cursor` and the first page,
    /// which the watch from that cursor must still deliver. Set during test
    /// setup, before the listing; read under the hub lock.
    private var listSnapshotHookStorage: (@Sendable () -> Void)?

    /// Set the listing-snapshot test seam (see the property docs above).
    public func setListSnapshotHook(_ hook: (@Sendable () -> Void)?) {
        lock.withLock { listSnapshotHookStorage = hook }
    }

    /// Run the listing-snapshot test seam if one is set (see the property
    /// docs above). Production listings run with no hook set: a no-op.
    public func runListSnapshotHook() {
        let hook = lock.withLock { listSnapshotHookStorage }
        hook?()
    }

    /// TEST SEAM for a stream that delivers and then fails (contract §
    /// Events: "a stream delivers one message, then fails"): when armed for
    /// a wiki, the FIRST `eventsAfter` read that returns events delivers
    /// them normally, and the stream's NEXT read reports `beyondRetention`
    /// — the irrecoverable gap the provider answers with the typed
    /// REASON_RESYNC_REQUIRED status, mid-stream, after that delivery. A
    /// reader that keeps up with the log can otherwise never fall behind
    /// retention, so the arm is the deterministic trigger for the one
    /// delivery the scenario needs. One-shot per wiki; production never
    /// arms it.
    public func armStreamFailureAfterNextDelivery(wikiID: String) {
        lock.withLock { _ = armedStreamFailures.insert(wikiID) }
    }

    private var armedStreamFailures: Set<String> = []
    private var armedStreamFailuresDelivered: Set<String> = []

    /// The eventsAfter read the arm answers with the gap. Called under the
    /// hub lock from ``eventsAfter(stream:after:)``. First armed read that
    /// returns events delivers them and marks the stream; the next read
    /// reports the gap.
    private func takingArmedStreamFailure(wikiID: String, delivered: Bool) -> Bool {
        if armedStreamFailuresDelivered.contains(wikiID) {
            armedStreamFailuresDelivered.remove(wikiID)
            armedStreamFailures.remove(wikiID)
            return true
        }
        if delivered, armedStreamFailures.contains(wikiID) {
            armedStreamFailuresDelivered.insert(wikiID)
        }
        return false
    }

    public func openStream(
        callerLogin: String, wikiID: String, resumeCursor: Position?
    ) throws -> (
        stream: WatchStream, replay: [Event], ticks: AsyncStream<Void>,
        epoch: UInt64, startSequence: UInt64
    ) {
        let (tickStream, tickContinuation) = AsyncStream<Void>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        // The returned `startSequence` is the position captured AT
        // REGISTRATION (an absent cursor starts at the log's end). The
        // provider must seed its reader cursor from THIS value, never from a
        // second position read: a second read can land after an event that
        // arrived in between (even inside the post-registration hook below)
        // and drop it — a gap-free violation.
        lock.lock()
        do {
            let log = logs[wikiID] ?? WikiLog()
            let end = log.nextSequence - 1
            let start = resumeCursor?.sequence ?? end
            var replay: [Event] = []
            if let resume = resumeCursor {
                guard resume.epoch == epoch else {
                    throw WikiApiFailure(
                        code: .failedPrecondition, reason: .resyncRequired,
                        message: "The job event log changed epoch; resync from ListJobs")
                }
                // The floor is the position immediately BEFORE the oldest
                // retained event: a client parked there has lost nothing —
                // the first event it needs is still retained. Anything
                // older than that is behind retention. (A listing taken on
                // an empty wiki snapshots sequence 0; its watch must
                // deliver the first event, not resync.)
                let floor = max(
                    (log.events.first?.sequence ?? end + 1) - 1, 0)
                guard resume.sequence >= floor else {
                    throw WikiApiFailure(
                        code: .failedPrecondition, reason: .resyncRequired,
                        message: "The resume cursor is older than the retained job event window")
                }
                guard resume.sequence <= end else {
                    throw WikiApiFailure(
                        code: .failedPrecondition, reason: .resyncRequired,
                        message: "The resume cursor is ahead of this server's job event log")
                }
                replay = log.events.filter { $0.sequence > resume.sequence }
            }
            let stream = WatchStream(
                callerLogin: callerLogin, wikiID: wikiID, ticks: tickContinuation)
            streams[wikiID, default: [:]][stream.id] = stream
            let hook = postRegistrationHookStorage
            lock.unlock()
            // The provider's post-open window: an append here (the test hook)
            // lands after the snapshot but before the provider seeds its
            // cursor — the interleaving startSequence exists to survive.
            hook?()
            return (stream, replay, tickStream, epoch, start)
        } catch {
            // Every failure above refuses admission: the tick channel has no
            // reader, so close it before propagating the typed failure.
            tickContinuation.finish()
            lock.unlock()
            throw error
        }
    }

    /// Every retained event after `after` in one wiki's log, with the
    /// position checks a reader loop needs. `beyondRetention` is true when
    /// the stream's cursor is older than the retained window — the
    /// irrecoverable gap, answered `REASON_RESYNC_REQUIRED` by the caller.
    public func eventsAfter(
        stream: WatchStream, after: UInt64
    ) -> (events: [Event], beyondRetention: Bool) {
        lock.withLock {
            let log = logs[stream.wikiID] ?? WikiLog()
            let oldest = log.events.first?.sequence ?? (log.nextSequence)
            let events = after + 1 < oldest ? [] : log.events.filter { $0.sequence > after }
            // The stream-failure test seam (see the arm's docs): the read
            // after a delivered batch reports the irrecoverable gap.
            let armedGap = takingArmedStreamFailure(wikiID: stream.wikiID, delivered: !events.isEmpty)
            return (armedGap ? [] : events, armedGap || after + 1 < oldest)
        }
    }

    /// Current position of one wiki's log (for a reader loop to advance to).
    public func position(wikiID: String) -> Position {
        currentPosition(wikiID: wikiID)
    }

    /// Drop a registration when its RPC ends.
    public func unregister(_ stream: WatchStream) {
        stream.finish()
        lock.withLock {
            _ = streams[stream.wikiID]?.removeValue(forKey: stream.id)
        }
    }

    /// Registration count for one caller on one wiki (test surface: two
    /// callers' streams must coexist rather than replace each other).
    public func streamCount(callerLogin: String? = nil, wikiID: String) -> Int {
        lock.withLock {
            let all = (streams[wikiID]?.values.map { $0 }) ?? []
            guard let callerLogin else { return all.count }
            return all.filter { $0.callerLogin == callerLogin }.count
        }
    }
}
#endif
