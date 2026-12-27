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
    /// the replay and the live tail.
    ///
    /// An absent cursor starts at the end of the log (no replay). A cursor
    /// whose epoch differs (log dropped or rewritten — restart, or a
    /// different server instance) or whose sequence is older than the
    /// retained window (client too far behind) fails `REASON_RESYNC_REQUIRED`:
    /// the contract's typed irrecoverable-gap answer, and the client repeats
    /// the ListJobs → subscribe sequence.
    public func openStream(
        callerLogin: String, wikiID: String, resumeCursor: Position?
    ) throws -> (stream: WatchStream, replay: [Event], ticks: AsyncStream<Void>, epoch: UInt64) {
        let (tickStream, tickContinuation) = AsyncStream<Void>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        lock.lock()
        defer { lock.unlock() }
        let log = logs[wikiID] ?? WikiLog()
        let end = log.nextSequence - 1
        var replay: [Event] = []
        if let resume = resumeCursor {
            guard resume.epoch == epoch else {
                tickContinuation.finish()
                throw WikiApiFailure(
                    code: .failedPrecondition, reason: .resyncRequired,
                    message: "The job event log changed epoch; resync from ListJobs")
            }
            guard resume.sequence >= (log.events.first?.sequence ?? end + 1) else {
                tickContinuation.finish()
                throw WikiApiFailure(
                    code: .failedPrecondition, reason: .resyncRequired,
                    message: "The resume cursor is older than the retained job event window")
            }
            guard resume.sequence <= end else {
                tickContinuation.finish()
                throw WikiApiFailure(
                    code: .failedPrecondition, reason: .resyncRequired,
                    message: "The resume cursor is ahead of this server's job event log")
            }
            replay = log.events.filter { $0.sequence > resume.sequence }
        } else {
            replay = []
        }
        let stream = WatchStream(
            callerLogin: callerLogin, wikiID: wikiID, ticks: tickContinuation)
        streams[wikiID, default: [:]][stream.id] = stream
        return (stream, replay, tickStream, epoch)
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
            let beyond = after + 1 < oldest
            let events = beyond ? [] : log.events.filter { $0.sequence > after }
            return (events, beyond)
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
