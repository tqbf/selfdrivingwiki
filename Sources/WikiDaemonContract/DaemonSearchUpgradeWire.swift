#if os(macOS)
import Foundation

// Phase 5 (plans/daemon-only-access.md 5.2): the `upgradeSearchIndex` start
// operation's request/reply payloads (the `.events` family tier beside
// `sinkHandshake` — a daemon-scoped workload, not a `WikiStore` requirement;
// the app's `RemoteWikiStore` carries the typed client seam).
//
// The PROGRESS push that used to ride the XPC `deliverEvent` firehose
// (`wikid.search-upgrade-event.v1` envelopes) was removed with the dead XPC
// workload surface; a started run's outcome surfaces through the start
// operation's typed reply.

// MARK: - `upgradeSearchIndex` start operation (`.events` family tier)

/// The `upgradeSearchIndex` request payload. Deliberately EMPTY: the wiki id
/// rides the store request envelope (like every store-family op), so a
/// wiki-filtered payload would be a second way to be wrong.
public struct DaemonSearchUpgradeStartRequest: Codable, Equatable, Sendable {
    public init() {}
}

/// What the daemon did with a start request.
public enum DaemonSearchUpgradeStartOutcome: String, Codable, Equatable,
    Sendable {
    /// The backfill started (or was already running — the reply reports the
    /// current run). Progress events follow on the firehose.
    case started
    /// The embedder is available but the missing-work scan found nothing.
    /// No events are emitted for this wiki.
    case notNeeded
    /// No embedder is loaded in the daemon (no bundled model). No events.
    case embedderUnavailable
}

public struct DaemonSearchUpgradeStartReply: Codable, Equatable, Sendable {
    public let outcome: DaemonSearchUpgradeStartOutcome
    /// The run's scanned total when `started` (a re-trigger reports the
    /// current run's total); the missing-work count when `notNeeded`; 0 for
    /// `embedderUnavailable`.
    public let total: Int

    public init(outcome: DaemonSearchUpgradeStartOutcome, total: Int) {
        self.outcome = outcome
        self.total = total
    }
}
#endif
