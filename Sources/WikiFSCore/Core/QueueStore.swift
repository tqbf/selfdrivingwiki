import Foundation

// `internal import` (SE-0409, Swift 6.0+) keeps GRDB types from leaking into
// downstream modules. Without this, GRDB's `SQL` type (which is
// `ExpressibleByStringInterpolation`) competes with `String` in string
// interpolation contexts in WikiCtlCore/WikiFS, causing type mismatches.
internal import GRDB

// MARK: - QueueStoreError

/// Errors thrown by `QueueStore`. Dedicated (does not reuse `WikiStoreError`)
/// because `.notFound` carries a `QueueItem.ID`, not a `PageID` — the
/// semantic mismatch would mislead callers.
public enum QueueStoreError: Error, CustomStringConvertible, LocalizedError {
    /// Failed to open (or create) the database file.
    case open(String)
    /// A SQLite C-API call returned an error.
    case sqlite(code: Int32, message: String)
    /// No queue item exists with the given ID.
    case notFound(QueueItem.ID)
    /// A state transition was attempted that is not valid from the item's
    /// current state (e.g. `completed` → `running`).
    case invalidStateTransition(from: QueueItemState, to: QueueItemState)
    /// The request was malformed (e.g. empty wikiID — AC4.2).
    case invalidRequest(String)
    /// A typed transcript item did not provide a usable case-specific identity.
    case invalidTranscriptIdentity(String)
    /// A transcript batch was produced by a queue worker from an earlier retry.
    case staleAttempt(QueueAttemptID, currentAttempt: Int)

    public var description: String {
        switch self {
        case .open(let m): return "QueueStore open failed: \(m)"
        case .sqlite(let code, let message): return "SQLite error \(code): \(message)"
        case .notFound(let id): return "Queue item not found: \(id.rawValue)"
        case .invalidStateTransition(let from, let to):
            return "Invalid queue state transition: \(from.rawValue) → \(to.rawValue)"
        case .invalidRequest(let m): return "Invalid request: \(m)"
        case .invalidTranscriptIdentity(let kind):
            return "Invalid transcript identity for \(kind)"
        case .staleAttempt(let rejected, let currentAttempt):
            return "Stale queue attempt \(rejected.attempt) for \(rejected.itemID.rawValue); current attempt is \(currentAttempt)"
        }
    }

    public var errorDescription: String? { description }
}

// MARK: - QueueItemDedupeKey

/// A caller-supplied typed dedupe key for idempotent queue operations.
/// Scope-encoding by construction: the follow-on format job's key carries
/// the wiki ID, the source ID, and the exact acquired content-version ID, so
/// two hosts (app + daemon) racing the same recovery scan insert one item,
/// and a repeat insert returns the SAME row — including a completed one —
/// instead of creating a second format job.
public struct QueueItemDedupeKey: RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible {
    public static let maximumByteCount = 256

    public let rawValue: String

    public init?(rawValue: String) {
        guard rawValue.isEmpty == false,
              rawValue.utf8.count <= Self.maximumByteCount,
              rawValue.contains("\0") == false,
              rawValue.contains("\n") == false else { return nil }
        self.rawValue = rawValue
    }

    public init(from decoder: any Decoder) throws {
        try self.init(validating: String(from: decoder))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public init(validating rawValue: String) throws {
        guard let value = Self(rawValue: rawValue) else {
            throw QueueStoreError.invalidRequest("dedupe key \(rawValue)")
        }
        self = value
    }

    /// The follow-on format-extraction key for one acquired fetch: scoped to
    /// the wiki, the source, and the exact acquired content version.
    public static func followOnFormatExtraction(
        wikiID: WikiID,
        sourceID: SourceID,
        acquiredContentVersionID: SourceVersionID
    ) -> QueueItemDedupeKey {
        // All three components are ULIDs (alphanumeric only), so the joined
        // form is bounded well under the cap and collision-free across
        // namespaces. Construction from validated IDs cannot fail.
        let raw = "follow-on-format/\(wikiID.rawValue)/\(sourceID.rawValue)/\(acquiredContentVersionID.rawValue)"
        guard let key = QueueItemDedupeKey(rawValue: raw) else {
            preconditionFailure("follow-on dedupe key exceeds the bounded key shape: \(raw)")
        }
        return key
    }

    public var description: String { rawValue }
}

// MARK: - QueueStore

/// Persistent, durable store for the extraction / ingestion work queue.
///
/// Backed by GRDB.swift (`DatabaseQueue`) — a lightweight, well-tested Swift
/// SQLite toolkit. The store owns one serial connection to `queue.sqlite`,
/// configured with WAL mode, foreign keys, busy timeout, and the same set of
/// performance PRAGMAs as `GRDBWikiStore` (#523).
///
/// **Concurrency model:** GRDB's `DatabaseQueue` serializes all reads and
/// writes through a single dispatch queue — every `dbQueue.read { }` /
/// `dbQueue.write { }` call runs without overlap. This replaces the prior
/// `NSRecursiveLock` + `withTransaction` + prepared-statement cache with
/// GRDB's built-in statement caching and automatic transaction management.
///
/// **Migrations:** `DatabaseMigrator` provides named, idempotent, auto-tracked
/// migrations (via the `grdb_migrations` table). Existing databases that were
/// created by the hand-rolled `user_version` ladder are detected automatically
/// — the migrator sees there is no `grdb_migrations` table and runs all
/// registered migrations, which are all `IF NOT EXISTS` / idempotent so
/// re-running them on an already-current schema is a no-op.
///
/// The store has **no scheduling opinions** — it owns CRUD and state
/// transitions only. The `QueueEngine` actor calls these methods to drive the
/// processing lifecycle. The store emits **no** `ResourceChangeEvent` (it is
/// not a `WikiStore` and has no event bus).
public final class QueueStore: @unchecked Sendable {

    // MARK: - Stored properties

    /// The serial GRDB connection. Reads and writes are serialized through
    /// GRDB's internal dispatch queue — no external lock needed.
    private var dbQueue: DatabaseQueue?
    private let isReadOnly: Bool

    /// Guards against double-close (`close()` then `deinit`).
    private let closeLock = NSLock()
    private var closed = false

    /// One-shot `getItem` outcome override armed by
    /// ``injectGetItemOutcome(_:)``. `nil` in production — only tests arm it.
    /// Lock-guarded because `getItem` runs on GRDB's queue while the test task
    /// arms the seam.
    private var getItemOverride: Result<QueueItem?, Error>?
    private let getItemOverrideLock = NSLock()

    // MARK: - Init

    /// Open (creating if needed) the queue database at `databaseURL`.
    /// Phase 1 tests inject a temp-directory URL; the app injects
    /// `DatabaseLocation.queueDatabaseURL()` in Phase 2.
    public init(databaseURL: URL) throws {
        isReadOnly = false
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.busyMode = .timeout(5)

        // Performance PRAGMAs matching GRDBWikiStore (#523).
        // `prepareDatabase` runs on the connection before any app code —
        // journal_mode is set to WAL by GRDB when requested, but we also
        // set it explicitly here for clarity.
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA journal_mode=WAL")
            try db.execute(sql: "PRAGMA synchronous=NORMAL")
            try db.execute(sql: "PRAGMA mmap_size=268435456")
            try db.execute(sql: "PRAGMA cache_size=-65536")
            try db.execute(sql: "PRAGMA temp_store=MEMORY")
        }

        do {
            let queue = try DatabaseQueue(path: databaseURL.path, configuration: config)
            try Self.migrator.migrate(queue)
            self.dbQueue = queue
        } catch {
            throw QueueStoreError.open("\(error)")
        }
    }

    /// Open an existing queue database without creating files, running
    /// migrations, changing pragmas, or checkpointing its WAL on close.
    /// Intended for status readers such as `wikictl job`.
    public init(readOnlyDatabaseURL: URL) throws {
        isReadOnly = true
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.busyMode = .timeout(5)
        config.readonly = true
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA query_only=ON")
        }

        do {
            dbQueue = try DatabaseQueue(
                path: readOnlyDatabaseURL.path, configuration: config)
        } catch {
            throw QueueStoreError.open("\(error)")
        }
    }

    deinit {
        if !isReadOnly { checkpoint() }
        dbQueue = nil
    }

    /// Explicitly close the database connection. After calling this, the store
    /// must not be used further. `deinit` normally handles this, but callers
    /// that need to quiesce the WAL before opening a new connection on the same
    /// file (e.g. tests verifying persistence across reopen) must call this.
    public func close() {
        closeLock.lock()
        defer { closeLock.unlock() }
        guard !closed else { return }
        closed = true
        if !isReadOnly { checkpoint() }
        dbQueue = nil
    }

    /// Force-checkpoint the WAL to zero length, then let GRDB close the
    /// connection on deinit. Mirrors `GRDBWikiStore.checkpointAndClose` —
    /// the explicit TRUNCATE checkpoint flushes committed frames into the
    /// main file first so reopening the same file has nothing pending
    /// (avoids intermittent `SQLITE_ERROR` under CI load — #223, #234).
    private func checkpoint() {
        guard let dbQueue else { return }
        do {
            try dbQueue.writeWithoutTransaction { db in
                // TRUNCATE checkpoint — flush WAL frames, then truncate WAL to zero.
                if let row = try Row.fetchOne(db, sql: "PRAGMA wal_checkpoint(TRUNCATE)") {
                    let busy: Int = row["busy"]
                    if busy != 0 {
                        let log: Int = row["log"]
                        let checkpointed: Int = row["checkpointed"]
                        DebugLog.store("QueueStore WAL checkpoint busy: busy=\(busy) log=\(log) checkpointed=\(checkpointed)")
                    }
                }
            }
        } catch {
            DebugLog.store("QueueStore WAL checkpoint failed: \(error)")
        }
    }

    // MARK: - Test seam: one-shot getItem failure injection

    /// Arm a one-shot override for the NEXT ``getItem(_:)`` call: it returns
    /// `override` instead of reading the database, and is consumed by that
    /// single call. Internal (not public) deliberately — this seam exists so
    /// engine tests can exercise both stranded-claim shapes after a successful
    /// claim (`getItem` throws, or returns `nil`) without weakening the
    /// store's public surface or subclassing a `final class`. See
    /// `QueueEngineClaimTests`.
    func injectGetItemOutcome(_ override: Result<QueueItem?, Error>) {
        getItemOverrideLock.lock()
        defer { getItemOverrideLock.unlock() }
        getItemOverride = override
    }

    // MARK: - GRDB connection helper

    /// Returns the live `DatabaseQueue`, or throws if the store has been closed.
    private func queue() throws -> DatabaseQueue {
        guard let dbQueue else {
            throw QueueStoreError.sqlite(code: -1, message: "Database is closed")
        }
        return dbQueue
    }

    // MARK: - Migrations

    /// Named, auto-tracked migrations replacing the `PRAGMA user_version` ladder.
    ///
    /// All migrations are idempotent (`IF NOT EXISTS`, `INSERT OR IGNORE`, etc.)
    /// because GRDB's `DatabaseMigrator` detects databases created by the
    /// old hand-rolled code (no `grdb_migrations` table) and runs all
    /// registered migrations from scratch. The `IF NOT EXISTS` guards make
    /// this a no-op for existing databases that already have the schema.
    ///
    /// Migration history:
    /// - v1: `queue_items`, `queue_state`, `queue_item_events` (+ indexes + seed).
    /// - v2: `queue_item_events` table (originally added to fresh-schema only
    ///   without a migration step; existing v1 DBs silently lacked it — #450).
    /// - v3: Namespace `QueueRunState.running` rawValue from `"running"` to
    ///   `"queue-running"` to disambiguate from `QueueItemState.running` (#508).
    /// - v4: `queue_item_activity` table — per-item usage JSON, log/debug URLs,
    ///   and progress-log text (persisted Activity-window metadata).
    /// - v5: `queue_item_transcript_items` table — additive typed transcript
    ///   storage.
    /// - v6: final typed transcript cutover. Drops only the approved legacy
    ///   `queue_item_events` table.
    /// - v7: durable attempt report headers and target rows.
    /// - v8: nullable durable usage columns on attempt report headers.
    /// - v9: durable ingestion output snapshots with explicit presence.
    /// - v10: nullable durable admission status on queue_items
    ///   (`admission_reason`, `admission_checked_at`) — why a queued item is
    ///   not yet dispatched.
    /// - v11: nullable UNIQUE `dedupe_key` on `queue_items` — the typed
    ///   idempotency key for follow-on operations (the fetch drain's format
    ///   job). `ON CONFLICT(dedupe_key) DO NOTHING` + a same-transaction
    ///   select-by-key make concurrent inserts return one item.
    /// - v12: the job ledger of the single-application-api plan (decision
    ///   D7) — nullable `queue_items.job_id` (indexed) linking every import
    ///   item to its durable `jobs` row, `submission_receipts` (the
    ///   `SubmitJob` idempotency key: caller + wiki + submission),
    ///   `job_attempts` (one publication attempt record per job), and
    ///   `resolution_receipts` (one conflict-resolution decision per job,
    ///   target, reviewed revision). No foreign keys from the ledger to
    ///   `queue_items`: jobs and receipts are the durable record and survive
    ///   queue-item pruning.
    private static let migrator: DatabaseMigrator = {
        var m = DatabaseMigrator()

        m.registerMigration("v1_create_queue_schema") { db in
            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS queue_items (
                id            TEXT PRIMARY KEY,
                queue         TEXT NOT NULL,
                wiki_id       TEXT NOT NULL,
                payload       TEXT NOT NULL,
                state         TEXT NOT NULL,
                ordering_key  INTEGER NOT NULL,
                provider_id   TEXT,
                attempt       INTEGER NOT NULL DEFAULT 0,
                error         TEXT,
                created_at    INTEGER NOT NULL,
                started_at    INTEGER,
                finished_at   INTEGER,
                dedupe_key    TEXT
            );
            """)

            try db.execute(sql: """
            CREATE INDEX IF NOT EXISTS idx_queue_items_active
                ON queue_items(queue, state, ordering_key);
            """)

            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS queue_state (
                queue  TEXT PRIMARY KEY,
                state  TEXT NOT NULL
            );
            """)

            // Seed default run states: both queues start queue-running.
            try db.execute(sql: "INSERT OR IGNORE INTO queue_state(queue, state) VALUES ('extraction', 'queue-running');")
            try db.execute(sql: "INSERT OR IGNORE INTO queue_state(queue, state) VALUES ('ingestion', 'queue-running');")

            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS queue_item_events (
                id            INTEGER PRIMARY KEY AUTOINCREMENT,
                item_id       TEXT NOT NULL,
                seq           INTEGER NOT NULL,
                event_json    TEXT NOT NULL,
                created_at    INTEGER NOT NULL,
                FOREIGN KEY (item_id) REFERENCES queue_items(id) ON DELETE CASCADE
            );
            """)

            try db.execute(sql: """
            CREATE INDEX IF NOT EXISTS idx_queue_item_events
                ON queue_item_events(item_id, seq);
            """)

            // Defensive cleanup: remove any rows persisted with the now-removed
            // `queue = 'lint'` kind from a partial earlier execution. The enum
            // case was reverted — lint is a payload variant of `.ingestion`.
            // Safe + idempotent (no-op if no such rows exist).
            try db.execute(sql: "DELETE FROM queue_items WHERE queue = 'lint';")
        }

        m.registerMigration("v2_add_item_events") { db in
            // v2 is subsumed by v1's `IF NOT EXISTS` migration (which builds
            // queue_item_events). This migration is kept for explicit
            // provenance and to advance the grdb_migrations tracking.
            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS queue_item_events (
                id            INTEGER PRIMARY KEY AUTOINCREMENT,
                item_id       TEXT NOT NULL,
                seq           INTEGER NOT NULL,
                event_json    TEXT NOT NULL,
                created_at    INTEGER NOT NULL,
                FOREIGN KEY (item_id) REFERENCES queue_items(id) ON DELETE CASCADE
            );
            """)
            try db.execute(sql: """
            CREATE INDEX IF NOT EXISTS idx_queue_item_events
                ON queue_item_events(item_id, seq);
            """)
        }

        m.registerMigration("v3_namespace_run_state") { db in
            try db.execute(sql: "UPDATE queue_state SET state = 'queue-running' WHERE state = 'running';")
        }

        // v4: per-item Activity-window metadata — cumulative token/cost usage
        // (JSON), the run's `run.jsonl` log URL + `debug/` folder URL, and the
        // accumulated progress-log text. Persisted so the Activity window can
        // show completed/failed/cancelled ingestion + lint runs (usage summary,
        // "Reveal Log" / "Reveal Debug Folder", progress) after an app restart.
        // Keyed by `item_id` with `ON DELETE CASCADE` so rows vanish when the
        // item is pruned by `pruneHistory` (mirrors `queue_item_events`).
        // `usage_json` is an opaque string here — `QueueStore` lives in
        // `WikiFSCore` and cannot reference `SessionUsage` (in `WikiFSEngine`);
        // the engine encodes/decodes it.
        m.registerMigration("v4_add_item_activity") { db in
            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS queue_item_activity (
                item_id       TEXT PRIMARY KEY,
                usage_json    TEXT,
                log_url       TEXT,
                debug_url     TEXT,
                progress_log  TEXT,
                updated_at    INTEGER NOT NULL,
                FOREIGN KEY (item_id) REFERENCES queue_items(id) ON DELETE CASCADE
            );
            """)
        }

        // v5: additive typed queue transcript storage. The v6 cutover below
        // drops the approved legacy table after all runtime callers use these
        // typed APIs.
        m.registerMigration("v5_add_typed_transcript_items") { db in
            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS queue_item_transcript_items (
                item_id        TEXT NOT NULL REFERENCES queue_items(id) ON DELETE CASCADE,
                attempt        INTEGER NOT NULL,
                seq            INTEGER NOT NULL,
                item_kind      TEXT NOT NULL,
                identity       TEXT NOT NULL,
                item_json      TEXT NOT NULL,
                projected_text TEXT NOT NULL DEFAULT '',
                created_at     INTEGER NOT NULL,
                updated_at     INTEGER NOT NULL,
                PRIMARY KEY (item_id, attempt, seq),
                UNIQUE (item_id, attempt, item_kind, identity)
            ) WITHOUT ROWID;
            """)
        }

        // v6 is intentionally only the approved legacy transcript reset. Do
        // not alter queue metadata, activity rows, or any wiki/chat database.
        m.registerMigration("v6_drop_legacy_item_events") { db in
            try db.execute(sql: "DROP TABLE IF EXISTS queue_item_events;")
        }

        // v7: additive durable attempt reports (integrated-queue-workspace
        // plan §2). One header row per (item, attempt) with the producing
        // execution identity + monotonic revision, and one row per target
        // keyed by item + attempt + namespace + target id so target updates
        // upsert only affected rows. Both cascade with `queue_items`, so
        // `pruneHistory` and item deletion clean reports without a separate
        // sweep. `retryItem` deliberately does NOT touch these tables —
        // previous attempts' reports are preserved (attempt isolation).
        //
        // v8: durable usage columns on `queue_attempt_reports` (nullable
        // INTEGER input/output/cached-read/thought tokens + REAL cost + TEXT
        // currency), committed by the agent-completion mutation so Run
        // Details keeps final totals after completion/reload without the
        // tracker's session snapshots.
        m.registerMigration("v7_add_attempt_reports") { db in
            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS queue_attempt_reports (
                item_id        TEXT NOT NULL REFERENCES queue_items(id) ON DELETE CASCADE,
                attempt        INTEGER NOT NULL,
                execution_id   TEXT NOT NULL,
                operation      TEXT NOT NULL,
                scope          TEXT NOT NULL,
                phase          TEXT NOT NULL,
                provider_id    TEXT,
                model          TEXT,
                availability   TEXT NOT NULL,
                result_summary TEXT,
                revision       INTEGER NOT NULL,
                updated_at     INTEGER NOT NULL,
                PRIMARY KEY (item_id, attempt)
            ) WITHOUT ROWID;
            """)
            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS queue_attempt_report_targets (
                item_id       TEXT NOT NULL REFERENCES queue_items(id) ON DELETE CASCADE,
                attempt       INTEGER NOT NULL,
                namespace     TEXT NOT NULL,
                target_id     TEXT NOT NULL,
                seq           INTEGER NOT NULL,
                display_name  TEXT NOT NULL DEFAULT '',
                state         TEXT NOT NULL,
                result        TEXT,
                detail        TEXT,
                updated_at    INTEGER NOT NULL,
                PRIMARY KEY (item_id, attempt, namespace, target_id),
                UNIQUE (item_id, attempt, seq)
            ) WITHOUT ROWID;
            """)
            try db.execute(sql: """
            CREATE INDEX IF NOT EXISTS idx_queue_attempt_report_targets_order
                ON queue_attempt_report_targets(item_id, attempt, seq);
            """)
        }

        // v8: durable usage on the report header. Additive and column-guarded:
        // GRDB runs each migration body exactly once per tracked database,
        // but hand-rolled-era databases re-run the whole ladder and a dev
        // database may carry columns from an intermediate build — the guard
        // keeps every path a safe no-op instead of "duplicate column".
        // Legacy reports keep NULL here and decode `usage == nil` (never
        // zeros).
        m.registerMigration("v8_add_attempt_report_usage") { db in
            let usageColumns: [(String, String)] = [
                ("input_tokens", "INTEGER"),
                ("output_tokens", "INTEGER"),
                ("cached_read_tokens", "INTEGER"),
                ("thought_tokens", "INTEGER"),
                ("cost", "REAL"),
                ("currency", "TEXT"),
            ]
            let existing = Set(try db.columns(in: "queue_attempt_reports").map(\.name))
            for (name, type) in usageColumns where !existing.contains(name) {
                try db.execute(sql: """
                ALTER TABLE queue_attempt_reports ADD COLUMN \(name) \(type);
                """)
            }
        }

        // v9: immutable-at-completion page output snapshots for ingestion
        // attempts. The header bit distinguishes an unrecorded legacy snapshot
        // from a recorded empty snapshot; rows preserve typed page identity,
        // recorded title, and deterministic query order.
        m.registerMigration("v9_add_attempt_report_outputs") { db in
            let existing = Set(try db.columns(in: "queue_attempt_reports").map(\.name))
            if !existing.contains("outputs_recorded") {
                try db.execute(sql: """
                ALTER TABLE queue_attempt_reports
                ADD COLUMN outputs_recorded INTEGER NOT NULL DEFAULT 0;
                """)
            }
            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS queue_attempt_report_outputs (
                item_id       TEXT NOT NULL REFERENCES queue_items(id) ON DELETE CASCADE,
                attempt       INTEGER NOT NULL,
                page_id       TEXT NOT NULL,
                seq           INTEGER NOT NULL,
                title         TEXT,
                PRIMARY KEY (item_id, attempt, page_id),
                UNIQUE (item_id, attempt, seq)
            ) WITHOUT ROWID;
            """)
            try db.execute(sql: """
            CREATE INDEX IF NOT EXISTS idx_queue_attempt_report_outputs_order
                ON queue_attempt_report_outputs(item_id, attempt, seq);
            """)
        }

        m.registerMigration("v10_add_admission_status") { db in
            // Durable admission status (queue hardening Phase 5): why a
            // queued item is not yet dispatched. Additive + nullable —
            // pre-migration rows decode with nils, and QueueItem rides XPC
            // payloads as additive optional Codable fields only.
            let existing = Set(try db.columns(in: "queue_items").map(\.name))
            if !existing.contains("admission_reason") {
                try db.execute(sql: """
                ALTER TABLE queue_items
                ADD COLUMN admission_reason TEXT;
                """)
            }
            if !existing.contains("admission_checked_at") {
                try db.execute(sql: """
                ALTER TABLE queue_items
                ADD COLUMN admission_checked_at INTEGER;
                """)
            }
        }

        m.registerMigration("v11_add_dedupe_key") { db in
            // Typed idempotency for follow-on operations (fetcher packages):
            // the follow-on format job carries a caller-supplied key scoped
            // to wiki + source + acquired content version. Nullable + UNIQUE
            // (a SQLite UNIQUE index treats NULLs as distinct, so plain
            // enqueues are unaffected). The insert path relies on
            // ON CONFLICT + a same-transaction select-by-key, so concurrent
            // hosts racing one key converge on one item.
            let existing = Set(try db.columns(in: "queue_items").map(\.name))
            if !existing.contains("dedupe_key") {
                try db.execute(sql: """
                ALTER TABLE queue_items ADD COLUMN dedupe_key TEXT;
                """)
            }
            try db.execute(sql: """
            CREATE UNIQUE INDEX IF NOT EXISTS idx_queue_items_dedupe_key
                ON queue_items(dedupe_key) WHERE dedupe_key IS NOT NULL;
            """)
        }

        // v12: the job ledger (single-application-api Phase 1, decision D7).
        // Every import queue item is execution detail under a job: enqueue
        // creates the `jobs` row (state QUEUED) and links it in the same
        // transaction. The ledger tables carry no foreign keys into
        // `queue_items` — jobs and receipts are the durable record the wiki
        // keeps after queue history is pruned. `state` stores the wiki.api.v1
        // `JobState` names; `intent` stores the `SubmitJob` intent arm names.
        // Column-existence guard + `IF NOT EXISTS` keep hand-rolled-era
        // databases and dev databases from an intermediate build safe (same
        // pattern as v10/v11).
        m.registerMigration("v12_job_ledger") { db in
            let existing = Set(try db.columns(in: "queue_items").map(\.name))
            if !existing.contains("job_id") {
                try db.execute(sql: """
                ALTER TABLE queue_items ADD COLUMN job_id TEXT;
                """)
            }
            try db.execute(sql: """
            CREATE INDEX IF NOT EXISTS idx_queue_items_job_id
                ON queue_items(job_id) WHERE job_id IS NOT NULL;
            """)
            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS jobs (
                id         TEXT PRIMARY KEY,
                wiki_id    TEXT NOT NULL,
                state      TEXT NOT NULL,
                intent     TEXT,
                created_at INTEGER NOT NULL,
                updated_at INTEGER NOT NULL
            );
            """)
            try db.execute(sql: """
            CREATE INDEX IF NOT EXISTS idx_jobs_wiki_id
                ON jobs(wiki_id, created_at DESC);
            """)
            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS submission_receipts (
                caller_id     TEXT NOT NULL,
                wiki_id       TEXT NOT NULL,
                submission_id TEXT NOT NULL,
                job_id        TEXT NOT NULL,
                created_at    INTEGER NOT NULL,
                PRIMARY KEY (caller_id, wiki_id, submission_id)
            ) WITHOUT ROWID;
            """)
            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS job_attempts (
                job_id        TEXT NOT NULL,
                attempt       INTEGER NOT NULL,
                queue_item_id TEXT,
                started_at    INTEGER,
                finished_at   INTEGER,
                outcome       TEXT,
                PRIMARY KEY (job_id, attempt)
            ) WITHOUT ROWID;
            """)
            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS resolution_receipts (
                job_id            TEXT NOT NULL,
                target            TEXT NOT NULL,
                reviewed_revision TEXT NOT NULL,
                resolved_at       INTEGER NOT NULL,
                PRIMARY KEY (job_id, target, reviewed_revision)
            ) WITHOUT ROWID;
            """)
        }

        return m
    }()

    // MARK: - Timestamp helper

    /// Current epoch time in milliseconds, matching the `created_at` /
    /// `started_at` / `finished_at` column type.
    private static func nowMillis() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    // MARK: - JSON encoding helpers

    /// Encode a `QueueItemPayload` to JSON `Data`, then to a UTF-8 `String` for
    /// the `payload` TEXT column.
    private static func encodePayload(_ payload: QueueItemPayload) throws -> String {
        let data = try JSONEncoder().encode(payload)
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    /// Decode a JSON `String` back to a `QueueItemPayload`.
    private static func decodePayload(_ text: String) throws -> QueueItemPayload {
        guard let data = text.data(using: .utf8) else {
            throw QueueStoreError.sqlite(code: -1, message: "payload is not valid UTF-8")
        }
        return try JSONDecoder().decode(QueueItemPayload.self, from: data)
    }

    // MARK: - Typed transcript storage helpers

    /// The case tag is part of the durable identity. A provider can reuse one
    /// raw ID in multiple transcript namespaces, so the raw value alone is not
    /// safe for lookups or uniqueness.
    private enum TypedTranscriptItemKind: String {
        case message
        case toolCall
        case systemNotice
        case turnFailure
    }

    private struct TypedTranscriptIdentity {
        let kind: TypedTranscriptItemKind
        let rawValue: String

        init(item: ChatTranscriptItem) throws {
            switch item {
            case .message(let message):
                self.kind = .message
                self.rawValue = message.messageID.rawValue
            case .toolCall(let toolCall):
                self.kind = .toolCall
                self.rawValue = toolCall.toolCallID.rawValue
            case .systemNotice(let notice):
                self.kind = .systemNotice
                self.rawValue = notice.noticeID.rawValue
            case .turnFailure(let failure):
                self.kind = .turnFailure
                self.rawValue = failure.failureID.rawValue
            }

            guard rawValue.isEmpty == false else {
                throw QueueStoreError.invalidTranscriptIdentity(kind.rawValue)
            }
        }
    }

    private struct EncodedTypedTranscriptItem {
        let identity: TypedTranscriptIdentity
        let itemJSON: String
        let projectedText: String
    }

    private static func encodeTypedTranscriptItem(_ item: ChatTranscriptItem) throws -> EncodedTypedTranscriptItem {
        let identity = try TypedTranscriptIdentity(item: item)
        let data = try JSONEncoder().encode(item)
        guard let itemJSON = String(data: data, encoding: .utf8) else {
            throw QueueStoreError.invalidRequest("Transcript item JSON is not UTF-8")
        }
        return EncodedTypedTranscriptItem(
            identity: identity,
            itemJSON: itemJSON,
            projectedText: LegacyChatTranscriptPersistenceProjection.project(item).plainText
        )
    }

    // MARK: - GRDB error wrapping

    /// Wrap `DatabaseError` into `QueueStoreError.sqlite` so callers catching
    /// `QueueStoreError` never see a raw `DatabaseError`. All other errors
    /// (including `QueueStoreError`) pass through unchanged.
    private static func wrap<T>(_ body: () throws -> T) throws -> T {
        do { return try body() }
        catch let error as DatabaseError {
            throw QueueStoreError.sqlite(
                code: error.extendedResultCode.rawValue,
                message: error.message ?? "\(error)")
        }
    }

    // MARK: - Row decoding

    /// Shared SELECT column list for `queue_items`.
    private static let selectColumns = """
        id, queue, wiki_id, payload, state, ordering_key,
        provider_id, attempt, error, created_at, started_at, finished_at,
        admission_reason, admission_checked_at, job_id
    """

    /// Decode a stored `queue` raw value into a `QueueKind`.
    ///
    /// Tolerates the legacy `"lint"` raw value: an abandoned dev-only queue
    /// kind that was never shipped in `QueueKind` but can survive in databases
    /// migrated before the v1 cleanup `DELETE`. Lint is a payload variant of
    /// `.ingestion` (see `QueueKind`), so those rows decode as `.ingestion`.
    /// Also tolerates legacy `"transcription"` rows from before transcript
    /// work merged into `.extraction`.
    /// Genuinely unrecognized values still throw — so real corruption stays
    /// visible instead of being silently coerced.
    private static func decodeQueueKind(_ raw: String) throws -> QueueKind {
        if let kind = QueueKind(rawValue: raw) { return kind.canonical }
        if raw == "lint" { return .ingestion }
        throw QueueStoreError.sqlite(code: -1, message: "Unknown queue kind: \(raw)")
    }

    /// Decode rows one-by-one so a single unknown legacy/corrupt queue raw
    /// value does not hide every other item in the same snapshot section.
    private static func readItemsSkippingUnknownQueues(from rows: [Row]) throws -> [QueueItem] {
        var items: [QueueItem] = []
        items.reserveCapacity(rows.count)

        for row in rows {
            do {
                items.append(try readItem(from: row))
            } catch let QueueStoreError.sqlite(code, message)
                where code == -1 && message.hasPrefix("Unknown queue kind:") {
                let rowID = (row["id"] as String?) ?? "<missing-id>"
                DebugLog.store("QueueStore: skipping row id=\(rowID) with \(message)")
            }
        }

        return items
    }

    /// Read a `QueueItem` from a GRDB `Row`. Named column access (not positional)
    /// so column order changes are harmless — a key safety improvement over
    /// the old `stmt.text(at: 0)` positional access.
    private static func readItem(from row: Row) throws -> QueueItem {
        // SQL/Row boundary: the column is a raw TEXT String — wrap as QueueItemID.
        let id = QueueItemID(rawValue: (row["id"] as String? ?? ""))
        let queueRaw: String = row["queue"]
        // SQL/Row boundary: the column is a raw TEXT String — wrap as WikiID.
        let wikiID = WikiID(rawValue: (row["wiki_id"] as String? ?? ""))
        let payloadText: String = row["payload"]
        let stateRaw: String = row["state"]
        let orderingKey: Int64 = row["ordering_key"]
        // SQL/Row boundary: the column is a raw TEXT String — wrap as ProviderID.
        let providerID: ProviderID? = (row["provider_id"] as String?).map { ProviderID(rawValue: $0) }
        let attempt: Int = row["attempt"]
        let errorText: String? = row["error"]
        let createdAt: Int64 = row["created_at"]
        let startedAt: Int64? = row["started_at"]
        let finishedAt: Int64? = row["finished_at"]
        // SQL/Row boundary: the raw TEXT/INTEGER columns wrap as the item's
        // durable admission status (nil when no blocker is recorded).
        let admissionReason: String? = row["admission_reason"]
        let admissionCheckedAt: Int64? = row["admission_checked_at"]
        // SQL/Row boundary: the raw TEXT column wraps as the linked job's
        // typed id (nil when the item carries no job).
        let jobID: JobID? = (row["job_id"] as String?).map { JobID(rawValue: $0) }

        let queue = try decodeQueueKind(queueRaw)
        guard let state = QueueItemState(rawValue: stateRaw) else {
            throw QueueStoreError.sqlite(code: -1, message: "Unknown item state: \(stateRaw)")
        }
        let payload = try decodePayload(payloadText)

        return QueueItem(
            id: id,
            queue: queue,
            wikiID: wikiID,
            payload: payload,
            state: state,
            orderingKey: orderingKey,
            providerID: providerID,
            attempt: attempt,
            error: errorText,
            createdAt: createdAt,
            startedAt: startedAt,
            finishedAt: finishedAt,
            admissionReason: admissionReason,
            admissionCheckedAt: admissionCheckedAt,
            jobID: jobID
        )
    }

    // MARK: - Ordering key helper

    /// The next ordering key for `queue` (current max + 1000, or 1000 if the
    /// queue is empty). Called inside `enqueue` and `retryItem` within a
    /// write transaction.
    private static func nextOrderingKey(_ db: Database, for queue: QueueKind) throws -> Int64 {
        let maxKey = try Int64.fetchOne(
            db,
            sql: "SELECT COALESCE(MAX(ordering_key), 0) + 1000 FROM queue_items WHERE queue = ?;",
            arguments: [queue.rawValue]) ?? 0
        return maxKey
    }

    // MARK: - Job ledger helpers

    /// The wiki.api.v1 intent arm for a queue kind — non-nil exactly for the
    /// import kinds, which today is every kind the queue has. Extraction
    /// converts a source (`ConvertIntent`); ingestion publishes the converted
    /// markdown (`IngestIntent`); the legacy `transcription` raw value
    /// canonicalizes to extraction. A future non-import kind would return
    /// `nil` and its items would keep `job_id` NULL. Exhaustive over
    /// `QueueKind` (no `default`) so adding a kind forces this decision to be
    /// revisited — the kind-to-value mapping is data, kept in this one table.
    private static func jobIntent(for queue: QueueKind) -> JobIntent? {
        switch queue {
        case .extraction, .transcription: return .convert
        case .ingestion: return .ingest
        }
    }

    /// Create the durable job row for one import item (state `QUEUED`) and
    /// return its id. Called inside the enqueue transaction so the item and
    /// its job commit together.
    private static func insertJob(
        _ db: Database, wikiID: WikiID, intent: JobIntent, now: Int64
    ) throws -> JobID {
        let jobID = JobID(rawValue: ULID.generate())
        try db.execute(
            sql: """
            INSERT INTO jobs (id, wiki_id, state, intent, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?);
            """,
            arguments: [
                jobID.rawValue, wikiID.rawValue,
                JobState.queued.rawValue, intent.rawValue, now, now,
            ])
        return jobID
    }

    /// Mirror a queue item's state transition onto the state of the job the
    /// item is linked to (single-application-api Phase 1). A no-op for items
    /// without a job (a future non-import kind, or rows persisted before
    /// v12): the subselect yields NULL and the UPDATE matches nothing. Phase
    /// 2's job operations own the job-side transitions from there on; until
    /// then the queue item is the execution truth and the job row follows it.
    private static func mirrorJobState(
        _ db: Database, itemID: QueueItem.ID, to state: QueueItemState, at now: Int64
    ) throws {
        try db.execute(
            sql: """
            UPDATE jobs SET state = ?, updated_at = ?
            WHERE id = (SELECT job_id FROM queue_items WHERE id = ?);
            """,
            arguments: [JobState(state).rawValue, now, itemID.rawValue])
    }

    // MARK: - Public API: Enqueue

    /// Enqueue a new item: generates a ULID ID, assigns the next ordering key
    /// (max + 1000 for this queue kind), sets `state = .queued`, `attempt = 0`,
    /// and records `createdAt`. Returns the fully-populated item.
    ///
    /// With `request.dedupeKey`, the insert is idempotent:
    /// `ON CONFLICT(dedupe_key) … DO NOTHING` (conflict target matching the
    /// partial UNIQUE index) followed by a select-by-key
    /// INSIDE THE SAME transaction returns the existing item for a repeat
    /// insert — whatever its state, including a completed one. There is no
    /// select-then-insert race: two stores (app + daemon) racing one key
    /// converge on exactly one row.
    @discardableResult
    public func enqueue(_ request: QueueItemRequest) throws -> QueueItem {
        try Self.wrap {
            let queue = try self.queue()
            let dedupeKey = request.dedupeKey
            return try queue.write { db in
                let id = QueueItemID(rawValue: ULID.generate())
                let orderingKey = try Self.nextOrderingKey(db, for: request.queue)
                let now = Self.nowMillis()
                let payloadJSON = try Self.encodePayload(request.payload)

                // The job ledger link (single-application-api Phase 1, D7):
                // every import enqueue commits its durable job row in the
                // same transaction as the item. The dedupe path links the
                // job after the insert race resolves, so a lost race leaves
                // no orphaned job row behind.
                if let dedupeKey {
                    try db.execute(
                        sql: """
                        INSERT INTO queue_items
                            (id, queue, wiki_id, payload, state, ordering_key,
                             provider_id, attempt, error, created_at, started_at, finished_at,
                             dedupe_key)
                        VALUES
                            (?, ?, ?, ?, ?, ?, NULL, 0, NULL, ?, NULL, NULL, ?)
                        ON CONFLICT(dedupe_key) WHERE dedupe_key IS NOT NULL DO NOTHING;
                        """,
                        arguments: [
                            id.rawValue, request.queue.rawValue, request.wikiID.rawValue, payloadJSON,
                            QueueItemState.queued.rawValue, orderingKey, now,
                            dedupeKey.rawValue,
                        ])
                    // The winner's row — ours when the insert landed, the
                    // existing item when a concurrent host won the race.
                    guard let row = try Row.fetchOne(
                        db,
                        sql: """
                        SELECT \(Self.selectColumns)
                        FROM queue_items WHERE dedupe_key = ?;
                        """,
                        arguments: [dedupeKey.rawValue]) else {
                        throw QueueStoreError.sqlite(
                            code: -1,
                            message: "deduped enqueue inserted no readable row for \(dedupeKey.rawValue)")
                    }
                    var item = try Self.readItem(from: row)

                    // The winner's job: created and linked here when the
                    // resolved row carries none yet — the insert above just
                    // landed, or the race was won by a pre-ledger host. A
                    // row that already carries a job (a current-host race
                    // winner) is returned untouched.
                    if item.jobID == nil, let intent = Self.jobIntent(for: item.queue) {
                        let linked = try Self.insertJob(db, wikiID: item.wikiID, intent: intent, now: now)
                        try db.execute(
                            sql: "UPDATE queue_items SET job_id = ? WHERE id = ?;",
                            arguments: [linked.rawValue, item.id.rawValue])
                        item.jobID = linked
                    }
                    return item
                }

                let jobID: JobID?
                if let intent = Self.jobIntent(for: request.queue) {
                    jobID = try Self.insertJob(db, wikiID: request.wikiID, intent: intent, now: now)
                } else {
                    jobID = nil
                }

                try db.execute(
                    sql: """
                    INSERT INTO queue_items
                        (id, queue, wiki_id, payload, state, ordering_key,
                         provider_id, attempt, error, created_at, started_at, finished_at,
                         job_id)
                    VALUES
                        (?, ?, ?, ?, ?, ?, NULL, 0, NULL, ?, NULL, NULL, ?);
                    """,
                    arguments: [
                        id.rawValue, request.queue.rawValue, request.wikiID.rawValue, payloadJSON,
                        QueueItemState.queued.rawValue, orderingKey, now,
                        jobID?.rawValue,
                    ])

                return QueueItem(
                    id: id,
                    queue: request.queue,
                    wikiID: request.wikiID,
                    payload: request.payload,
                    state: .queued,
                    orderingKey: orderingKey,
                    providerID: nil,
                    attempt: 0,
                    error: nil,
                    createdAt: now,
                    startedAt: nil,
                    finishedAt: nil,
                    jobID: jobID
                )
            }
        }
    }

    /// The item carrying `key`, if any — any state, including completed.
    /// The recovery scan reads this to settle a `formatJobPending` marker
    /// whose deduped item already finished.
    public func item(forDedupeKey key: QueueItemDedupeKey) throws -> QueueItem? {
        try Self.wrap {
            let queue = try self.queue()
            return try queue.read { db in
                guard let row = try Row.fetchOne(
                    db,
                    sql: """
                    SELECT \(Self.selectColumns)
                    FROM queue_items WHERE dedupe_key = ?;
                    """,
                    arguments: [key.rawValue]) else { return nil }
                return try Self.readItem(from: row)
            }
        }
    }

    // MARK: - Public API: Read

    /// Fetch a single item by ID, or `nil` if no row matches.
    public func getItem(_ id: QueueItem.ID) throws -> QueueItem? {
        // One-shot test override (see ``injectGetItemOutcome``): consumed by
        // the first `getItem` call after arming, so production behavior is
        // unchanged when no override is armed.
        getItemOverrideLock.lock()
        let override = getItemOverride
        getItemOverride = nil
        getItemOverrideLock.unlock()
        if let override {
            return try override.get()
        }
        return try Self.wrap { () -> QueueItem? in
            let queue = try self.queue()
            return try queue.read { db in
                let row = try Row.fetchOne(
                    db,
                    sql: """
                    SELECT \(Self.selectColumns)
                    FROM queue_items
                    WHERE id = ?;
                    """,
                    arguments: [id.rawValue])
                guard let row else { return nil }
                return try Self.readItem(from: row)
            }
        }
    }

    /// Load all non-terminal items (`.queued` and `.running`), ordered by
    /// `ordering_key` ascending. If `queue` is `nil`, returns items from both
    /// queues; otherwise restricted to the specified queue.
    public func loadActive(for queue: QueueKind? = nil) throws -> [QueueItem] {
        try Self.wrap {
            let dbQueue = try self.queue()
            return try dbQueue.read { db in
                let rows: [Row]
                if let queue {
                    rows = try Row.fetchAll(
                        db,
                        sql: """
                        SELECT \(Self.selectColumns)
                        FROM queue_items
                        WHERE state IN ('queued', 'running') AND queue = ?
                        ORDER BY ordering_key ASC;
                        """,
                        arguments: [queue.rawValue])
                } else {
                    rows = try Row.fetchAll(
                        db,
                        sql: """
                        SELECT \(Self.selectColumns)
                        FROM queue_items
                        WHERE state IN ('queued', 'running')
                        ORDER BY ordering_key ASC;
                        """)
                }
                return try Self.readItemsSkippingUnknownQueues(from: rows)
            }
        }
    }

    /// Load terminal items (`.completed`, `.failed`, `.cancelled`), newest
    /// first (by `finished_at` descending), bounded by `limit`.
    public func loadRecent(limit: Int = 200) throws -> [QueueItem] {
        try Self.wrap {
            let queue = try self.queue()
            return try queue.read { db in
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT \(Self.selectColumns)
                    FROM queue_items
                    WHERE state IN ('completed', 'failed', 'cancelled')
                    ORDER BY finished_at DESC, queue ASC, id DESC
                    LIMIT ?;
                    """,
                    arguments: [Int64(limit)])
                return try Self.readItemsSkippingUnknownQueues(from: rows)
            }
        }
    }

    /// Load every item for one wiki, including terminal history, newest first.
    /// This query is the durable read surface for CLI job inspection.
    public func loadItems(wikiID: WikiID) throws -> [QueueItem] {
        try Self.wrap {
            let queue = try self.queue()
            return try queue.read { db in
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT \(Self.selectColumns)
                    FROM queue_items
                    WHERE wiki_id = ?
                    ORDER BY created_at DESC, id DESC;
                    """,
                    arguments: [wikiID.rawValue])
                return try Self.readItemsSkippingUnknownQueues(from: rows)
            }
        }
    }

    // MARK: - Public API: Job ledger (single-application-api Phase 1)

    /// Decode one `jobs` row.
    private static func readJob(from row: Row) throws -> JobRecord {
        let id = JobID(rawValue: row["id"] as String? ?? "")
        let wikiID = WikiID(rawValue: row["wiki_id"] as String? ?? "")
        let stateRaw: String = row["state"]
        guard let state = JobState(rawValue: stateRaw) else {
            throw QueueStoreError.sqlite(code: -1, message: "Unknown job state: \(stateRaw)")
        }
        let intent = (row["intent"] as String?).flatMap(JobIntent.init(rawValue:))
        let createdAt: Int64 = row["created_at"]
        let updatedAt: Int64 = row["updated_at"]
        return JobRecord(
            id: id, wikiID: wikiID, state: state, intent: intent,
            createdAt: createdAt, updatedAt: updatedAt)
    }

    private static let jobSelectColumns = "id, wiki_id, state, intent, created_at, updated_at"

    /// Read one job by id, or `nil` when no row matches.
    public func job(for id: JobID) throws -> JobRecord? {
        try Self.wrap {
            let queue = try self.queue()
            return try queue.read { db in
                let row = try Row.fetchOne(
                    db,
                    sql: "SELECT \(Self.jobSelectColumns) FROM jobs WHERE id = ?;",
                    arguments: [id.rawValue])
                guard let row else { return nil }
                return try Self.readJob(from: row)
            }
        }
    }

    /// Read the job linked to a queue item, or `nil` when the item has no
    /// job (a future non-import kind, or a row persisted before the v12
    /// migration).
    public func job(forQueueItemID id: QueueItem.ID) throws -> JobRecord? {
        try Self.wrap {
            let queue = try self.queue()
            return try queue.read { db in
                let row = try Row.fetchOne(
                    db,
                    sql: """
                    SELECT \(Self.jobSelectColumns)
                    FROM jobs
                    WHERE id = (SELECT job_id FROM queue_items WHERE id = ?);
                    """,
                    arguments: [id.rawValue])
                guard let row else { return nil }
                return try Self.readJob(from: row)
            }
        }
    }

    /// Read the queue item executing one job, or `nil` when no item links
    /// to it (an unknown job id). The job-side reverse of
    /// ``job(forQueueItemID:)`` — the job operations resolve a job to its
    /// execution detail through this read.
    public func item(forJobID id: JobID) throws -> QueueItem? {
        try Self.wrap {
            let queue = try self.queue()
            return try queue.read { db in
                let row = try Row.fetchOne(
                    db,
                    sql: """
                    SELECT \(Self.selectColumns)
                    FROM queue_items
                    WHERE job_id = ?;
                    """,
                    arguments: [id.rawValue])
                guard let row else { return nil }
                return try Self.readItem(from: row)
            }
        }
    }

    /// Every job recorded for one wiki, newest first: acceptance time, then
    /// job id descending (the `ListJobs` order).
    public func jobs(wikiID: WikiID) throws -> [JobRecord] {
        try Self.wrap {
            let queue = try self.queue()
            return try queue.read { db in
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT \(Self.jobSelectColumns)
                    FROM jobs
                    WHERE wiki_id = ?
                    ORDER BY created_at DESC, id DESC;
                    """,
                    arguments: [wikiID.rawValue])
                return try rows.map { try Self.readJob(from: $0) }
            }
        }
    }

    /// Decode one `submission_receipts` row.
    private static func readSubmissionReceipt(from row: Row) throws -> SubmissionReceipt {
        SubmissionReceipt(
            callerID: CallerID(rawValue: row["caller_id"] as String? ?? ""),
            wikiID: WikiID(rawValue: row["wiki_id"] as String? ?? ""),
            submissionID: SubmissionID(rawValue: row["submission_id"] as String? ?? ""),
            jobID: JobID(rawValue: row["job_id"] as String? ?? ""),
            createdAt: row["created_at"])
    }

    /// Record the idempotency receipt of one submission acceptance, keyed by
    /// caller, wiki, and submission id (the `SubmitJob` key). A duplicate key
    /// is a replay: the FIRST receipt is returned unchanged and no second row
    /// is created, so a lost reply recovers the original job.
    @discardableResult
    public func recordSubmissionReceipt(
        callerID: CallerID, wikiID: WikiID, submissionID: SubmissionID, jobID: JobID
    ) throws -> SubmissionReceipt {
        try Self.wrap {
            let queue = try self.queue()
            return try queue.write { db in
                try db.execute(
                    sql: """
                    INSERT INTO submission_receipts
                        (caller_id, wiki_id, submission_id, job_id, created_at)
                    VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT(caller_id, wiki_id, submission_id) DO NOTHING;
                    """,
                    arguments: [
                        callerID.rawValue, wikiID.rawValue, submissionID.rawValue,
                        jobID.rawValue, Self.nowMillis(),
                    ])
                guard let row = try Row.fetchOne(
                    db,
                    sql: """
                    SELECT caller_id, wiki_id, submission_id, job_id, created_at
                    FROM submission_receipts
                    WHERE caller_id = ? AND wiki_id = ? AND submission_id = ?;
                    """,
                    arguments: [callerID.rawValue, wikiID.rawValue, submissionID.rawValue]) else {
                    throw QueueStoreError.sqlite(
                        code: -1,
                        message: "submission receipt insert produced no readable row for \(submissionID.rawValue)")
                }
                return try Self.readSubmissionReceipt(from: row)
            }
        }
    }

    /// Read one submission receipt by its idempotency key, or `nil` when
    /// this caller has no submission under that id on this wiki.
    public func submissionReceipt(
        callerID: CallerID, wikiID: WikiID, submissionID: SubmissionID
    ) throws -> SubmissionReceipt? {
        try Self.wrap {
            let queue = try self.queue()
            return try queue.read { db in
                let row = try Row.fetchOne(
                    db,
                    sql: """
                    SELECT caller_id, wiki_id, submission_id, job_id, created_at
                    FROM submission_receipts
                    WHERE caller_id = ? AND wiki_id = ? AND submission_id = ?;
                    """,
                    arguments: [callerID.rawValue, wikiID.rawValue, submissionID.rawValue])
                guard let row else { return nil }
                return try Self.readSubmissionReceipt(from: row)
            }
        }
    }

    /// Read the first submission receipt naming one job, or `nil` when no
    /// submission receipt points at it (a job enqueued outside the
    /// submission path). The job operations use this to answer "does this
    /// caller own this job?" — a job another caller submitted is not found
    /// (the contract's probing rule).
    public func submissionReceipt(forJobID jobID: JobID) throws -> SubmissionReceipt? {
        try Self.wrap {
            let queue = try self.queue()
            return try queue.read { db in
                let row = try Row.fetchOne(
                    db,
                    sql: """
                    SELECT caller_id, wiki_id, submission_id, job_id, created_at
                    FROM submission_receipts
                    WHERE job_id = ?
                    ORDER BY created_at ASC;
                    """,
                    arguments: [jobID.rawValue])
                guard let row else { return nil }
                return try Self.readSubmissionReceipt(from: row)
            }
        }
    }

    /// Record one publication attempt under a job (the ledger's durable form
    /// of a `QueueAttemptID`). Re-recording the same `(job, attempt)` updates
    /// the row in place, so a retried write is idempotent.
    public func recordJobAttempt(
        jobID: JobID,
        attempt: Int,
        queueItemID: QueueItem.ID?,
        startedAt: Int64?,
        finishedAt: Int64?,
        outcome: String?
    ) throws {
        try Self.wrap {
            let queue = try self.queue()
            try queue.write { db in
                try db.execute(
                    sql: """
                    INSERT INTO job_attempts
                        (job_id, attempt, queue_item_id, started_at, finished_at, outcome)
                    VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(job_id, attempt) DO UPDATE SET
                        queue_item_id = excluded.queue_item_id,
                        started_at = excluded.started_at,
                        finished_at = excluded.finished_at,
                        outcome = excluded.outcome;
                    """,
                    arguments: [
                        jobID.rawValue, attempt, queueItemID?.rawValue,
                        startedAt, finishedAt, outcome,
                    ])
            }
        }
    }

    /// Decode one `job_attempts` row.
    private static func readJobAttempt(from row: Row) throws -> JobAttemptRecord {
        JobAttemptRecord(
            jobID: JobID(rawValue: row["job_id"] as String? ?? ""),
            attempt: row["attempt"],
            queueItemID: (row["queue_item_id"] as String?).map { QueueItemID(rawValue: $0) },
            startedAt: row["started_at"],
            finishedAt: row["finished_at"],
            outcome: row["outcome"])
    }

    /// Every recorded attempt of one job, attempt number ascending.
    public func jobAttempts(jobID: JobID) throws -> [JobAttemptRecord] {
        try Self.wrap {
            let queue = try self.queue()
            return try queue.read { db in
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT job_id, attempt, queue_item_id, started_at, finished_at, outcome
                    FROM job_attempts
                    WHERE job_id = ?
                    ORDER BY attempt ASC;
                    """,
                    arguments: [jobID.rawValue])
                return try rows.map { try Self.readJobAttempt(from: $0) }
            }
        }
    }

    /// Record one conflict-resolution decision, keyed by job, target, and the
    /// reviewed revision token the caller echoed. A replay under the same key
    /// returns the first receipt and creates no second row — the durable form
    /// of `ResolveJobConflict` replay semantics.
    @discardableResult
    public func recordResolutionReceipt(
        jobID: JobID, target: String, reviewedRevision: String
    ) throws -> ResolutionReceipt {
        try Self.wrap {
            let queue = try self.queue()
            return try queue.write { db in
                try db.execute(
                    sql: """
                    INSERT INTO resolution_receipts
                        (job_id, target, reviewed_revision, resolved_at)
                    VALUES (?, ?, ?, ?)
                    ON CONFLICT(job_id, target, reviewed_revision) DO NOTHING;
                    """,
                    arguments: [jobID.rawValue, target, reviewedRevision, Self.nowMillis()])
                guard let row = try Row.fetchOne(
                    db,
                    sql: """
                    SELECT job_id, target, reviewed_revision, resolved_at
                    FROM resolution_receipts
                    WHERE job_id = ? AND target = ? AND reviewed_revision = ?;
                    """,
                    arguments: [jobID.rawValue, target, reviewedRevision]) else {
                    throw QueueStoreError.sqlite(
                        code: -1,
                        message: "resolution receipt insert produced no readable row for \(jobID.rawValue)")
                }
                return ResolutionReceipt(
                    jobID: JobID(rawValue: row["job_id"] as String? ?? ""),
                    target: row["target"],
                    reviewedRevision: row["reviewed_revision"],
                    resolvedAt: row["resolved_at"])
            }
        }
    }

    /// Every recorded resolution receipt of one job, resolution time
    /// ascending.
    public func resolutionReceipts(jobID: JobID) throws -> [ResolutionReceipt] {
        try Self.wrap {
            let queue = try self.queue()
            return try queue.read { db in
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT job_id, target, reviewed_revision, resolved_at
                    FROM resolution_receipts
                    WHERE job_id = ?
                    ORDER BY resolved_at ASC, target ASC;
                    """,
                    arguments: [jobID.rawValue])
                return rows.map {
                    ResolutionReceipt(
                        jobID: JobID(rawValue: $0["job_id"] as String? ?? ""),
                        target: $0["target"],
                        reviewedRevision: $0["reviewed_revision"],
                        resolvedAt: $0["resolved_at"])
                }
            }
        }
    }

    // MARK: - Public API: State transitions

    /// Transition an item from `.queued` → `.running`, recording the provider
    /// that claimed it and the start time. The state guard is folded into the
    /// UPDATE statement (compare-and-set): a second claim of the same row
    /// inside or across connections affects zero rows and throws
    /// `.invalidStateTransition`, changing nothing.
    public func markRunning(id: QueueItem.ID, providerID: ProviderID) throws {
        let now = Self.nowMillis()

        try Self.wrap {
            let queue = try self.queue()
            try queue.write { db in
                try db.execute(
                    sql: """
                    UPDATE queue_items
                    SET state = 'running', provider_id = ?, started_at = ?,
                        finished_at = NULL, error = NULL
                    WHERE id = ? AND state = 'queued';
                    """,
                    // SQL argument boundary: bind the raw String.
                    arguments: [providerID.rawValue, now, id.rawValue])
                guard db.changesCount == 1 else {
                    try Self.casTransitionFailure(
                        db, id: id, allowedFrom: [.queued], to: .running)
                }
                try Self.mirrorJobState(db, itemID: id, to: .running, at: now)
            }
        }
    }

    /// Transition an item from `.running` → `.completed`, recording the finish
    /// time. Compare-and-set: the guard lives in the statement.
    public func markCompleted(id: QueueItem.ID) throws {
        let now = Self.nowMillis()

        try Self.wrap {
            let queue = try self.queue()
            try queue.write { db in
                try db.execute(
                    sql: """
                    UPDATE queue_items
                    SET state = 'completed', finished_at = ?
                    WHERE id = ? AND state = 'running';
                    """,
                    arguments: [now, id.rawValue])
                guard db.changesCount == 1 else {
                    try Self.casTransitionFailure(
                        db, id: id, allowedFrom: [.running], to: .completed)
                }
                try Self.mirrorJobState(db, itemID: id, to: .completed, at: now)
            }
        }
    }

    /// Transition an item from `.running` → `.failed`, recording the finish
    /// time and the error message. Compare-and-set: the guard lives in the
    /// statement.
    public func markFailed(id: QueueItem.ID, error: String) throws {
        let now = Self.nowMillis()

        try Self.wrap {
            let queue = try self.queue()
            try queue.write { db in
                try db.execute(
                    sql: """
                    UPDATE queue_items
                    SET state = 'failed', finished_at = ?, error = ?
                    WHERE id = ? AND state = 'running';
                    """,
                    arguments: [now, error, id.rawValue])
                guard db.changesCount == 1 else {
                    try Self.casTransitionFailure(
                        db, id: id, allowedFrom: [.running], to: .failed)
                }
                try Self.mirrorJobState(db, itemID: id, to: .failed, at: now)
            }
        }
    }

    /// Transition an item from `.queued` or `.running` → `.cancelled`,
    /// recording the finish time. Preserves the `orderingKey`.
    /// Compare-and-set: the guard lives in the statement.
    public func markCancelled(id: QueueItem.ID) throws {
        let now = Self.nowMillis()

        try Self.wrap {
            let queue = try self.queue()
            try queue.write { db in
                try db.execute(
                    sql: """
                    UPDATE queue_items
                    SET state = 'cancelled', finished_at = ?
                    WHERE id = ? AND state IN ('queued', 'running');
                    """,
                    arguments: [now, id.rawValue])
                guard db.changesCount == 1 else {
                    try Self.casTransitionFailure(
                        db, id: id, allowedFrom: [.queued, .running], to: .cancelled)
                }
                try Self.mirrorJobState(db, itemID: id, to: .cancelled, at: now)
            }
        }
    }

    /// Transition an item from `.running` → `.queued` (the halt / cancel path).
    /// Clears `providerID` and `startedAt`. Preserves the `orderingKey` so the
    /// item retains its position. Compare-and-set: the guard lives in the
    /// statement.
    public func requeue(id: QueueItem.ID) throws {
        try Self.wrap {
            let queue = try self.queue()
            try queue.write { db in
                try db.execute(
                    sql: """
                    UPDATE queue_items
                    SET state = 'queued', provider_id = NULL, started_at = NULL
                    WHERE id = ? AND state = 'running';
                    """,
                    arguments: [id.rawValue])
                guard db.changesCount == 1 else {
                    try Self.casTransitionFailure(
                        db, id: id, allowedFrom: [.running], to: .queued)
                }
                // The halt path requeues a running item; the job mirrors back
                // to QUEUED so the ledger matches the item's live state
                // (Phase 1 mirroring — the queue item is the execution truth).
                try Self.mirrorJobState(db, itemID: id, to: .queued, at: Self.nowMillis())
            }
        }
    }

    /// Retry a `.failed` or `.cancelled` item: transition to `.queued`,
    /// increment `attempt`, and assign a NEW `orderingKey` (back of the
    /// queue). Clears the error message. Compare-and-set: the guard lives in
    /// the UPDATE statement, and the ordering-key computation + transcript
    /// clear only run when the transition happened.
    ///
    /// `.cancelled → .queued` is permitted (#635): the Activity window offers
    /// a Retry button on cancelled/killed jobs, and silently rejecting the
    /// transition (the prior behavior) dead-ended the button — the UI's
    /// affordance must match the store's allowed transitions.
    public func retryItem(id: QueueItem.ID) throws {
        try Self.wrap {
            let queue = try self.queue()
            try queue.write { db in
                try db.execute(
                    sql: """
                    UPDATE queue_items
                    SET state = 'queued'
                    WHERE id = ? AND state IN ('failed', 'cancelled');
                    """,
                    arguments: [id.rawValue])
                guard db.changesCount == 1 else {
                    try Self.casTransitionFailure(
                        db, id: id, allowedFrom: [.failed, .cancelled], to: .queued)
                }
                // Phase 1 mirroring: a queue-level retry re-queues the same
                // item, so its job mirrors back to QUEUED. Proper RetryJob
                // semantics (a new job) arrive with Phase 2.
                try Self.mirrorJobState(db, itemID: id, to: .queued, at: Self.nowMillis())

                let kind = try Self.fetchQueueKind(db, id: id)
                let newOrderingKey = try Self.nextOrderingKey(db, for: kind)

                try db.execute(
                    sql: """
                    UPDATE queue_items
                    SET ordering_key = ?, attempt = attempt + 1,
                        error = NULL, finished_at = NULL,
                        admission_reason = NULL, admission_checked_at = NULL
                    WHERE id = ?;
                    """,
                    arguments: [newOrderingKey, id.rawValue])
                try db.execute(
                    sql: "DELETE FROM queue_item_transcript_items WHERE item_id = ?;",
                    arguments: [id.rawValue])
            }
        }
    }

    // MARK: - Public API: Admission status

    /// Record why a queued item is not yet dispatched (durable admission
    /// status). Compare-and-set on `state = 'queued'`: a record landing on a
    /// row that just started running is rejected — running items have no
    /// admission blocker.
    public func recordAdmissionWait(id: QueueItem.ID, reason: String) throws {
        try Self.wrap {
            let queue = try self.queue()
            try queue.write { db in
                try db.execute(
                    sql: """
                    UPDATE queue_items
                    SET admission_reason = ?, admission_checked_at = ?
                    WHERE id = ? AND state = 'queued';
                    """,
                    arguments: [reason, Self.nowMillis(), id.rawValue])
                guard db.changesCount == 1 else {
                    try Self.casTransitionFailure(
                        db, id: id, allowedFrom: [.queued], to: .queued)
                }
            }
        }
    }

    /// Clear the recorded admission status for every queued item of one lane.
    /// Called by the engine on lane resume (and implicitly by `retryItem`,
    /// whose transition clears the columns) so a stale reason cannot outlive
    /// the condition that produced it.
    @discardableResult
    public func clearAdmissionWaitForQueue(_ queue: QueueKind) throws -> Int {
        try Self.wrap {
            let dbQueue = try self.queue()
            return try dbQueue.write { db in
                try db.execute(
                    sql: """
                    UPDATE queue_items
                    SET admission_reason = NULL, admission_checked_at = NULL
                    WHERE queue = ? AND state = 'queued'
                      AND admission_reason IS NOT NULL;
                    """,
                    arguments: [queue.rawValue])
                return db.changesCount
            }
        }
    }

    // MARK: - Public API: Reorder

    /// Update the `ordering_key` for an item. Used by the engine's
    /// `reorderItem` to move a queued item to a new position in its queue.
    /// Does not change state — the item must already be `.queued`.
    /// Returns the updated item, or `nil` if the item was not found.
    @discardableResult
    public func updateOrderingKey(id: QueueItem.ID, key: Int64) throws -> QueueItem? {
        try Self.wrap {
            let queue = try self.queue()
            try queue.write { db in
                try db.execute(
                    sql: "UPDATE queue_items SET ordering_key = ? WHERE id = ?;",
                    arguments: [key, id.rawValue])
            }
        }
        return try getItem(id)
    }

    /// Update the `payload` for an item. Used to persist ACP session IDs
    /// for crash recovery. Returns the updated item, or `nil` if the item
    /// was not found.
    @discardableResult
    public func updatePayload(id: QueueItem.ID, payload: QueueItemPayload) throws -> QueueItem? {
        try Self.wrap {
            let queue = try self.queue()
            try queue.write { db in
                let data = try JSONEncoder().encode(payload)
                try db.execute(
                    sql: "UPDATE queue_items SET payload = ? WHERE id = ?;",
                    arguments: [String(data: data, encoding: .utf8)!, id.rawValue])
            }
        }
        return try getItem(id)
    }

    /// The current maximum ordering key for a queue. Used by the engine
    /// when moving an item to the end of a queue.
    public func maxOrderingKey(for queue: QueueKind) throws -> Int64 {
        try Self.wrap {
            let dbQueue = try self.queue()
            return try dbQueue.read { db in
                let value = try Int64.fetchOne(
                    db,
                    sql: "SELECT COALESCE(MAX(ordering_key), 0) FROM queue_items WHERE queue = ?;",
                    arguments: [queue.rawValue])
                return value ?? 0
            }
        }
    }

    // MARK: - Public API: Crash recovery

    /// Reset all items found in `.running` state back to `.queued` (their
    /// `attempt` count is preserved). Called by the engine at launch to
    /// recover from crashes. Returns the count of reset rows.
    @discardableResult
    public func resetRunningToQueued() throws -> Int {
        try Self.wrap {
            let queue = try self.queue()
            return try queue.write { db in
                try db.execute(sql: """
                UPDATE queue_items
                SET state = 'queued', provider_id = NULL, started_at = NULL
                WHERE state = 'running';
                """)
                let resetCount = db.changesCount
                // Mirror the crash recovery onto the ledger: the jobs of the
                // reset items — exactly those whose job state was RUNNING —
                // go back to QUEUED so the ledger matches the items.
                if resetCount > 0 {
                    try db.execute(
                        sql: """
                        UPDATE jobs
                        SET state = ?, updated_at = ?
                        WHERE state = ?
                          AND id IN (
                              SELECT job_id FROM queue_items
                              WHERE state = 'queued' AND job_id IS NOT NULL
                          );
                        """,
                        arguments: [
                            JobState(QueueItemState.queued).rawValue,
                            Self.nowMillis(),
                            JobState(QueueItemState.running).rawValue,
                        ])
                }
                return resetCount
            }
        }
    }

    // MARK: - Public API: Queue run state

    /// The run state for a queue (`.running` or `.paused`). Defaults to
    /// `.running` if the row is somehow missing (shouldn't happen — seeded at
    /// schema creation).
    public func queueRunState(for queue: QueueKind) throws -> QueueRunState {
        try Self.wrap {
            let dbQueue = try self.queue()
            return try dbQueue.read { db in
                let raw = try String.fetchOne(
                    db,
                    sql: "SELECT state FROM queue_state WHERE queue = ?;",
                    arguments: [queue.rawValue])
                return QueueRunState(rawValue: raw ?? "") ?? .running
            }
        }
    }

    /// Set the run state for a queue (persisted across app restarts).
    public func setQueueRunState(_ queue: QueueKind, _ state: QueueRunState) throws {
        try Self.wrap {
            let dbQueue = try self.queue()
            try dbQueue.write { db in
                try db.execute(
                    sql: """
                    INSERT INTO queue_state (queue, state) VALUES (?, ?)
                    ON CONFLICT(queue) DO UPDATE SET state = ?;
                    """,
                    arguments: [queue.rawValue, state.rawValue, state.rawValue])
            }
        }
    }

    // MARK: - Public API: Maintenance

    /// Prune terminal items (`.completed`, `.failed`, `.cancelled`) beyond
    /// `maxPerQueue` per queue kind, keeping the most recent (by
    /// `finished_at`). Non-terminal items are never pruned.
    public func pruneHistory(maxPerQueue: Int = 200) throws {
        try Self.wrap {
            let queue = try self.queue()
            try queue.write { db in
                for kind in [QueueKind.extraction, QueueKind.ingestion] {
                    try db.execute(
                        sql: """
                        DELETE FROM queue_items
                        WHERE id IN (
                            SELECT id FROM queue_items
                            WHERE queue = ?
                              AND state IN ('completed', 'failed', 'cancelled')
                            ORDER BY finished_at DESC
                            LIMIT -1 OFFSET ?
                        );
                        """,
                        arguments: [kind.rawValue, Int64(maxPerQueue)])
                }
            }
        }
    }

    // MARK: - Public API: Typed transcript items

    /// Atomically persist changed typed transcript items for one immutable queue
    /// attempt. The store validates the attempt inside the same write
    /// transaction that allocates sequence numbers and upserts the batch.
    ///
    /// A matching tagged identity updates content in place. Its original
    /// sequence and creation time remain stable, so streamed replacements do
    /// not move a row in the transcript.
    public func upsertTranscriptItems(
        attemptID: QueueAttemptID,
        items: [ChatTranscriptItem]
    ) throws {
        let encodedItems = try items.map(Self.encodeTypedTranscriptItem)
        let now = Self.nowMillis()

        try Self.wrap {
            let queue = try self.queue()
            try queue.write { db in
                let currentAttempt = try Int.fetchOne(
                    db,
                    sql: "SELECT attempt FROM queue_items WHERE id = ?;",
                    arguments: [attemptID.itemID.rawValue]
                )
                guard let currentAttempt else {
                    throw QueueStoreError.notFound(attemptID.itemID)
                }
                guard currentAttempt == attemptID.attempt else {
                    throw QueueStoreError.staleAttempt(attemptID, currentAttempt: currentAttempt)
                }

                for item in encodedItems {
                    try db.execute(sql: """
                    INSERT INTO queue_item_transcript_items (
                        item_id, attempt, seq, item_kind, identity, item_json,
                        projected_text, created_at, updated_at
                    ) VALUES (
                        ?, ?,
                        COALESCE((
                            SELECT MAX(seq) + 1
                            FROM queue_item_transcript_items
                            WHERE item_id = ? AND attempt = ?
                        ), 0),
                        ?, ?, ?, ?, ?, ?
                    )
                    ON CONFLICT(item_id, attempt, item_kind, identity) DO UPDATE SET
                        item_json = excluded.item_json,
                        projected_text = excluded.projected_text,
                        updated_at = excluded.updated_at;
                    """, arguments: [
                        attemptID.itemID.rawValue,
                        attemptID.attempt,
                        attemptID.itemID.rawValue,
                        attemptID.attempt,
                        item.identity.kind.rawValue,
                        item.identity.rawValue,
                        item.itemJSON,
                        item.projectedText,
                        now,
                        now,
                    ])
                }
            }
        }
    }

    /// Load all typed transcript items for an item in durable sequence order.
    /// Invalid rows are logged and skipped so one corrupt row does not hide the
    /// rest of the item transcript.
    public func loadTranscriptItems(itemID: QueueItem.ID) throws -> [ChatTranscriptItem] {
        try Self.wrap {
            let queue = try self.queue()
            return try queue.read { db in
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT item_json
                    FROM queue_item_transcript_items
                    WHERE item_id = ?
                    ORDER BY seq ASC;
                    """,
                    arguments: [itemID.rawValue]
                )
                var items: [ChatTranscriptItem] = []
                items.reserveCapacity(rows.count)
                for row in rows {
                    let itemJSON: String = row["item_json"]
                    guard let data = itemJSON.data(using: .utf8) else {
                        DebugLog.store("QueueStore.loadTranscriptItems: item JSON is not UTF-8 for \(itemID.rawValue)")
                        continue
                    }
                    do {
                        items.append(try JSONDecoder().decode(ChatTranscriptItem.self, from: data))
                    } catch {
                        DebugLog.store("QueueStore.loadTranscriptItems: decode failed for \(itemID.rawValue): \(error)")
                    }
                }
                return items
            }
        }
    }

    /// Delete typed transcript rows for one selected queue item. Phase 2 keeps
    /// legacy event-store callers unchanged, so this method is intentionally not
    /// wired into the existing retry path until the typed cutover.
    public func deleteTranscriptItems(itemID: QueueItem.ID) throws {
        try Self.wrap {
            let queue = try self.queue()
            try queue.write { db in
                try db.execute(
                    sql: "DELETE FROM queue_item_transcript_items WHERE item_id = ?;",
                    arguments: [itemID.rawValue]
                )
            }
        }
    }

    // MARK: - Public API: Item activity (usage / paths / progress)

    /// Persisted per-item Activity-window metadata: cumulative token/cost usage
    /// (encoded JSON), the run's `run.jsonl` log URL + `debug/` folder URL, and
    /// the accumulated progress-log text.
    ///
    /// Stored as raw `String?`s so this type lives in `WikiFSCore` without
    /// depending on `SessionUsage` (which is in `WikiFSEngine`). The engine
    /// layer encodes/decodes `usageJSON` to/from `SessionUsage`. Persisted so
    /// the Activity window can show completed/failed/cancelled ingestion + lint
    /// runs (usage summary, "Reveal Log"/"Reveal Debug Folder", progress) after
    /// an app restart. Rows cascade-delete with their item (`pruneHistory`).
    public struct QueueItemActivity: Sendable, Equatable {
        public let usageJSON: String?
        public let logURL: String?
        public let debugURL: String?
        public let progressLog: String?

        public init(usageJSON: String?, logURL: String?, debugURL: String?, progressLog: String?) {
            self.usageJSON = usageJSON
            self.logURL = logURL
            self.debugURL = debugURL
            self.progressLog = progressLog
        }
    }

    /// Upsert per-item activity metadata. Each parameter is optional; a `nil`
    /// argument leaves the existing value untouched (COALESCE), so callers can
    /// update one field (e.g. just usage) without clobbering the others. Safe
    /// to call from a background thread — the store serializes via GRDB.
    public func upsertItemActivity(
        itemID: QueueItem.ID,
        usageJSON: String?,
        logURL: String?,
        debugURL: String?
    ) throws {
        let now = Self.nowMillis()
        try Self.wrap {
            let queue = try self.queue()
            try queue.write { db in
                try db.execute(
                    sql: """
                    INSERT INTO queue_item_activity
                        (item_id, usage_json, log_url, debug_url, progress_log, updated_at)
                    VALUES (?, ?, ?, ?, NULL, ?)
                    ON CONFLICT(item_id) DO UPDATE SET
                        usage_json = COALESCE(excluded.usage_json, queue_item_activity.usage_json),
                        log_url    = COALESCE(excluded.log_url, queue_item_activity.log_url),
                        debug_url  = COALESCE(excluded.debug_url, queue_item_activity.debug_url),
                        updated_at = excluded.updated_at;
                    """,
                    arguments: [itemID.rawValue, usageJSON, logURL, debugURL, now])
            }
        }
    }

    /// Append a progress line to an item's accumulated progress log. The first
    /// line sets the column; subsequent lines append with a newline separator
    /// (mirrors `QueueActivityTracker`'s in-memory accumulation). Safe to call
    /// from a background thread.
    public func appendItemProgress(itemID: QueueItem.ID, line: String) throws {
        let now = Self.nowMillis()
        try Self.wrap {
            let queue = try self.queue()
            try queue.write { db in
                try db.execute(
                    sql: """
                    INSERT INTO queue_item_activity
                        (item_id, usage_json, log_url, debug_url, progress_log, updated_at)
                    VALUES (?, NULL, NULL, NULL, ?, ?)
                    ON CONFLICT(item_id) DO UPDATE SET
                        progress_log = CASE
                            WHEN queue_item_activity.progress_log IS NULL
                              OR queue_item_activity.progress_log = ''
                            THEN excluded.progress_log
                            ELSE queue_item_activity.progress_log || char(10) || excluded.progress_log
                        END,
                        updated_at = excluded.updated_at;
                    """,
                    arguments: [itemID.rawValue, line, now])
            }
        }
    }

    /// Load the persisted activity metadata for a single item, or `nil`.
    public func loadItemActivity(itemID: QueueItem.ID) throws -> QueueItemActivity? {
        try Self.wrap {
            let queue = try self.queue()
            return try queue.read { db in
                guard let row = try Row.fetchOne(
                    db,
                    sql: """
                    SELECT usage_json, log_url, debug_url, progress_log
                    FROM queue_item_activity WHERE item_id = ?;
                    """,
                    arguments: [itemID.rawValue]) else { return nil }
                return QueueItemActivity(
                    usageJSON: row["usage_json"],
                    logURL: row["log_url"],
                    debugURL: row["debug_url"],
                    progressLog: row["progress_log"])
            }
        }
    }

    /// Load all persisted activity rows, keyed by item ID. Used by the Activity
    /// tracker to rehydrate after an app restart. Bounded by `pruneHistory`
    /// (rows cascade-delete with their item, so only existing terminal items
    /// have rows).
    public func loadAllActivity() throws -> [QueueItem.ID: QueueItemActivity] {
        try Self.wrap {
            let queue = try self.queue()
            return try queue.read { db in
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT item_id, usage_json, log_url, debug_url, progress_log
                    FROM queue_item_activity;
                    """)
                var result: [QueueItem.ID: QueueItemActivity] = [:]
                result.reserveCapacity(rows.count)
                for row in rows {
                    // SQL/Row boundary: TEXT → QueueItemID.
                    let id = QueueItemID(rawValue: (row["item_id"] as String? ?? ""))
                    result[id] = QueueItemActivity(
                        usageJSON: row["usage_json"],
                        logURL: row["log_url"],
                        debugURL: row["debug_url"],
                        progressLog: row["progress_log"])
                }
                return result
            }
        }
    }

    // MARK: - Internal transition helpers

    /// Build and throw the typed error for a failed compare-and-set
    /// transition. Called inside the write transaction when the guarded UPDATE
    /// affected zero rows: the row either doesn't exist (`.notFound`) or its
    /// current state is outside `allowedFrom` (`.invalidStateTransition`) —
    /// the same error contract the read-then-write validation used to give,
    /// now race-free because the guard is part of the statement itself.
    private static func casTransitionFailure(
        _ db: Database,
        id: QueueItem.ID,
        allowedFrom: Set<QueueItemState>,
        to: QueueItemState
    ) throws -> Never {
        let raw = try String.fetchOne(
            db,
            sql: "SELECT state FROM queue_items WHERE id = ?;",
            arguments: [id.rawValue])
        guard let raw else { throw QueueStoreError.notFound(id) }
        guard let state = QueueItemState(rawValue: raw) else {
            throw QueueStoreError.sqlite(code: -1, message: "Unknown item state: \(raw)")
        }
        guard allowedFrom.contains(state) else {
            throw QueueStoreError.invalidStateTransition(from: state, to: to)
        }
        // The row is in an allowed state yet the guarded UPDATE matched zero
        // rows — the row must have vanished between the UPDATE and this read
        // (same transaction, so effectively unreachable). Report notFound.
        throw QueueStoreError.notFound(id)
    }

    /// Fetch the `QueueKind` of an item by ID. Throws `.notFound` if no row.
    private static func fetchQueueKind(_ db: Database, id: QueueItem.ID) throws -> QueueKind {
        let raw = try String.fetchOne(
            db,
            sql: "SELECT queue FROM queue_items WHERE id = ?;",
            arguments: [id.rawValue])
        guard let raw else { throw QueueStoreError.notFound(id) }
        return try decodeQueueKind(raw)
    }
}

// MARK: - QueueReportStoreError

/// Errors specific to the attempt-report tables. Stale attempts reuse
/// `QueueStoreError.staleAttempt`; a report written by an execution that no
/// longer owns the item is rejected with `.staleExecution` so delayed
/// prior-dispatch updates can never replace newer data.
public enum QueueReportStoreError: Error, CustomStringConvertible, LocalizedError {
    /// The attempt has no report header — the producer never began one.
    case notInitialized(QueueItem.ID)
    /// The write came from an execution (lease dispatch) that is no longer
    /// the current owner of this (item, attempt) report.
    case staleExecution(
        attemptID: QueueAttemptID,
        expected: QueueExecutionID,
        current: QueueExecutionID)

    public var description: String {
        switch self {
        case .notInitialized(let id):
            return "Queue report not initialized for item \(id.rawValue)"
        case .staleExecution(let attemptID, let expected, let current):
            return "Stale queue report execution \(expected.rawValue.uuidString) for \(attemptID.itemID.rawValue) attempt \(attemptID.attempt); current execution is \(current.rawValue.uuidString)"
        }
    }

    public var errorDescription: String? { description }
}

// MARK: - QueueStore: attempt reports

extension QueueStore {

    // MARK: Report row codecs

    private static let reportHeaderColumns = """
        item_id, attempt, execution_id, operation, scope, phase, provider_id,
        model, availability, result_summary, revision,
        input_tokens, output_tokens, cached_read_tokens, thought_tokens,
        cost, currency, outputs_recorded
        """

    private static let reportEncoder = JSONEncoder()
    private static let reportDecoder = JSONDecoder()

    private static func encodeReportValue<T: Encodable>(_ value: T) throws -> String {
        let data = try reportEncoder.encode(value)
        return String(decoding: data, as: UTF8.self)
    }

    private static func decodeReportValue<T: Decodable>(_ type: T.Type, from raw: String) throws -> T {
        guard let data = raw.data(using: .utf8) else {
            throw QueueStoreError.sqlite(code: -1, message: "report value is not valid UTF-8")
        }
        return try reportDecoder.decode(type, from: data)
    }

    /// Read one attempt's full report (header + rows) inside the caller's
    /// transaction or read block. Returns `nil` when no header exists.
    private static func readReport(
        _ db: Database,
        itemID: QueueItem.ID,
        attempt: Int
    ) throws -> QueueAttemptReport? {
        guard let row = try Row.fetchOne(
            db,
            sql: "SELECT \(reportHeaderColumns) FROM queue_attempt_reports WHERE item_id = ? AND attempt = ?;",
            arguments: [itemID.rawValue, attempt])
        else { return nil }

        let executionRaw: String = row["execution_id"]
        guard let executionUUID = UUID(uuidString: executionRaw) else {
            throw QueueStoreError.sqlite(code: -1, message: "corrupt report execution id for \(itemID.rawValue)")
        }
        let operationRaw: String = row["operation"]
        guard let operation = QueueReportOperation(rawValue: operationRaw) else {
            throw QueueStoreError.sqlite(code: -1, message: "Unknown report operation: \(operationRaw)")
        }
        let scopeRaw: String = row["scope"]
        let scope = try decodeReportValue(QueueReportScope.self, from: scopeRaw)
        let phaseRaw: String = row["phase"]
        guard let phase = QueueReportPhase(rawValue: phaseRaw) else {
            throw QueueStoreError.sqlite(code: -1, message: "Unknown report phase: \(phaseRaw)")
        }
        let availabilityRaw: String = row["availability"]
        guard let availability = QueueReportAvailability(rawValue: availabilityRaw) else {
            throw QueueStoreError.sqlite(code: -1, message: "Unknown report availability: \(availabilityRaw)")
        }
        let providerID: ProviderID? = (row["provider_id"] as String?).map { ProviderID(rawValue: $0) }
        let modelRaw: String? = row["model"]
        let revisionRaw: Int = row["revision"]

        let targetRows = try Row.fetchAll(
            db,
            sql: """
            SELECT namespace, target_id, display_name, state, result, detail
            FROM queue_attempt_report_targets
            WHERE item_id = ? AND attempt = ?
            ORDER BY seq ASC;
            """,
            arguments: [itemID.rawValue, attempt])

        var targets: [QueueReportTargetRecord] = []
        targets.reserveCapacity(targetRows.count)
        for targetRow in targetRows {
            let namespace: String = targetRow["namespace"]
            let targetID: String = targetRow["target_id"]
            let target: QueueReportTarget
            switch namespace {
            case QueueReportTarget.source(SourceID(rawValue: "")).namespace:
                target = .source(SourceID(rawValue: targetID))
            case QueueReportTarget.page(PageID(rawValue: "")).namespace:
                target = .page(PageID(rawValue: targetID))
            default:
                throw QueueStoreError.sqlite(code: -1, message: "Unknown report target namespace: \(namespace)")
            }
            let stateRaw: String = targetRow["state"]
            let state = try decodeReportValue(QueueReportTargetState.self, from: stateRaw)
            let result = try (targetRow["result"] as String?).map {
                try decodeReportValue(QueueTargetResult.self, from: $0)
            }
            targets.append(QueueReportTargetRecord(
                target: target,
                displayName: targetRow["display_name"] ?? "",
                state: state,
                result: result,
                detail: targetRow["detail"]))
        }

        let outputs: [QueueRecordedOutputPage]?
        let outputsRecorded: Int = row["outputs_recorded"]
        if outputsRecorded != 0 {
            let outputRows = try Row.fetchAll(
                db,
                sql: """
                SELECT page_id, title
                FROM queue_attempt_report_outputs
                WHERE item_id = ? AND attempt = ?
                ORDER BY seq ASC;
                """,
                arguments: [itemID.rawValue, attempt])
            outputs = outputRows.map { outputRow in
                QueueRecordedOutputPage(
                    pageID: PageID(rawValue: outputRow["page_id"]),
                    title: outputRow["title"] as String?)
            }
        } else {
            outputs = nil
        }

        return QueueAttemptReport(
            attemptID: QueueAttemptID(itemID: itemID, attempt: attempt),
            executionID: QueueExecutionID(rawValue: executionUUID),
            revision: QueueReportRevision(rawValue: revisionRaw),
            operation: operation,
            scope: scope,
            phase: phase,
            provider: providerID,
            model: modelRaw.map(QueueReportModelName.init(rawValue:)),
            availability: availability,
            resultSummary: row["result_summary"],
            usage: Self.readReportUsage(row),
            outputs: outputs,
            targets: targets)
    }

    /// Decode the report header's durable usage. `input_tokens` is the
    /// anchor: reports written before usage was durable (and attempts that
    /// never reached the completion mutation) have all six columns NULL and
    /// decode `nil` — absence stays absence, never zeros. The columns are
    /// written together by one mutation, so an anchored read is enough; a
    /// committed-but-zero counter stores 0 and decodes 0 (the presentation
    /// layer omits zero rows).
    private static func readReportUsage(_ row: Row) -> QueueReportUsage? {
        guard let inputTokens: Int = row["input_tokens"] else { return nil }
        return QueueReportUsage(
            inputTokens: inputTokens,
            outputTokens: row["output_tokens"] ?? 0,
            cachedReadTokens: row["cached_read_tokens"],
            thoughtTokens: row["thought_tokens"],
            cost: row["cost"],
            currency: row["currency"])
    }

    /// The item's current attempt, validated against `attemptID`. Shared
    /// guard for every report write so a worker from an earlier retry can
    /// never touch the current report.
    @discardableResult
    private static func validateReportAttempt(
        _ db: Database,
        _ attemptID: QueueAttemptID
    ) throws -> Int {
        let currentAttempt = try Int.fetchOne(
            db,
            sql: "SELECT attempt FROM queue_items WHERE id = ?;",
            arguments: [attemptID.itemID.rawValue])
        guard let currentAttempt else {
            throw QueueStoreError.notFound(attemptID.itemID)
        }
        guard currentAttempt == attemptID.attempt else {
            throw QueueStoreError.staleAttempt(attemptID, currentAttempt: currentAttempt)
        }
        return currentAttempt
    }

    /// Reset an existing header to a fresh state under a new execution.
    /// Observed outcomes are discarded (they belong to the dead dispatch) but
    /// the revision keeps moving forward so delayed old-execution data can
    /// never win.
    private static func resetHeaderToExecution(
        _ db: Database,
        itemID: QueueItem.ID,
        attempt: Int,
        executionID: QueueExecutionID
    ) throws {
        try db.execute(
            sql: "DELETE FROM queue_attempt_report_targets WHERE item_id = ? AND attempt = ?;",
            arguments: [itemID.rawValue, attempt])
        try db.execute(
            sql: "DELETE FROM queue_attempt_report_outputs WHERE item_id = ? AND attempt = ?;",
            arguments: [itemID.rawValue, attempt])
        try db.execute(
            sql: """
            UPDATE queue_attempt_reports
            SET execution_id = ?, phase = ?, availability = ?,
                result_summary = NULL, provider_id = NULL, model = NULL,
                input_tokens = NULL, output_tokens = NULL,
                cached_read_tokens = NULL, thought_tokens = NULL,
                cost = NULL, currency = NULL, outputs_recorded = 0,
                revision = revision + 1, updated_at = ?
            WHERE item_id = ? AND attempt = ?;
            """,
            arguments: [
                executionID.rawValue.uuidString,
                QueueReportPhase.planned.rawValue,
                QueueReportAvailability.available.rawValue,
                nowMillis(),
                itemID.rawValue,
                attempt,
            ])
    }

    /// Insert the scope's planned target rows at their inventory positions.
    private static func insertScopeTargets(
        _ db: Database,
        attemptID: QueueAttemptID,
        scope: QueueReportScope,
        at date: Int64
    ) throws {
        guard case .targets(let records) = scope else { return }
        for (index, record) in records.enumerated() {
            try db.execute(
                sql: """
                INSERT INTO queue_attempt_report_targets (
                    item_id, attempt, namespace, target_id, seq,
                    display_name, state, result, detail, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """,
                arguments: [
                    attemptID.itemID.rawValue,
                    attemptID.attempt,
                    record.target.namespace,
                    record.target.id,
                    index,
                    record.displayName,
                    try encodeReportValue(record.state),
                    try record.result.map { try encodeReportValue($0) },
                    record.detail,
                    date,
                ])
        }
    }

    /// Upsert only the affected target rows. A new row allocates the next
    /// inventory sequence; an existing row keeps its original position. An
    /// empty `displayName` never clobbers a recorded name (history
    /// preservation).
    private static func upsertTargetRecords(
        _ db: Database,
        attemptID: QueueAttemptID,
        records: [QueueReportTargetRecord],
        at date: Int64
    ) throws {
        for record in records {
            try db.execute(
                sql: """
                INSERT INTO queue_attempt_report_targets (
                    item_id, attempt, namespace, target_id, seq,
                    display_name, state, result, detail, updated_at
                ) VALUES (
                    ?, ?, ?, ?,
                    COALESCE(
                        (SELECT seq FROM queue_attempt_report_targets
                         WHERE item_id = ? AND attempt = ? AND namespace = ? AND target_id = ?),
                        (SELECT COALESCE(MAX(seq) + 1, 0) FROM queue_attempt_report_targets
                         WHERE item_id = ? AND attempt = ?)),
                    ?, ?, ?, ?, ?
                )
                ON CONFLICT(item_id, attempt, namespace, target_id) DO UPDATE SET
                    display_name = CASE
                        WHEN excluded.display_name = ''
                        THEN queue_attempt_report_targets.display_name
                        ELSE excluded.display_name
                    END,
                    state = excluded.state,
                    result = excluded.result,
                    detail = excluded.detail,
                    updated_at = excluded.updated_at;
                """,
                arguments: [
                    attemptID.itemID.rawValue,
                    attemptID.attempt,
                    record.target.namespace,
                    record.target.id,
                    attemptID.itemID.rawValue,
                    attemptID.attempt,
                    record.target.namespace,
                    record.target.id,
                    attemptID.itemID.rawValue,
                    attemptID.attempt,
                    record.displayName,
                    try encodeReportValue(record.state),
                    try record.result.map { try encodeReportValue($0) },
                    record.detail,
                    date,
                ])
        }
    }

    // MARK: Public API: Report lifecycle

    /// Initialize (or execution-check) the report for one attempt.
    ///
    /// - No header → insert at revision 1 with the scope's planned targets.
    /// - Header with the same execution → no-op, returns the current report.
    /// - Header with a different execution (same-attempt restart,
    ///   halt-resume dispatch) → resets progress, usage, and outputs and
    ///   advances the revision; the scope is re-inserted fresh.
    ///
    /// This is the only place a report's target inventory is (re)created.
    /// `requeue(id:)` never calls this — halt/cancellation keeps observed
    /// outcomes until a new lease actually activates.
    public func beginReport(
        attemptID: QueueAttemptID,
        executionID: QueueExecutionID,
        operation: QueueReportOperation,
        scope: QueueReportScope
    ) throws -> QueueAttemptReport {
        let now = Self.nowMillis()
        return try Self.wrap {
            let queue = try self.queue()
            return try queue.write { db in
                try Self.validateReportAttempt(db, attemptID)

                if let existing = try Self.readReport(db, itemID: attemptID.itemID, attempt: attemptID.attempt) {
                    if existing.executionID == executionID {
                        // Same execution. Normally a no-op — EXCEPT when the
                        // inventory is empty (a lease activation reset the
                        // rows before this begin arrived): recreate the
                        // planned scope so a halt-resumed dispatch reports
                        // its targets.
                        if case .targets(let records) = scope, existing.targets.isEmpty, records.isEmpty == false {
                            try Self.insertScopeTargets(db, attemptID: attemptID, scope: scope, at: now)
                            try db.execute(
                                sql: "UPDATE queue_attempt_reports SET revision = revision + 1, updated_at = ? WHERE item_id = ? AND attempt = ?;",
                                arguments: [now, attemptID.itemID.rawValue, attemptID.attempt])
                            guard let reloaded = try Self.readReport(db, itemID: attemptID.itemID, attempt: attemptID.attempt) else {
                                throw QueueReportStoreError.notInitialized(attemptID.itemID)
                            }
                            return reloaded
                        }
                        return existing
                    }
                    try Self.resetHeaderToExecution(
                        db,
                        itemID: attemptID.itemID,
                        attempt: attemptID.attempt,
                        executionID: executionID)
                    try Self.insertScopeTargets(db, attemptID: attemptID, scope: scope, at: now)
                    guard let reloaded = try Self.readReport(db, itemID: attemptID.itemID, attempt: attemptID.attempt) else {
                        throw QueueReportStoreError.notInitialized(attemptID.itemID)
                    }
                    return reloaded
                }

                try db.execute(
                    sql: """
                    INSERT INTO queue_attempt_reports (
                        item_id, attempt, execution_id, operation, scope, phase,
                        provider_id, model, availability, result_summary, revision, updated_at
                    ) VALUES (?, ?, ?, ?, ?, ?, NULL, NULL, ?, NULL, 1, ?);
                    """,
                    arguments: [
                        attemptID.itemID.rawValue,
                        attemptID.attempt,
                        executionID.rawValue.uuidString,
                        operation.rawValue,
                        try Self.encodeReportValue(scope),
                        QueueReportPhase.planned.rawValue,
                        QueueReportAvailability.available.rawValue,
                        now,
                    ])
                try Self.insertScopeTargets(db, attemptID: attemptID, scope: scope, at: now)
                guard let report = try Self.readReport(db, itemID: attemptID.itemID, attempt: attemptID.attempt) else {
                    throw QueueReportStoreError.notInitialized(attemptID.itemID)
                }
                return report
            }
        }
    }

    /// Compare the stored execution identity for an attempt and reset the
    /// report when it changed, WITHOUT initializing a missing report. Called
    /// at every lease activation (`QueueWorkerOutputChannel.makeScope`) so a
    /// same-attempt restart cannot let a previous dispatch's stale progress
    /// survive into the new dispatch — including items whose producers never
    /// emit reports.
    public func activateReportExecution(
        attemptID: QueueAttemptID,
        executionID: QueueExecutionID
    ) throws {
        try Self.wrap {
            let queue = try self.queue()
            try queue.write { db in
                try Self.validateReportAttempt(db, attemptID)
                guard let existing = try Self.readReport(db, itemID: attemptID.itemID, attempt: attemptID.attempt) else {
                    return
                }
                guard existing.executionID != executionID else { return }
                try Self.resetHeaderToExecution(
                    db,
                    itemID: attemptID.itemID,
                    attempt: attemptID.attempt,
                    executionID: executionID)
            }
        }
    }

    /// Validate the attempt and producing execution, apply one mutation,
    /// advance the revision, and return the committed report — all in the
    /// same write transaction. Rejections:
    /// - `.staleAttempt` — the write came from an earlier retry.
    /// - `.staleExecution` — the write came from a dispatch that no longer
    ///   owns this attempt (delayed old-lease update).
    /// - `.notInitialized` — the producer never began a report.
    public func commitReportMutation(
        attemptID: QueueAttemptID,
        executionID: QueueExecutionID,
        mutation: QueueReportMutation
    ) throws -> QueueAttemptReport {
        let now = Self.nowMillis()
        return try Self.wrap {
            let queue = try self.queue()
            return try queue.write { db in
                try Self.validateReportAttempt(db, attemptID)
                guard let existing = try Self.readReport(db, itemID: attemptID.itemID, attempt: attemptID.attempt) else {
                    throw QueueReportStoreError.notInitialized(attemptID.itemID)
                }
                guard existing.executionID == executionID else {
                    throw QueueReportStoreError.staleExecution(
                        attemptID: attemptID,
                        expected: executionID,
                        current: existing.executionID)
                }

                try db.execute(
                    sql: """
                    UPDATE queue_attempt_reports SET
                        phase = COALESCE(?, phase),
                        provider_id = COALESCE(?, provider_id),
                        model = COALESCE(?, model),
                        availability = COALESCE(?, availability),
                        result_summary = COALESCE(?, result_summary),
                        input_tokens = COALESCE(?, input_tokens),
                        output_tokens = COALESCE(?, output_tokens),
                        cached_read_tokens = COALESCE(?, cached_read_tokens),
                        thought_tokens = COALESCE(?, thought_tokens),
                        cost = COALESCE(?, cost),
                        currency = COALESCE(?, currency),
                        revision = revision + 1,
                        updated_at = ?
                    WHERE item_id = ? AND attempt = ?;
                    """,
                    arguments: [
                        mutation.phase?.rawValue,
                        mutation.provider?.rawValue,
                        mutation.model?.rawValue,
                        mutation.availability?.rawValue,
                        mutation.resultSummary,
                        mutation.usage?.inputTokens,
                        mutation.usage?.outputTokens,
                        mutation.usage?.cachedReadTokens,
                        mutation.usage?.thoughtTokens,
                        mutation.usage?.cost,
                        mutation.usage?.currency,
                        now,
                        attemptID.itemID.rawValue,
                        attemptID.attempt,
                    ])
                try Self.upsertTargetRecords(
                    db,
                    attemptID: attemptID,
                    records: mutation.targetUpserts,
                    at: now)
                if let outputs = mutation.outputs {
                    try db.execute(
                        sql: "DELETE FROM queue_attempt_report_outputs WHERE item_id = ? AND attempt = ?;",
                        arguments: [attemptID.itemID.rawValue, attemptID.attempt])
                    for (index, output) in outputs.enumerated() {
                        try db.execute(
                            sql: """
                            INSERT INTO queue_attempt_report_outputs
                                (item_id, attempt, page_id, seq, title)
                            VALUES (?, ?, ?, ?, ?);
                            """,
                            arguments: [
                                attemptID.itemID.rawValue, attemptID.attempt,
                                output.pageID.rawValue, index, output.title,
                            ])
                    }
                    try db.execute(
                        sql: "UPDATE queue_attempt_reports SET outputs_recorded = 1 WHERE item_id = ? AND attempt = ?;",
                        arguments: [attemptID.itemID.rawValue, attemptID.attempt])
                }

                guard let committed = try Self.readReport(db, itemID: attemptID.itemID, attempt: attemptID.attempt) else {
                    throw QueueReportStoreError.notInitialized(attemptID.itemID)
                }
                return committed
            }
        }
    }

    /// Project a report after cancellation/halt/crash-recovery: observed
    /// outcomes are retained exactly as recorded; every unfinished target
    /// becomes `.interrupted` (never failed or succeeded); the phase closes
    /// as `.finished` and the revision advances. Returns `nil` when the
    /// item's current attempt has no report.
    @discardableResult
    public func projectInterruptedReport(itemID: QueueItem.ID) throws -> QueueAttemptReport? {
        let now = Self.nowMillis()
        return try Self.wrap {
            let queue = try self.queue()
            return try queue.write { db in
                let currentAttempt = try Int.fetchOne(
                    db,
                    sql: "SELECT attempt FROM queue_items WHERE id = ?;",
                    arguments: [itemID.rawValue])
                guard let currentAttempt else { return nil }
                guard let report = try Self.readReport(db, itemID: itemID, attempt: currentAttempt) else {
                    return nil
                }

                let unfinished = report.targets.filter { record in
                    !record.state.isObservedOutcome
                        && record.state != .interrupted
                        && record.state != .notReported
                }
                let alreadyFinished = report.phase == .finished
                if unfinished.isEmpty && alreadyFinished {
                    return report
                }

                try Self.upsertTargetRecords(
                    db,
                    attemptID: QueueAttemptID(itemID: itemID, attempt: currentAttempt),
                    records: unfinished.map { record in
                        QueueReportTargetRecord(
                            target: record.target,
                            displayName: record.displayName,
                            state: .interrupted,
                            result: nil,
                            detail: record.detail)
                    },
                    at: now)
                try db.execute(
                    sql: """
                    UPDATE queue_attempt_reports
                    SET phase = ?, revision = revision + 1, updated_at = ?
                    WHERE item_id = ? AND attempt = ?;
                    """,
                    arguments: [
                        QueueReportPhase.finished.rawValue,
                        now,
                        itemID.rawValue,
                        currentAttempt,
                    ])

                guard let reloaded = try Self.readReport(db, itemID: itemID, attempt: currentAttempt) else {
                    return nil
                }
                return reloaded
            }
        }
    }

    /// Read the current attempt's committed report, or `nil` when the item
    /// has no report — including a pruned/deleted item, for which "no
    /// report" is the truthful answer. Header + rows are read in one store
    /// operation so the revision can never disagree with the rows it
    /// describes.
    public func loadReport(itemID: QueueItem.ID) throws -> QueueAttemptReport? {
        try Self.wrap {
            let queue = try self.queue()
            return try queue.read { db in
                let currentAttempt = try Int.fetchOne(
                    db,
                    sql: "SELECT attempt FROM queue_items WHERE id = ?;",
                    arguments: [itemID.rawValue])
                guard let currentAttempt else { return nil }
                return try Self.readReport(db, itemID: itemID, attempt: currentAttempt)
            }
        }
    }

    /// Load bounded summaries for the given item IDs (their CURRENT attempts)
    /// in one read. Items without a report are absent from the dictionary —
    /// absent means "no report", never "zero targets".
    public func loadReportSummaries(
        itemIDs: [QueueItem.ID]
    ) throws -> [QueueItem.ID: QueueReportSummary] {
        guard itemIDs.isEmpty == false else { return [:] }
        let rawIDs = itemIDs.map(\.rawValue)
        return try Self.wrap {
            let queue = try self.queue()
            return try queue.read { db in
                let headerRows = try SQLRequest<Row>("""
                    SELECT r.item_id, r.attempt, r.revision, r.phase, r.availability, r.result_summary
                    FROM queue_attempt_reports r
                    JOIN queue_items i ON i.id = r.item_id AND i.attempt = r.attempt
                    WHERE r.item_id IN \(rawIDs);
                    """).fetchAll(db)

                var summaries: [QueueItem.ID: QueueReportSummary] = [:]
                summaries.reserveCapacity(headerRows.count)
                guard headerRows.isEmpty == false else { return summaries }

                var countsByItem: [String: [QueueReportTargetCountKey: Int]] = [:]
                let countRows = try SQLRequest<Row>("""
                    SELECT t.item_id, t.state, COUNT(*) AS n
                    FROM queue_attempt_report_targets t
                    JOIN queue_items i ON i.id = t.item_id AND i.attempt = t.attempt
                    WHERE t.item_id IN \(rawIDs)
                    GROUP BY t.item_id, t.state;
                    """).fetchAll(db)
                for row in countRows {
                    let itemRaw: String = row["item_id"]
                    let stateRaw: String = row["state"]
                    let count: Int = row["n"]
                    let state: QueueReportTargetState
                    do {
                        state = try Self.decodeReportValue(QueueReportTargetState.self, from: stateRaw)
                    } catch {
                        DebugLog.store(
                            "QueueStore.loadReportSummaries: undecodable target state for \(itemRaw): \(error)")
                        continue
                    }
                    var counts = countsByItem[itemRaw] ?? [:]
                    counts[state.countKey, default: 0] += count
                    countsByItem[itemRaw] = counts
                }

                // Per-item bound: each item contributes at most
                // `maxSearchTargets` rows (window-function row number), so a
                // single huge early item cannot starve the items after it the
                // way a shared global LIMIT did.
                let searchRows = try SQLRequest<Row>("""
                    SELECT item_id, display_name, state, detail FROM (
                        SELECT t.item_id AS item_id,
                               t.display_name AS display_name,
                               t.state AS state,
                               t.detail AS detail,
                               ROW_NUMBER() OVER (
                                   PARTITION BY t.item_id ORDER BY t.seq
                               ) AS search_rank
                        FROM queue_attempt_report_targets t
                        JOIN queue_items i ON i.id = t.item_id AND i.attempt = t.attempt
                        WHERE t.item_id IN \(rawIDs)
                    )
                    WHERE search_rank <= \(QueueReportSummaryLimits.maxSearchTargets)
                    ORDER BY item_id, search_rank;
                    """).fetchAll(db)

                var searchFieldsByItem: [String: [String]] = [:]
                var searchCounts: [String: Int] = [:]
                for row in searchRows {
                    let itemRaw: String = row["item_id"]
                    let used = searchCounts[itemRaw, default: 0]
                    guard used < QueueReportSummaryLimits.maxSearchTargets else { continue }
                    searchCounts[itemRaw] = used + 1
                    var fields = searchFieldsByItem[itemRaw] ?? []
                    func folded(_ raw: String?) {
                        guard let raw, raw.isEmpty == false else { return }
                        fields.append(String(raw.prefix(QueueReportSummaryLimits.maxFieldLength)))
                    }
                    folded(row["display_name"] as String?)
                    if let stateRaw: String = row["state"] {
                        do {
                            let state = try Self.decodeReportValue(QueueReportTargetState.self, from: stateRaw)
                            switch state {
                            case .skipped(let reason), .failed(let reason):
                                folded(reason)
                            default:
                                break
                            }
                        } catch {
                            DebugLog.store(
                                "QueueStore.loadReportSummaries: undecodable target state for \(itemRaw): \(error)")
                        }
                    }
                    folded(row["detail"] as String?)
                    searchFieldsByItem[itemRaw] = fields
                }

                for row in headerRows {
                    let itemRaw: String = row["item_id"]
                    let itemID = QueueItemID(rawValue: itemRaw)
                    let phaseRaw: String = row["phase"]
                    guard let phase = QueueReportPhase(rawValue: phaseRaw) else {
                        DebugLog.store("QueueStore.loadReportSummaries: unknown phase \(phaseRaw) for \(itemRaw)")
                        continue
                    }
                    let availabilityRaw: String = row["availability"]
                    guard let availability = QueueReportAvailability(rawValue: availabilityRaw) else {
                        DebugLog.store("QueueStore.loadReportSummaries: unknown availability \(availabilityRaw) for \(itemRaw)")
                        continue
                    }
                    var searchFields = searchFieldsByItem[itemRaw] ?? []
                    if let summary: String = row["result_summary"] {
                        searchFields.append(String(summary.prefix(QueueReportSummaryLimits.maxFieldLength)))
                    }
                    var searchText = searchFields.joined(separator: " ")
                    if searchText.count > QueueReportSummaryLimits.maxTotalLength {
                        searchText = String(searchText.prefix(QueueReportSummaryLimits.maxTotalLength))
                    }

                    summaries[itemID] = QueueReportSummary(
                        itemID: itemID,
                        attempt: row["attempt"],
                        revision: QueueReportRevision(rawValue: row["revision"]),
                        phase: phase,
                        availability: availability,
                        phaseCounts: countsByItem[itemRaw] ?? [:],
                        resultSummary: row["result_summary"],
                        searchText: searchText)
                }
                return summaries
            }
        }
    }

    /// Delete all report rows for one item (every attempt). Exists for
    /// explicit cleanup paths; ordinary pruning cascades via foreign keys.
    public func deleteReports(itemID: QueueItem.ID) throws {
        try Self.wrap {
            let queue = try self.queue()
            try queue.write { db in
                try db.execute(
                    sql: "DELETE FROM queue_attempt_report_targets WHERE item_id = ?;",
                    arguments: [itemID.rawValue])
                try db.execute(
                    sql: "DELETE FROM queue_attempt_report_outputs WHERE item_id = ?;",
                    arguments: [itemID.rawValue])
                try db.execute(
                    sql: "DELETE FROM queue_attempt_reports WHERE item_id = ?;",
                    arguments: [itemID.rawValue])
            }
        }
    }
}
