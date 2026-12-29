import Foundation
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

// `internal import` (SE-0409, Swift 6.0+) keeps GRDB types from leaking into
// downstream modules — the same discipline as `QueueStore.swift`. Without
// this, GRDB's `SQL` type (which is `ExpressibleByStringInterpolation`)
// competes with `String` in string interpolation contexts in WikiCtlCore/
// WikiFS, causing type mismatches.
internal import GRDB

// pattern: Imperative Shell

/// One page a workspace publication committed to main, with the page
/// version the merge left as the page's head: a fast-forward commits the
/// staged workspace version; a diff3 merge or a created page commits the
/// version the merge itself minted. This record is captured INSIDE the
/// merge transaction — the publication's own commit record, which the job
/// ledger's publication rows must carry (never a later head read, which a
/// concurrent publication could skew).
public struct WorkspaceMergePageCommit: Hashable, Sendable {
    public let pageID: PageID
    public let versionID: PageVersionID

    public init(pageID: PageID, versionID: PageVersionID) {
        self.pageID = pageID
        self.versionID = versionID
    }
}

/// What one workspace publication committed: the committed pages with their
/// versions (sorted by page id, the ledger's canonical order), and the
/// wiki-index version the merge wrote — nil when the index did not merge.
public struct WorkspaceMergeOutcome: Sendable {
    public let pageCommits: [WorkspaceMergePageCommit]
    public let indexVersion: Int64?
    /// The conflicts the merge parked, empty on a clean merge. A republish
    /// (the `ResolveJobConflict` re-merge) that conflicts again carries them
    /// so the job ledger can record the fresh generation and return the job
    /// to `AWAITING_INPUT` (contract § Flow and guarantees #6: "A target
    /// that conflicts again is listed again with a new token").
    public let reConflicts: [WorkspaceConflictReview]

    public init(
        pageCommits: [WorkspaceMergePageCommit], indexVersion: Int64?,
        reConflicts: [WorkspaceConflictReview] = []
    ) {
        self.pageCommits = pageCommits
        self.indexVersion = indexVersion
        self.reConflicts = reConflicts
    }

    /// The committed page ids (the shape `GRDBWikiStore.workspaceMerge(
    /// workspaceID:)` has always returned).
    public var pageIDs: [String] { pageCommits.map(\.pageID.rawValue) }
}

/// A row returned by SQLite's real `PRAGMA foreign_key_check`.
struct ForeignKeyCheckViolation: Equatable, Sendable {
    let table: String
    let rowID: Int64?
    let parentTable: String
    let foreignKeyIndex: Int
}

/// Typed v48 migration failures. These are intentionally separate so callers
/// can distinguish disabled enforcement, a checker result, a checker failure,
/// and a schema that must not be guessed at.
enum SchemaV48MigrationError: Error, CustomStringConvertible {
    case partialChatTurnsShape
    case unknownChatTurnsDefinition
    case copyCountMismatch(sourceCount: Int, copiedCount: Int)
    case foreignKeyEnforcementDisabled
    case foreignKeyViolation([ForeignKeyCheckViolation])
    case foreignKeyCheckerFailed(underlying: any Error)
    case constraintViolation(String)
    case migrationFailure(String)

    var description: String {
        switch self {
        case .partialChatTurnsShape: return "partial chat_turns v48 shape"
        case .unknownChatTurnsDefinition: return "unknown chat_turns definition"
        case .copyCountMismatch(let source, let copied): return "chat_turns copy count mismatch: \(source) source, \(copied) copied"
        case .foreignKeyEnforcementDisabled: return "foreign-key enforcement is disabled"
        case .foreignKeyViolation(let rows): return "foreign-key check returned \(rows.count) violation(s)"
        case .foreignKeyCheckerFailed(let error): return "foreign-key checker failed: \(error)"
        case .constraintViolation(let message): return "v48 constraint violation: \(message)"
        case .migrationFailure(let message): return "v48 migration failed: \(message)"
        }
    }
}

/// Immutable, instance-scoped foreign-key verification seam. Production uses
/// SQLite PRAGMAs on the migration connection; tests may inject deterministic
/// returned violations or failures without toggling FK state mid-transaction.
struct SchemaForeignKeyChecker: Sendable {
    let verifyEnforcement: @Sendable (Database) throws -> Void
    let check: @Sendable (Database) throws -> [ForeignKeyCheckViolation]

    static func productionDefault() -> Self {
        Self(
            verifyEnforcement: { db in
                guard (try Int.fetchOne(db, sql: "PRAGMA foreign_keys")) == 1 else {
                    throw SchemaV48MigrationError.foreignKeyEnforcementDisabled
                }
            },
            check: { db in
                try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").map { row in
                    ForeignKeyCheckViolation(
                        table: row["table"],
                        rowID: row["rowid"],
                        parentTable: row["parent"],
                        foreignKeyIndex: row["fkid"]
                    )
                }
            }
        )
    }
}

/// Executable v48 migration checkpoints. They are deliberately internal and
/// immutable; production defaults are no-ops and no public store API exposes
/// either hook.
struct SchemaV48MigrationHooks: Sendable {
    let afterShadowCleanup: @Sendable () throws -> Void
    let afterChatCopy: @Sendable (_ sourceCount: Int, _ copiedCount: Int) throws -> Int

    static let productionDefault = Self(
        afterShadowCleanup: {},
        afterChatCopy: { _, copiedCount in copiedCount }
    )
}

/// Test checkpoint for the derived-markdown atomic write. Production leaves it
/// empty. The hook runs after the markdown row and activity plan exist, before
/// source-version, blob, search, and active-head updates.
struct AppendDerivedMarkdownHooks: Sendable {
    let afterInitialWrites: @Sendable () throws -> Void

    static let productionDefault = Self(afterInitialWrites: {})
}

/// A GRDB-backed implementation of the ``WikiStore`` protocol.
///
/// This is a **parallel implementation** — it does NOT replace
/// ``SQLiteWikiStore``. Both implementations exist; ``WikiStoreModel`` injects
/// whichever store it's given at construction (`init(store: WikiStore)`).
/// The default is still `SQLiteWikiStore`; this store is opt-in.
///
/// **Architecture** (per `plans/grdb-adoption.md`):
/// - `DatabasePool` serializes all reads/writes through one dispatch queue —
///   no external `NSRecursiveLock` needed (replaces `SQLiteWikiStore`'s lock).
/// - `DatabaseMigrator` provides named, idempotent, auto-tracked migrations
///   (via the `grdb_migrations` table), replacing the 37-version `user_version`
///   ladder. One consolidated fresh-schema migration mirrors
///   `createFreshSchemaV20()`; it is `IF NOT EXISTS`-guarded so existing DBs
///   (already at v38 from the hand-rolled ladder) are a no-op.
/// - The `mutate()` seam (§2, Approach B) survives as a thin wrapper around
///   `dbWriter.write { }`. The event is computed inside the transaction
///   (committed state) and emitted AFTER the write returns (post-commit), so
///   subscribers always read committed state and no handler runs under the
///   writer queue.
/// - `WikiEventBus` + `ResourceChangeEvent` are retained as-is —
///   `ValueObservation` is a complement, not a replacement, because the event
///   carries domain metadata `(wikiID, kind, id, change)` the File Provider
///   needs for scoped invalidation.
/// - Semantic search is pure Swift: `VectorCosine` (in `WikiFSSearch`) computes
///   cosine similarity as a vDSP dot product over L2-normalized chunk-embedding
///   BLOBs read directly from `*_chunks` (issue #628 — the vendored C scalar
///   target is retired; no extension is registered on any connection).
///
/// **Implementation status:**
/// - Infrastructure: connection setup, PRAGMAs, migrator, `mutate()` seam — DONE.
/// - Pages CRUD (listPages, getPage, createPage, updatePage, deletePage,
///   resolveTitleToID) — DONE (translated from proven SQL).
/// - Singletons (system prompt, wiki index, log, metadata) — DONE.
/// - All other protocol methods — safe stubs that throw
///   `WikiStoreError.unexpected("TODO: …")` (or return empty for the
///   non-throwing embed-work methods). The build compiles; methods are
///   implemented incrementally.
/// Internal compatibility surface for historical per-wiki renderer enablement.
/// Current renderer discovery and availability must not depend on this protocol.
protocol LegacyRendererWikiEnablementCompatibility: AnyObject {
    func listRendererWikiEnablement() throws -> [RendererWikiEnablement]
    func rendererWikiEnablement(packageID: RendererPackageID) throws -> RendererWikiEnablement?
    func setRendererWikiEnablement(packageID: RendererPackageID, isEnabled: Bool) throws
}

/// GRDB store. `@unchecked Sendable` is safe because every public entry point
/// is method-atomic: `dbWriter` holds GRDB's own serialization and each
/// mutator routes through the recursive-lock + savepoint discipline (see
/// `plans/graph-model-and-versioning.md` §8 and the SQLite concurrency skill).
// swiftlint:disable:next unchecked_sendable
public class GRDBWikiStore: WikiStore, LegacyRendererWikiEnablementCompatibility, @unchecked Sendable {

    // MARK: - Stored properties

    /// The latest schema version stamped by `createFreshSchema()` (for a fresh
    /// DB) and by `migrateIfNeeded(_:in:)` after running the ladder (for an
    /// existing DB). Databases produced by the removed `SQLiteWikiStore` carry
    /// `PRAGMA user_version` up to 37, and this store must recognize them as
    /// already-migratable so the ladder is a no-op on re-open (the proven
    /// `if version < N`)
    private static let currentSchemaVersion = 62
    /// The current schema version (mirrors the former
    /// `SQLiteWikiStore.currentSchemaVersion`). Public so tests can assert the
    /// migration ladder landed at the expected `user_version`.
    public static var schemaVersion: Int { currentSchemaVersion }
    private static let tantivyRebuildMarkerKey = "tantivy.rebuild.required"

    /// Read a `PRAGMA` value as text (e.g. `user_version`). Resilient: returns
    /// `""` on error. Mirrors the former `SQLiteWikiStore.pragmaValue`.
    public func pragmaValue(_ name: String) -> String {
        do {
            return try dbWriter.read { db in
                try String.fetchOne(db, sql: "PRAGMA \(name);") ?? ""
            }
        } catch { return "" }
    }

    /// Read one scalar text value from `sql`. Resilient: returns `""` on
    /// error. Mirrors the former `SQLiteWikiStore.scalarText` (used by tests).
    public func scalarText(_ sql: String) -> String {
        do {
            return try dbWriter.read { db in try Self.queryScalarText(sql, in: db) }
        } catch { return "" }
    }

    /// The serial GRDB connection. All reads and writes are serialized through
    /// GRDB's internal dispatch queue — no external `NSRecursiveLock` needed
    /// (the equivalent of `SQLiteWikiStore.lock`). Typed as `any DatabaseWriter`
    /// so unit tests can inject a `DatabaseQueue` (`:memory:`, single serialized
    /// connection) instead of the production `DatabasePool` (file-only, WAL,
    /// pooled readers). Every method `GRDBWikiStore` calls on its connection
    /// (`read`, `write`, `writeWithoutTransaction`, `unsafeReentrantWrite`) is
    /// available on the existential (protocol requirements + one extension
    /// default that internally calls a requirement) — see issue #651.
    private let dbWriter: any DatabaseWriter
    /// True for read-only connections (File Provider). `checkpoint()` skips on
    /// read-only connections (DatabasePool with readonly=true).
    private let isReadOnly: Bool
    /// True for any file-backed connection (DatabasePool or a file-backed
    /// DatabaseQueue — production paths). False for the in-memory DEBUG `init()`
    /// (`:memory:` via DatabaseQueue) — `checkpoint()` and any other WAL-only
    /// path must skip when false, since an in-memory database has no WAL frames
    /// and `PRAGMA wal_checkpoint(TRUNCATE)` errors out on it. See issue #651.
    private let isFileBacked: Bool
    /// Test-only immutable migration seams. Every public initializer gets a
    /// fresh production checker so injected behavior cannot leak between stores.
    private let schemaV48MigrationHooks: SchemaV48MigrationHooks
    private let schemaForeignKeyChecker: SchemaForeignKeyChecker
    private let appendDerivedMarkdownHooks: AppendDerivedMarkdownHooks
    private let rendererEventIDGenerator: any RendererEventIDGenerating
    private let rendererEventClock: any RendererEventClock
    private let rendererWikiWakePoster: @Sendable (WikiID) -> Void

    /// Guards against double-close (`close()` then `deinit`).
    private let closeLock = NSLock()
    private var closed = false

    private let sourceEmbeddingLock = NSLock()
    private let sourceEmbeddingPolicy: SourceEmbeddingExecutionPolicy
    private var activeSourceEmbeddings: Set<SourceID> = []
    private var sourceEmbeddingRetired = false
    private var embeddingModelProvider: @Sendable () -> SourceEmbeddingModel? = {
        // Only bundled model hosts should do automatic inline inference.
        // A process-wide search test stub must not enable it for other stores.
        guard EmbeddingService.selectedEmbedderIdentifier() != nil else { return nil }
        return SourceEmbeddingModel.current()
    }

    var sourceEmbeddingModelProvider: @Sendable () -> SourceEmbeddingModel? {
        get { sourceEmbeddingLock.withLock { embeddingModelProvider } }
        set { sourceEmbeddingLock.withLock { embeddingModelProvider = newValue } }
    }

    /// Per-wiki resource-change bus. Set once during wiki open (main actor);
    /// `nil` in `wikictl` (emit is a silent no-op). Read inside `mutate()`
    /// after the write commits — always post-commit, always outside the
    /// writer queue.
    public var eventBus: WikiEventBus?

    /// Test-only fault injection for terminal chat-turn writes. When set, the
    /// next `finishPersistedChatTurn` throws instead of committing, which lets
    /// tests prove that a failed cancellation keeps its row and claim and
    /// remains retryable. Never set in production.
    var failNextTerminalChatTurnWrite = false

    /// The wiki ID this store belongs to (stamped onto emitted events).
    /// Defaults to empty when the bus is nil (mirrors `SQLiteWikiStore`'s
    /// `localEvent` fallback).
    private var wikiID: WikiID { eventBus?.wikiID ?? WikiID(rawValue: "") }

    // MARK: - Init

    /// Open (creating if needed) the database at `databaseURL`, run migrations,
    /// and bootstrap search indexes. Mirrors `SQLiteWikiStore.init(databaseURL:)`.
    public convenience init(
        databaseURL: URL, sourceEmbeddingPolicy: SourceEmbeddingExecutionPolicy = .synchronous
    ) throws {
        try self.init(
            databaseURL: databaseURL,
            schemaV48MigrationHooks: .productionDefault,
            schemaForeignKeyChecker: .productionDefault(),
            appendDerivedMarkdownHooks: .productionDefault,
            sourceEmbeddingPolicy: sourceEmbeddingPolicy
        )
    }

    /// Internal test-only migration initializer. Production callers use the
    /// public initializer above, which creates fresh immutable defaults.
    init(
        databaseURL: URL,
        schemaV48MigrationHooks: SchemaV48MigrationHooks,
        schemaForeignKeyChecker: SchemaForeignKeyChecker,
        appendDerivedMarkdownHooks: AppendDerivedMarkdownHooks = .productionDefault,
        rendererEventIDGenerator: any RendererEventIDGenerating = UUIDRendererEventIDGenerator(),
        rendererEventClock: any RendererEventClock = WallRendererEventClock(),
        rendererWikiWakePoster: @escaping @Sendable (WikiID) -> Void = { DarwinNotifier.postRendererWikiWake(forWikiID: $0) },
        foreignKeysEnabled: Bool = true,
        sourceEmbeddingPolicy: SourceEmbeddingExecutionPolicy = .synchronous,
        sourceEmbeddingModelProvider: (@Sendable () -> SourceEmbeddingModel?)? = nil
    ) throws {
        self.sourceEmbeddingPolicy = sourceEmbeddingPolicy
        if let sourceEmbeddingModelProvider {
            embeddingModelProvider = sourceEmbeddingModelProvider
        }
        self.schemaV48MigrationHooks = schemaV48MigrationHooks
        self.schemaForeignKeyChecker = schemaForeignKeyChecker
        self.appendDerivedMarkdownHooks = appendDerivedMarkdownHooks
        self.rendererEventIDGenerator = rendererEventIDGenerator
        self.rendererEventClock = rendererEventClock
        self.rendererWikiWakePoster = rendererWikiWakePoster
        var config = Configuration()
        config.foreignKeysEnabled = foreignKeysEnabled
        config.busyMode = .timeout(5)

        // Performance PRAGMAs matching SQLiteWikiStore (#523).
        // `prepareDatabase` runs on the connection before any app code.
        // journal_mode is set to WAL by GRDB when requested, but we also
        // set it explicitly here for clarity (matching QueueStore).
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA journal_mode=WAL")
            try db.execute(sql: "PRAGMA synchronous=NORMAL")
            try db.execute(sql: "PRAGMA mmap_size=268435456")
            try db.execute(sql: "PRAGMA cache_size=-65536")
            try db.execute(sql: "PRAGMA temp_store=MEMORY")
        }

        // No C extension registration anymore — the vendored scalar target is
        // retired (issue #628). Semantic-cosine ranking is now pure Swift
        // (`VectorCosine`), so the connection setup is plain PRAGMAs only.

        do {
            dbWriter = try DatabasePool(path: databaseURL.path, configuration: config)
            isReadOnly = false
            isFileBacked = true
            // Mirrors `SQLiteWikiStore.bootstrapSchema`: a FRESH db (user_version
            // 0) gets the consolidated current schema in one block; an EXISTING db
            // at any version runs the proven 38-step `if version < N` ladder
            // translated to GRDB's API. Either path stamps `user_version` to
            // `currentSchemaVersion`, so re-opening is a no-op (idempotent,
            // exactly like the `SQLiteWikiStore` store).
            //
            // `writeWithoutTransaction` (not `write`): the proven ladder commits
            // each step independently — `PRAGMA user_version = N` is stamped
            // inside each helper's `db.inTransaction(.immediate)`. If we wrapped
            // the whole migration in one outer transaction, a failure in step
            // N+1 would roll back steps 1..N (and their `user_version` bumps),
            // forcing a full restart-from-scratch on retry. The per-step commit
            // (matching `SQLiteWikiStore.withTransaction`) lets a retry resume
            // from the last successfully-stamped version.
            //
            // This deliberately replaces the prior single consolidated
            // `DatabaseMigrator`: it was unsound for a pre-existing DB (the
            // `grdb_migrations` table absence made every migration "unrun", but
            // `IF NOT EXISTS` guards cannot reproduce the data-backfill steps
            // (v18 name sanitize, v19 content_hash backfill, v20–23 graph-model
            // CAS-moves, v29 chat-kind sweep, v33→34 ref seeding) — those MUST
            // actually run once for a genuine upgrade). The ladder is PROVEN
            // (running fine in `SQLiteWikiStore` across 38 versions in
            // production); we reuse it verbatim, only translating the API calls.
            try dbWriter.writeWithoutTransaction { db in
                try migrateIfNeeded(db)
            }
            // Self-heal search indexes on open (Tantivy sidecar + chunk
            // embedding gaps). The FTS5 self-heal that ran here before #634 is
            // gone: FTS5 is dropped at v37→v38 and Tantivy is now the sole BM25
            // leg. NOT run by the read-only File Provider open.
            ensureSearchIndexesPopulated()
        } catch let error as SchemaV48MigrationError {
            throw error
        } catch {
            throw WikiStoreError.open("\(error)")
        }
    }

    /// Open the database at `readOnlyURL` as a **read-only** store, for the
    /// File Provider extension. Uses `PRAGMA query_only=ON` on a read-write
    /// handle (same design choice as `SQLiteWikiStore.init(readOnlyURL:)` — a
    /// pure read-only connection to a WAL DB can fail to create `-shm` when no
    /// writer has set it up).
    public init(readOnlyURL: URL) throws {
        sourceEmbeddingPolicy = .synchronous
        schemaV48MigrationHooks = .productionDefault
        schemaForeignKeyChecker = .productionDefault()
        appendDerivedMarkdownHooks = .productionDefault
        rendererEventIDGenerator = UUIDRendererEventIDGenerator()
        rendererEventClock = WallRendererEventClock()
        rendererWikiWakePoster = { DarwinNotifier.postRendererWikiWake(forWikiID: $0) }
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.busyMode = .timeout(5)
        // `readonly = true` opens the connection with SQLITE_OPEN_READONLY —
        // DatabasePool needs this (not just PRAGMA query_only) because
        // DatabasePool's pool setup writes WAL metadata (BEGIN IMMEDIATE)
        // which fails on a read-only file.
        config.readonly = true

        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA query_only=ON")
            try db.execute(sql: "PRAGMA synchronous=NORMAL")
            try db.execute(sql: "PRAGMA mmap_size=268435456")
            try db.execute(sql: "PRAGMA cache_size=-65536")
            try db.execute(sql: "PRAGMA temp_store=MEMORY")
        }

        // No C extension registration on read-only connections either — pure
        // Swift cosine (issue #628) reads `*_chunks.embedding` directly.

        do {
            dbWriter = try DatabasePool(path: readOnlyURL.path, configuration: config)
            isReadOnly = true
            isFileBacked = true
            // Do NOT run migrations on a read-only connection — the File
            // Provider must never author schema.
        } catch {
            throw WikiStoreError.open("\(error)")
        }
    }

    /// Open an in-memory database for tests. Runs the full migration ladder
    /// exactly like the file-backed init, but on a `DatabaseQueue` (single
    /// serialized connection). `DatabasePool` cannot back `:memory:` because it
    /// spawns independent reader connections — each `:memory:` connection is a
    /// separate empty DB. `DatabaseQueue` serializes all access through one
    /// connection, so a single in-memory DB is shared across every `read` /
    /// `write` on the store.
    ///
    /// `#if DEBUG`-gated — production never constructs a store without a
    /// file. Tests should route through `TestStoreFactory.inMemory()` rather
    /// than calling this directly (single switch point — issue #651).
    ///
    /// WAL-specific PRAGMAs are deliberately omitted: an in-memory DB has no
    /// WAL (the journal mode returns `"memory"`), and `wal_checkpoint(TRUNCATE)`
    /// errors on it — `isFileBacked` is `false` so `checkpoint()` is a no-op.
    /// The remaining PRAGMAs (`temp_store=MEMORY`, `cache_size=...`) apply
    /// unchanged.
    #if DEBUG
    public init(sourceEmbeddingPolicy: SourceEmbeddingExecutionPolicy = .synchronous) throws {
        self.sourceEmbeddingPolicy = sourceEmbeddingPolicy
        schemaV48MigrationHooks = .productionDefault
        schemaForeignKeyChecker = .productionDefault()
        appendDerivedMarkdownHooks = .productionDefault
        rendererEventIDGenerator = UUIDRendererEventIDGenerator()
        rendererEventClock = WallRendererEventClock()
        rendererWikiWakePoster = { DarwinNotifier.postRendererWikiWake(forWikiID: $0) }
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.busyMode = .timeout(5)

        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA mmap_size=268435456")
            try db.execute(sql: "PRAGMA cache_size=-65536")
            try db.execute(sql: "PRAGMA temp_store=MEMORY")
        }
        // No C extension registration — vendored scalar retired (issue #628).

        do {
            // `named: nil` opens a standalone `:memory:` database — each
            // instance is an independent empty DB (no inter-test bleed, no
            // shared cache). The GRDB 7.x entry point is
            // `init(named:configuration:)`; `init(configuration:)` does NOT
            // exist.
            dbWriter = try DatabaseQueue(named: nil, configuration: config)
            isReadOnly = false
            isFileBacked = false
            try dbWriter.writeWithoutTransaction { db in
                try migrateIfNeeded(db)
            }
            ensureSearchIndexesPopulated()
        } catch {
            throw WikiStoreError.open("\(error)")
        }
    }
    #endif

    deinit {
        checkpoint()
    }

    /// Explicitly close the database connection. After calling this, the store
    /// must not be used further. Mirrors `QueueStore.close()` /
    /// `SQLiteWikiStore.close()`.
    public func close() {
        closeLock.lock()
        defer { closeLock.unlock() }
        guard !closed else { return }
        closed = true
        checkpoint()
    }

    /// Force-checkpoint the WAL to zero length. Mirrors `QueueStore.checkpoint()`
    /// — the explicit TRUNCATE checkpoint flushes committed frames into the
    /// main file first so reopening the same file has nothing pending (avoids
    /// intermittent `SQLITE_ERROR` under CI load — #223, #234). Best-effort:
    /// errors are logged, not thrown.
    private func checkpoint() {
        // Skip checkpoint on read-only connections (DatabasePool with
        // readonly=true) and on in-memory DEBUG stores (no WAL frames to
        // checkpoint — `PRAGMA wal_checkpoint(TRUNCATE)` errors on `:memory:`,
        // generating pointless noise with no functional effect). See #651.
        guard isFileBacked, !isReadOnly else { return }
        do {
            try dbWriter.writeWithoutTransaction { db in
                if let row = try Row.fetchOne(db, sql: "PRAGMA wal_checkpoint(TRUNCATE)") {
                    let busy: Int = row["busy"]
                    if busy != 0 {
                        let log: Int = row["log"]
                        let checkpointed: Int = row["checkpointed"]
                        DebugLog.store("GRDBWikiStore WAL checkpoint busy: busy=\(busy) log=\(log) checkpointed=\(checkpointed)")
                    }
                }
            }
        } catch {
            DebugLog.store("GRDBWikiStore WAL checkpoint failed: \(error)")
        }
    }

    // MARK: - The mutate() seam (design doc §2, Approach B)

    /// Wraps a write mutation in a GRDB transaction, computes the change event
    /// from the committed result, and emits it AFTER the write returns
    /// (post-commit, outside the writer queue).
    ///
    /// **Guarantees preserved** (per design doc §2):
    /// - (a) No handler runs under the lock — `emit()` runs after
    ///   `dbWriter.write` returns, outside the serial queue.
    /// - (b) Subscribers read committed state — `dbWriter.write` commits
    ///   before returning; `emit()` is post-commit.
    /// - (d) No event on throw — `dbWriter.write` rethrows; the emit code
    ///   after it is unreachable on throw.
    ///
    /// **Nesting (c):** `mutate` IS reentrant — implemented with
    /// `unsafeReentrantWrite` + `db.inSavepoint` (see the implementation
    /// comment below), so a call from inside another `mutate` body nests as a
    /// SAVEPOINT instead of deadlocking. BUT composing public mutators this
    /// way is still FORBIDDEN for event correctness: a nested `mutate` emits
    /// its event as soon as ITS write returns — while the OUTER savepoint has
    /// not committed yet — so an outer rollback cannot suppress the already
    /// emitted inner event, and each nested mutator adds a duplicate event.
    /// Public methods that compose MUST run one top-level `mutate` whose body
    /// uses the non-emitting `*Locked` helpers (they take the in-transaction
    /// `Database` and never wrap `mutate`); the outer `mutate` is then the
    /// single emit site, and its event is emitted only after the one
    /// transaction commits (design doc Approach A).
    private final class MutationResultBox<Value> {
        var value: Value?
    }

    private func mutate<T>(
        event: (T) throws -> ResourceChangeEvent?,
        _ body: (Database) throws -> T
    ) throws -> T {
        var pending: ResourceChangeEvent?
        let result = MutationResultBox<T>()
        // Use `unsafeReentrantWrite` + `db.inSavepoint` (instead of
        // `dbWriter.write`) so that `mutate` is **truly reentrant**: when called
        // from inside `withTransaction` (which already opened a write on the
        // serial queue), `unsafeReentrantWrite` runs inline (GRDB Case 2) and
        // `inSavepoint` nests as a SAVEPOINT — no reentrance trap, no "cannot
        // start a transaction within a transaction". When called standalone
        // (the common case), `unsafeReentrantWrite` dispatches normally (GRDB
        // Case 1) and `inSavepoint` opens its own IMMEDIATE transaction. The
        // event is computed inside the transaction (committed state) and
        // emitted after the write returns.
        try dbWriter.unsafeReentrantWrite { db in
            try db.inSavepoint {
                let r = try body(db)
                result.value = r
                // Compute the event inside the transaction (committed state).
                pending = DebugLog.trying("processEvent", operation: { try event(r) })
                return .commit
            }
        }
        // Post-commit: emit outside the writer queue.
        if let pending {
            eventBus?.emit(pending)
        }
        switch result.value {
        case .some(let value): return value
        case .none: throw WikiStoreError.unexpected("mutation completed without a result")
        }
    }

    private func mutateBatch<T>(
        events: (T) throws -> [ResourceChangeEvent],
        _ body: (Database) throws -> T
    ) throws -> T {
        var pending: [ResourceChangeEvent] = []
        let result = MutationResultBox<T>()
        try dbWriter.unsafeReentrantWrite { db in
            try db.inSavepoint {
                let value = try body(db)
                result.value = value
                pending = try events(value)
                return .commit
            }
        }
        for event in pending {
            eventBus?.emit(event)
        }
        switch result.value {
        case .some(let value): return value
        case .none: throw WikiStoreError.unexpected("batch mutation completed without a result")
        }
    }

    /// Build a `ResourceChangeEvent` for a local mutation. `seq` is stamped by
    /// the bus on emit; `wikiID` comes from the bus (or "" when nil, e.g.
    /// `wikictl`). Mirrors `SQLiteWikiStore.localEvent`.
    private func localEvent(
        _ kind: ResourceKind, id: String, change: ChangeKind
    ) -> ResourceChangeEvent {
        ResourceChangeEvent(wikiID: wikiID, kind: kind, id: id, change: change)
    }

    // MARK: - Migrations

    /// The schema-bootstrap entry point — the GRDB equivalent of
    /// `SQLiteWikiStore.bootstrapSchema`. Reads `PRAGMA user_version` and:
    /// - **Fresh DB (version == 0):** runs `createFreshSchema(on:)` (the
    ///   full current schema in one consolidated block) and stamps
    ///   `user_version = currentSchemaVersion`. The fresh path skips the
    ///   historical create→rename→drop churn of the ladder, exactly as
    ///   `createFreshSchemaV20()` does.
    /// - **Existing DB (version >= 1):** runs `migrate(from:in:)`, the proven
    ///   `if version < N` ladder translated to GRDB's API. Each step
    ///   is guarded so a re-open at the same version (the steady-state case
    ///   for a store that's already migrated) is a no-op; genuine upgrades run
    ///   only the steps they owe.
    ///
    /// Both paths end at `user_version = currentSchemaVersion`, so the
    /// File Provider's read-only handle to the same WAL file never sees a
    /// half-migrated schema.
    ///
    /// `"PRAGMA user_version"` returns an `Int32` (SQLite pragma scalar). GRDB
    /// binds it as `Int` directly — `Int.fetchOne` avoids the
    /// `queryScalarText`→`Int(...) ?? 0` round-trip used by `SQLiteWikiStore`.
    private func migrateIfNeeded(_ db: Database) throws {
        let version = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
        guard version < Self.currentSchemaVersion else { return }
        if version == 0 {
            // Fresh DB: create the complete current schema in one block, then stamp.
            try Self.createFreshSchema(on: db)
            try db.execute(sql: "PRAGMA user_version = \(Self.currentSchemaVersion);")
            return
        }
        // Existing DB: run the stepwise ladder (data-preserving). A rewind-of-
        // select steps never runs for a genuinely-current DB (the early-return
        // `guard` above fired).
        var v = version
        try migrate(from: &v, in: db)
        // SQLite drops a table's triggers with the table. A later step that
        // rebuilds a covered table (create, copy, drop, rename) would silently
        // stop the change revision for it, so re-create any missing trigger
        // after every ladder run. Idempotent (`IF NOT EXISTS`).
        try db.inTransaction(.immediate) {
            try Self.createChangeRevisionV57(in: db)
            return .commit
        }
    }

    /// The stepwise, idempotent migration ladder keyed on `PRAGMA user_version`.
    ///
    /// This is a faithful, line-by-line translation of
    /// `SQLiteWikiStore.migrate(from:)` to GRDB's API. Every SQL statement is
    /// preserved verbatim — the ladder is PROVEN (running in production across
    /// 37 schema versions); only the API calls change:
    /// - `exec(sql)` → `db.execute(sql: sql)`
    /// - `statement(sql)` + `bind(x, at: n)` + `step()` →
    ///   `db.execute(sql: sql, arguments: [x])` (one-shot; GRDB caches
    ///   prepared statements internally, no manual reset needed)
    /// - cursor `while try select.step()` loops → `Row.fetchAll(db, sql:)` into
    ///   a Swift array first (the SQLite statement discipline forbids stepping a
    ///   cursor at `SQLITE_ROW` across other operations on the same connection;
    ///   materializing first is the documented workaround, and GRDB's
    ///   `Row.fetchAll` does this by construction)
    /// - `withTransaction` → `db.inTransaction(.immediate)` (BEGIN IMMEDIATE →
    ///   savepoint nesting via `db.execute(sql: "SAVEPOINT …")` is automatic
    ///   in GRDB when nesting `inTransaction`, see `Database.inTransaction`)
    /// - `queryScalarText` COUNT checks → `Int.fetchOne(db, sql:) ?? 0`
    ///
    /// **Do not collapse these steps.** Each performs irreversible data
    /// migrations (renames, column adds, table rebuilds, content-addressed
    /// CAS-moves) that databases at every intermediate version depend on running
    /// in order. The `if version < N` guards keep a re-open idempotent.
    private func migrate(from version: inout Int, in db: Database) throws {
        // PRE-FLIGHT (issue: FTS5 desync blocks the ladder). Drop the dead FTS5
        // objects BEFORE any step runs, not at v37→v38 where the drop used to
        // live.
        //
        // `pages_fts` is an external-content FTS5 index over `pages`. Its
        // `pages_fts_au` trigger issues an FTS `'delete'` with the OLD row
        // values; when the index rows do not match the content table, FTS5
        // raises `SQLITE_CORRUPT` ("database disk image is malformed") — even
        // though `PRAGMA integrity_check` says `ok` and no page content is
        // damaged. Before #634 an on-open `rebuildFTS()` resynced the index and
        // hid the desync; #634 removed that rebuild but left this v13 step
        // creating the triggers and the v37→v38 step dropping them, so every
        // ladder step BETWEEN those two now runs with a live, unrepaired
        // trigger. Any such step that writes `pages` dies, the `user_version`
        // stamp never lands, and the wiki is unopenable — `migrateV22ToV23`
        // (the `[[…]]` canonicalize sweep) is the one that fires in practice.
        //
        // Dropping first is safe and loses nothing: post-#634 Tantivy is the
        // sole BM25 leg and NOTHING reads these tables — the v37→v38 step would
        // drop them a few steps later anyway. All statements are `IF EXISTS`,
        // so this is a no-op for a DB that never had them. The v12→v13 step
        // below no longer re-creates them, which is what keeps a DB entering
        // the ladder below v13 FTS-free the whole way up.
        try Self.dropFTS5TablesAndTriggers(in: db)

        // Step 0 → 1: the original v0 schema — pages, the unique slug index,
        // attachments, page_links. UNCHANGED from the v0 cut.
        if version < 1 {
            try db.execute(sql: """
            CREATE TABLE pages (
                id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                slug TEXT NOT NULL,
                body_markdown TEXT NOT NULL DEFAULT '',
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                version INTEGER NOT NULL DEFAULT 1
            );
            """)
            try db.execute(sql: "CREATE UNIQUE INDEX pages_slug_unique ON pages(slug);")
            try db.execute(sql: """
            CREATE TABLE attachments (
                id TEXT PRIMARY KEY,
                page_id TEXT,
                filename TEXT NOT NULL,
                mime_type TEXT,
                data BLOB NOT NULL,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                version INTEGER NOT NULL DEFAULT 1,
                FOREIGN KEY(page_id) REFERENCES pages(id)
            );
            """)
            try db.execute(sql: """
            CREATE TABLE page_links (
                from_page_id TEXT NOT NULL,
                to_page_id TEXT NOT NULL,
                link_text TEXT NOT NULL,
                PRIMARY KEY (from_page_id, to_page_id),
                FOREIGN KEY(from_page_id) REFERENCES pages(id),
                FOREIGN KEY(to_page_id) REFERENCES pages(id)
            );
            """)
            try db.execute(sql: "PRAGMA user_version = 1;")
            version = 1
        }

        // Step 1 → 2 (Phase 5): the `ingested_files` table holds verbatim
        // dropped files — raw bytes + metadata, a NEW object kind, NOT tied to
        // a page (so it does NOT reuse `attachments`, which has a `page_id` FK).
        // Stored and served byte-for-byte; surfaced read-only under the
        // `sources/` tree.
        if version < 2 {
            try db.execute(sql: """
            CREATE TABLE ingested_files (
                id TEXT PRIMARY KEY,
                filename TEXT NOT NULL,
                ext TEXT NOT NULL DEFAULT '',
                mime_type TEXT,
                byte_size INTEGER NOT NULL,
                content BLOB NOT NULL,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                version INTEGER NOT NULL DEFAULT 1
            );
            """)
            try db.execute(sql: "CREATE INDEX ingested_files_created ON ingested_files(created_at);")
            try db.execute(sql: "PRAGMA user_version = 2;")
            version = 2
        }

        // Step 2 → 3: the singleton `system_prompt` table — the user-editable
        // "system prompt" document the managing agent reads each run,
        // projected read-only at the wiki root as `CLAUDE.md` AND `AGENTS.md`.
        // One row, pinned to `id = 1` by a CHECK so there can only ever be one.
        // Seeded with `SystemPrompt.defaultBody` so the document exists from
        // day one.
        if version < 3 {
            try db.execute(sql: """
            CREATE TABLE system_prompt (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                body_markdown TEXT NOT NULL DEFAULT '',
                updated_at REAL NOT NULL,
                version INTEGER NOT NULL DEFAULT 1
            );
            """)
            // Seed the singleton via a bound statement (the default body has
            // quotes/newlines — never interpolate it into the DDL string).
            try db.execute(sql: """
            INSERT INTO system_prompt (id, body_markdown, updated_at, version)
            VALUES (1, ?, ?, 1);
            """, arguments: [SystemPrompt.defaultBody, Date().timeIntervalSince1970])
            try db.execute(sql: "PRAGMA user_version = 3;")
            version = 3
        }

        // Step 3 → 4 (Phase B): the append-only `log` table — one ULID-keyed
        // row per agent operation (an ingest, a query, a lint). `id` is a ULID
        // so it sorts == chronological; `ts` carries the wall-clock time the
        // row was appended; `note` is optional. NOT a singleton: each
        // `wikictl log append` INSERTs a fresh row. Projected read-only at the
        // root as `log.md`.
        if version < 4 {
            try db.execute(sql: """
            CREATE TABLE log (
                id TEXT PRIMARY KEY,
                ts REAL NOT NULL,
                kind TEXT NOT NULL,
                title TEXT NOT NULL,
                note TEXT
            );
            """)
            try db.execute(sql: "PRAGMA user_version = 4;")
            version = 4
        }

        // Step 4 → 5 (Phase B): the singleton `wiki_index` table — the curated
        // catalog document the managing agent rewrites wholesale on each ingest,
        // projected read-only at the root as `index.md`. Modeled EXACTLY on
        // `system_prompt` (v2→3): one row pinned to `id = 1` by a CHECK, a
        // `version` bumped on every write, seeded with
        // `WikiIndex.defaultBody` so the document exists from day one.
        if version < 5 {
            try db.execute(sql: """
            CREATE TABLE wiki_index (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                body_markdown TEXT NOT NULL DEFAULT '',
                updated_at REAL NOT NULL,
                version INTEGER NOT NULL DEFAULT 1
            );
            """)
            // Seed the singleton via a bound statement (the default body has
            // newlines — never interpolate it into the DDL string).
            try db.execute(sql: """
            INSERT INTO wiki_index (id, body_markdown, updated_at, version)
            VALUES (1, ?, ?, 1);
            """, arguments: [WikiIndex.defaultBody, Date().timeIntervalSince1970])
            try db.execute(sql: "PRAGMA user_version = 5;")
            version = 5
        }

        // Step 5 → 6: record WHICH ingested files the agent has actually
        // summarized into the wiki. `ingested_at` stays NULL until the agent
        // finishes an ingest and stamps it via `wikictl log append --kind
        // ingest --source <id>`. The UI's "Processed" badge reads this
        // deterministic flag instead of fuzzy-matching the agent's free-text
        // log titles (which the agent is free to phrase however it likes, so
        // the match silently failed).
        if version < 6 {
            try db.execute(sql: "ALTER TABLE ingested_files ADD COLUMN ingested_at REAL;")
            try db.execute(sql: "PRAGMA user_version = 6;")
            version = 6
        }

        // v6 → v7: page embeddings for semantic search.
        // The BLOB holds 512 × Float32 (2048 bytes) from the original
        // embedding model. ON DELETE CASCADE mirrors the v0 attachment FK:
        // removing a page removes its embedding.
        if version < 7 {
            try db.execute(sql: """
            CREATE TABLE page_embeddings (
                page_id TEXT PRIMARY KEY REFERENCES pages(id) ON DELETE CASCADE,
                embedding BLOB NOT NULL
            );
            """)
            try db.execute(sql: "PRAGMA user_version = 7;")
            version = 7
        }

        // v7 → v8: append-only version chain for processed markdown.
        // Full-text snapshots (never deltas). ULID-sorted: MAX(id) == HEAD.
        // ON DELETE CASCADE so removing a file cleans up its version chain.
        // Migration is additive; no backfill — versions are seeded lazily.
        if version < 8 {
            try db.execute(sql: """
            CREATE TABLE file_markdown_versions (
                id          TEXT PRIMARY KEY,
                file_id     TEXT NOT NULL REFERENCES ingested_files(id) ON DELETE CASCADE,
                parent_id   TEXT,
                content     TEXT NOT NULL,
                origin      TEXT NOT NULL,
                note        TEXT,
                created_at  REAL NOT NULL
            );
            """)
            try db.execute(sql: """
            CREATE INDEX file_markdown_versions_file
                ON file_markdown_versions(file_id, id);
            """)
            try db.execute(sql: "PRAGMA user_version = 8;")
            version = 8
        }

        // v8 → v9: provenance for files ingested from Zotero. Two nullable TEXT
        // columns capture the parent library item at ingest time so the detail
        // view can show "From Zotero: <title>" and link back without re-hitting
        // the API (the item could be renamed/deleted between ingest and view).
        // NULL for drag-drop / URL / folder-import (no Zotero provenance).
        if version < 9 {
            try db.execute(sql: "ALTER TABLE ingested_files ADD COLUMN zotero_item_key TEXT;")
            try db.execute(sql: "ALTER TABLE ingested_files ADD COLUMN zotero_item_title TEXT;")
            try db.execute(sql: "PRAGMA user_version = 9;")
            version = 9
        }

        // v9 → v10: rename "ingested file" → "source" throughout. The main
        // table becomes `sources`; the processed-markdown version chain
        // becomes `source_markdown_versions`. A new `display_name` column
        // defaults to the original filename. `source_links` records
        // [[source:…]] references from wiki pages (mirrors `page_links` but
        // FKs to `sources(id)`).
        // SQLite's ALTER TABLE RENAME TO automatically updates FK references
        // in `source_markdown_versions.file_id` to point to `sources(id)`.
        if version < 10 {
            try db.execute(sql: "ALTER TABLE ingested_files RENAME TO sources;")
            try db.execute(sql: "ALTER TABLE sources ADD COLUMN display_name TEXT;")
            try db.execute(sql: "UPDATE sources SET display_name = filename;")
            try db.execute(sql: "ALTER TABLE file_markdown_versions RENAME TO source_markdown_versions;")
            try db.execute(sql: """
            CREATE TABLE source_links (
                from_page_id TEXT NOT NULL REFERENCES pages(id),
                to_source_id TEXT NOT NULL REFERENCES sources(id),
                link_text    TEXT NOT NULL,
                PRIMARY KEY (from_page_id, to_source_id)
            );
            """)
            try db.execute(sql: "PRAGMA user_version = 10;")
            version = 10
        }

        // v10 → v11: add ON DELETE CASCADE to source_links.to_source_id.
        // SQLite cannot ALTER an FK constraint in place, so rebuild the table
        // (rename old → create new with the cascade → copy rows → drop old).
        // source_links is a leaf join table (nothing FKs to it), so the rename
        // is safe. The rebuild is data-preserving for DBs that already have
        // Phase B rows, and a no-op rebuild on empty ones. Mirrors the cascade
        // already on source_markdown_versions (v8).
        if version < 11 {
            try db.execute(sql: "ALTER TABLE source_links RENAME TO source_links_v10;")
            try db.execute(sql: """
            CREATE TABLE source_links (
                from_page_id TEXT NOT NULL REFERENCES pages(id),
                to_source_id TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
                link_text    TEXT NOT NULL,
                PRIMARY KEY (from_page_id, to_source_id)
            );
            """)
            try db.execute(sql: """
            INSERT INTO source_links (from_page_id, to_source_id, link_text)
            SELECT from_page_id, to_source_id, link_text FROM source_links_v10;
            """)
            try db.execute(sql: "DROP TABLE source_links_v10;")
            try db.execute(sql: "PRAGMA user_version = 11;")
            version = 11
        }

        // v11 → v12: source embeddings for semantic source search.
        // Mirrors page_embeddings (v7). ON DELETE CASCADE:
        // removing a source removes its embedding. FK target is sources(id)
        // (renamed from ingested_files in v10). `foreign_keys=ON` is set in
        // the configuration block.
        if version < 12 {
            try db.execute(sql: """
            CREATE TABLE source_embeddings (
                source_id TEXT PRIMARY KEY REFERENCES sources(id) ON DELETE CASCADE,
                embedding BLOB NOT NULL
            );
            """)
            try db.execute(sql: "PRAGMA user_version = 12;")
            version = 12
        }

        // v12 → v13: FTS5/BM25 full-text search over title + body.
        // HISTORICAL: this step shipped FTS5 (phase 1 of the original search
        // stack). #634 dropped FTS5 — the ladder's pre-flight `DROP`s these
        // tables + triggers on existing DBs, and `createFreshSchema` never
        // creates them. The prose below describes the historical
        // intent — FTS5 is GONE post-#634 (Tantivy is the sole BM25 leg), and
        // the semantic cosine leg is now Swift-side (`VectorCosine`,
        // issue #628). `RankFusion.rrf` fuses the two legs unchanged.
        //
        // PAGES: body (body_markdown) is inline on `pages`, so use
        // external-content FTS5 keyed on pages.rowid, maintained by AFTER
        // INSERT/UPDATE/DELETE triggers. This needs NO changes to the
        // page-write path — createPage / updatePage / deletePage already write
        // `pages`, so the triggers fire. Existing rows were backfilled lazily by
        // the (now-removed) `rebuildFTS()` via the FTS5 'rebuild' command; new
        // rows indexed immediately.
        //
        // SOURCES: body is the HEAD of the version chain
        // (source_markdown_versions), NOT inline on `sources`, so we index a
        // sidecar `source_search` — one row per source holding the current
        // title + head body — maintained by appendProcessedMarkdown /
        // renameSource via upsertSourceSearch(). The trigger kept sources_fts
        // in sync; deleting a source cascaded to source_search (FK ON DELETE
        // CASCADE) whose trigger removed the FTS row.
        //
        // POST-#634 the FTS5 half of this step is GONE (it used to create
        // `pages_fts` / `sources_fts` + their six AFTER INSERT/UPDATE/DELETE
        // triggers here). Creating them was not merely wasted work — it was
        // actively harmful: a freshly-created external-content FTS5 index is
        // EMPTY, so the first later ladder step to write `pages` fires
        // `pages_fts_au`, whose FTS `'delete'` finds no matching index row and
        // raises `SQLITE_CORRUPT`. The `rebuildFTS()` that used to backfill the
        // index right after this step went away with #634, so a DB entering the
        // ladder at v12 or below would break exactly like the already-desynced
        // v17/v22 DBs this fix targets. `createChatSearchTables` had its
        // `chats_fts` half removed for the same reason; this is that change
        // applied to the pages/sources half.
        //
        // What remains is `source_search`, which is NOT derived FTS state: it
        // is an ordinary content sidecar still written by `upsertSourceSearch`
        // / `renameSource`, so it must keep being created here.
        if version < 13 {
            try db.execute(sql: """
            CREATE TABLE source_search (
                source_id TEXT PRIMARY KEY REFERENCES sources(id) ON DELETE CASCADE,
                title     TEXT NOT NULL,
                body      TEXT NOT NULL
            );
            """)
            try db.execute(sql: "PRAGMA user_version = 13;")
            version = 13
        }

        // v13 → v14: per-chunk embeddings (RAG-style). Replaces the old
        // one-embedding-per-document model (`page_embeddings`,
        // `source_embeddings`) with one embedding BLOB per text chunk, so a
        // query can match the single best passage of a large document
        // (best-chunk-per-doc ranking) instead of a blurry document centroid.
        // Chunking keeps each embedding input small and preserves passages.
        //
        // FK ON DELETE CASCADE: deleting a page/source removes its chunks. The
        // semantic query ranks by each document's best-matching chunk (Swift-side
        // dot product over the L2-normalized BLOBs — `VectorCosine`,
        // issue #628).
        if version < 14 {
            try db.execute(sql: """
            CREATE TABLE page_chunks (
                page_id TEXT NOT NULL REFERENCES pages(id) ON DELETE CASCADE,
                chunk_idx INTEGER NOT NULL,
                embedding BLOB NOT NULL,
                PRIMARY KEY (page_id, chunk_idx)
            ) WITHOUT ROWID;
            """)
            try db.execute(sql: """
            CREATE TABLE source_chunks (
                source_id TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
                chunk_idx INTEGER NOT NULL,
                embedding BLOB NOT NULL,
                PRIMARY KEY (source_id, chunk_idx)
            ) WITHOUT ROWID;
            """)
            // The old single-embedding tables are superseded and unused after
            // v14.
            try db.execute(sql: "DROP TABLE IF EXISTS page_embeddings;")
            try db.execute(sql: "DROP TABLE IF EXISTS source_embeddings;")
            try db.execute(sql: "PRAGMA user_version = 14;")
            version = 14
        }

        if version < 15 {
            try db.execute(sql: """
            CREATE TABLE embedding_meta (
                id INTEGER PRIMARY KEY CHECK(id = 1),
                embedder TEXT NOT NULL
            );
            """)
            try db.execute(sql: "INSERT INTO embedding_meta(id, embedder) VALUES (1, 'nlembedding-512');")
            try db.execute(sql: "PRAGMA user_version = 15;")
            version = 15
        }

        if version < 16 {
            try db.execute(sql: """
            CREATE TABLE view_nodes (
                id            TEXT PRIMARY KEY,
                parent_id     TEXT REFERENCES view_nodes(id) ON DELETE CASCADE,
                position      INTEGER NOT NULL DEFAULT 0,
                kind          TEXT NOT NULL,
                label         TEXT,
                target_id     TEXT
            );
            """)
            try db.execute(sql: "CREATE INDEX view_nodes_parent ON view_nodes(parent_id, position);")
            try db.execute(sql: "PRAGMA user_version = 16;")
            version = 16
        }

        if version < 17 {
            // Rename view_nodes → bookmark_nodes.
            try db.execute(sql: "ALTER TABLE view_nodes RENAME TO bookmark_nodes;")
            try db.execute(sql: "DROP INDEX IF EXISTS view_nodes_parent;")
            try db.execute(sql: "CREATE INDEX bookmark_nodes_parent ON bookmark_nodes(parent_id, position);")
            try db.execute(sql: "PRAGMA user_version = 17;")
            version = 17
        }

        // Step 17 → 18: one-time CONTENT fix, no schema change — sanitize
        // unlinkable characters out of page titles and source display names
        // (`|`, `[`/`]`, leading `#` — see WikiNameRules; those break the
        // `[[wiki-link]]` grammar with no escape, so such names could never be
        // linked/cited). New writes are sanitized at the store boundary from
        // v18 on; this sweeps rows that predate the rule. Nothing referenced
        // the dirty names (they were unlinkable), so no link rewriting is
        // needed. Versions bump so the File Provider re-syncs; FTS/embeddings
        // refresh on the row's next save (staleness only for renamed rows).
        if version < 18 {
            try sanitizeStoredNames(in: db)
            try db.execute(sql: "PRAGMA user_version = 18;")
            version = 18
        }

        // Step 18 → 19: add content_hash for duplicate-content detection at
        // addSource time (issue #126). Backfilled here so existing rows are
        // immediately eligible for dedup matching against newly-added sources.
        // Column/index existence is checked first: a db built by the fresh-schema
        // fast path (which already includes content_hash) and then rewound to an
        // older `user_version` for ladder testing would otherwise hit "duplicate
        // column name" here.
        if version < 19 {
            let hasColumn = try Self.hasColumn("content_hash", on: "sources", in: db)
            if !hasColumn {
                try db.execute(sql: "ALTER TABLE sources ADD COLUMN content_hash TEXT;")
            }
            let hasIndex = try Self.hasIndex("sources_content_hash", in: db)
            if !hasIndex {
                try db.execute(sql: "CREATE INDEX sources_content_hash ON sources(content_hash);")
            }
            try Self.backfillContentHashes(in: db)
            try db.execute(sql: "PRAGMA user_version = 19;")
            version = 19
        }

        // ---- v19 → v37: graph-model phases + chat + workspaces (data
        // migrations that must run for a genuine upgrade). Each helper below
        // is a faithful translation of the SQLiteWikiStore counterpart. ----

        if version < 20 {
            try Self.migrateV19ToV20(in: db)
            try db.execute(sql: "PRAGMA user_version = 20;")
            version = 20
        }

        if version < 21 {
            try Self.migrateV20ToV21(in: db)
            try db.execute(sql: "PRAGMA user_version = 21;")
            version = 21
        }

        if version < 22 {
            try Self.migrateV21ToV22(in: db)
            try db.execute(sql: "PRAGMA user_version = 22;")
            version = 22
        }

        if version < 23 {
            try migrateV22ToV23(in: db)
            try db.execute(sql: "PRAGMA user_version = 23;")
            version = 23
        }

        // Step 23 → 25 (issue #119 phase 1): persisted chat history — `chats` +
        // `chat_messages`. Purely additive. `IF NOT EXISTS` — a no-op on a DB
        // that already has them. (v24 is a reserved slot, never stamped; the
        // smv.content drop is appended as v26 below so DBs already at v25 run
        // it.)
        if version < 25 {
            try Self.createChatTablesV23(in: db)
            try db.execute(sql: "PRAGMA user_version = 25;")
            version = 25
        }

        // Step 25 → 26 (graph-model Phase 2 close-out): drop the now-dead
        // `source_markdown_versions.content` column. Post-v21 every derived-
        // markdown row is content-addressed in `blobs` (the inline column was
        // `''` and unread), so finishing the CAS-only model removes it
        // entirely. Appended at the TOP — not inserted at the reserved v24
        // slot — because a DB already at v25 would skip a
        // `version < 24` step; the drop must be the newest version to run on
        // every existing DB. Idempotent: a no-op where the column is already
        // gone (fresh DBs never create it). Without this, the store's
        // blob-only readers throw `no such column: smv.content` against a
        // column-less DB — the bug that left byteless podcast transcripts
        // projecting as empty `.md` files.
        if version < 26 {
            let hasSMVContent = try Self.hasColumn("content", on: "source_markdown_versions", in: db)
            if hasSMVContent {
                try db.execute(sql: "ALTER TABLE source_markdown_versions DROP COLUMN content;")
            }
            try db.execute(sql: "PRAGMA user_version = 26;")
            version = 26
        }

        // Step 26 → 27 (issue #242): add `created_at`/`updated_at` to
        // `bookmark_nodes` so the UI can show "date added"/"date updated"
        // (companion sort/filter in #241). Additive ALTER (NOT NULL DEFAULT 0),
        // then backfill every existing row to `now` — legacy nodes have no
        // recorded creation time, so migration time is the best available proxy
        // (and on a brand-new DB forced through the ladder there are no rows).
        // Column defs match the fresh-path CREATE TABLE byte-for-byte. 
        // Idempotent: pragma_table_info-guarded so a rewound-for-testing DB
        // stamps v27 without re-adding the columns.
        if version < 27 {
            // `bookmark_nodes` is created at v16, so any DB that reached here
            // through the real ladder already has it. But hand-crafted test
            // fixtures (e.g. a minimal v19 DB with only `sources`) may be
            // stamped at ≥16 without the table — skip the column work in that
            // case rather than crash mid-migration. There's nothing to backfill
            // when the table is absent.
            let tableExists = try Self.tableExists("bookmark_nodes", in: db)
            if tableExists {
                let hasCreatedAt = try Self.hasColumn("created_at", on: "bookmark_nodes", in: db)
                if !hasCreatedAt {
                    try db.execute(sql: "ALTER TABLE bookmark_nodes ADD COLUMN created_at REAL NOT NULL DEFAULT 0;")
                    try db.execute(sql: "ALTER TABLE bookmark_nodes ADD COLUMN updated_at REAL NOT NULL DEFAULT 0;")
                    let now = Date().timeIntervalSince1970
                    try db.execute(sql: "UPDATE bookmark_nodes SET created_at = \(now), updated_at = \(now);")
                }
            }
            try db.execute(sql: "PRAGMA user_version = 27;")
            version = 27
        }

        // Step 27 → 28 (issue #245): semantic + FTS search over chats. Adds
        // `chat_chunks` (per-chunk cosine embeddings) + the `chat_search` FTS
        // sidecar + `chats_fts` external-content index, mirroring the existing
        // pages/sources search pipeline. Purely additive (`IF NOT EXISTS`); a
        // brand-new DB forced through the ladder has no chat rows to index.
        if version < 28 {
            try Self.createChatSearchTables(in: db)
            try db.execute(sql: "PRAGMA user_version = 28;")
            version = 28
        }

        // Step 28 → 29 (remove-readonly-chat-mode): data-only sweep — the
        // read-only Ask chat mode is deleted; every chat is now write-capable
        // (`.edit`). Rewrite any legacy `kind = 'ask'` rows to `'edit'` so the
        // single-case `ChatKind` enum decodes them. No schema change —
        // `user_version=29` is only a run-once guard (the v23 precedent). A
        // fresh DB has no chat rows, so the UPDATE is a no-op there.
        if version < 29 {
            try Self.migrateV28ToV29(in: db)
            try db.execute(sql: "PRAGMA user_version = 29;")
            version = 29
        }

        // Step 29 → 30 (W0 — page versioning, PR #312): adds the
        // `page_versions` table (append-only, blob-backed page body chain),
        // rebuilds `refs` to drop the `owner_id REFERENCES sources(id)` FK
        // (replaced by a CHECK on `kind` so `page-content` refs can use a page
        // id as `owner_id`), and seeds one root version per existing page
        // (blob of current body_markdown). No ref rows are written for the root
        // versions — the default-active rule (no ref → head is MAX(id)) means
        // main tracks latest, exactly like sources did at v20.
        if version < 30 {
            try migrateV29ToV30(in: db)
            try db.execute(sql: "PRAGMA user_version = 30;")
            version = 30
        }

        // Step 30 → 31 (W1 — workspaces, PR #312): creates the `workspaces` +
        // `workspace_refs` tables for multi-writer ingestion isolation. Purely
        // additive (`IF NOT EXISTS`); no existing data to backfill.
        if version < 31 {
            try Self.createWorkspacesV31(in: db)
            try db.execute(sql: "PRAGMA user_version = 31;")
            version = 31
        }

        // Step 31 → 32 (W3 — conflict resolution, PR #312): creates the
        // `workspace_conflicts` table for persisting per-page conflict
        // details when a workspace is parked as `conflicted`. Purely
        // additive.
        if version < 32 {
            try Self.createWorkspaceConflictsV32(in: db)
            try db.execute(sql: "PRAGMA user_version = 32;")
            version = 32
        }

        // Step 32 → 33 (#131 — provenance frontmatter): adds `created_by` and
        // `last_edited_by` nullable text columns to `pages` (agent/model
        // attribution), and a `technique` nullable text column to
        // `source_markdown_versions` (which extraction backend produced it).
        // All additive — existing rows get NULL, which the frontmatter layer
        // treats as "unknown" and omits.
        if version < 33 {
            try Self.migrateV32ToV33(in: db)
            try db.execute(sql: "PRAGMA user_version = 33;")
            version = 33
        }

        // Step 33 → 34 (#multi-writer-hardening Phase 3 — head-ref invariant):
        // backfills a `page-content` ref for every page that lacks one, and
        // seeds a root version for pages that have none (agent-created pages
        // via blind `wikictl page add` never created a version row). After
        // v34, every page has an explicit ref → the MAX(id) fallback in
        // `pageHeadVersionIDLocked` is dead code for migrated data.
        if version < 34 {
            try migrateV33ToV34(in: db)
            try db.execute(sql: "PRAGMA user_version = 34;")
            version = 34
        }

        // Step 34 → 35 (#multi-writer-hardening Phase 5 — created-page
        // staging): Rebuilds `workspace_refs` to make `version_id` nullable
        // and add `blob_hash` + `title` columns. SQLite cannot ALTER TABLE to
        // relax a NOT NULL constraint, so a table rebuild
        // (CREATE-INSERT-DROP-RENAME) is required. Existing rows are preserved
        // with their original `version_id` values; new `blob_hash`/`title`
        // columns are NULL.
        if version < 35 {
            try Self.migrateV34ToV35(in: db)
            try db.execute(sql: "PRAGMA user_version = 35;")
            version = 35
        }

        // Step 35 → 36 (issue #411 — chat summary): adds nullable `summary`
        // and `summary_at` columns to `chats` so the sidebar can show a
        // one-line summary of the model's first response. Simple ALTER — no
        // table rebuild needed for nullable columns.
        if version < 36 {
            try Self.migrateV35ToV36(in: db)
            try db.execute(sql: "PRAGMA user_version = 36;")
            version = 36
        }

        // Step 36 → 37 (issue #477 — wiki metadata): creates a
        // `wiki_metadata` key-value table for persisting one-time work flags
        // (e.g. the link-reconcile version) so they survive model recreation
        // between launches. Purely additive — `CREATE TABLE IF NOT EXISTS`.
        if version < 37 {
            try Self.createWikiMetadataTable(in: db)
            try db.execute(sql: "PRAGMA user_version = 37;")
            version = 37
        }

        // Step 37 → 38 (issue #634 — drop FTS5): Tantivy is now the sole BM25
        // search path (PR #649 routed all the FTS5-only call sites through the
        // Tantivy `bm25Leg` seam; the FTS5 leg is no longer queried at all).
        // The external-content virtual tables + their AFTER INSERT/UPDATE/DELETE
        // sync triggers are derived data — dropping them loses nothing, the
        // Tantivy sidecar rebuilds independently, and the `source_search` /
        // `chat_search` content sidecars are kept as ordinary tables (still
        // written by `upsertSourceSearch`/`upsertChatSearch` — harmless orphans
        // now that no FTS5 reader remains). `DROP TABLE IF EXISTS` /
        // `DROP TRIGGER IF EXISTS` so a fresh-DB forced through the ladder (which
        // never created them at v13/v28) is a no-op. Mirrors the SQLiteWikiStore
        // ladder's v37→v38 step.
        //
        // In practice this is now a NO-OP: the ladder's pre-flight already ran
        // the same drop before step 1, because a desynced `pages_fts` made the
        // steps between v13 and here unrunnable (see the pre-flight comment).
        // It is kept so the step keeps its historical shape and so the version
        // stamp still lands, and because it is the catch-all fallback's drop
        // too — do NOT delete it.
        if version < 38 {
            try Self.dropFTS5TablesAndTriggers(in: db)
            try db.execute(sql: "PRAGMA user_version = 38;")
            version = 38
        }

        // Step 38 → 39 (page provenance — #page-provenance): forward-only
        // bump. The write-path change (route `updatePage` CAS-off through
        // `appendPageVersionLocked`, swap `legacyImportAgentID → ensureAgent`)
        // is what guarantees correctness for NEW saves; this step is the
        // explicit `user_version` bump so existing v38 DBs re-open as v39 and
        // a fresh DB lands at v39. NO backfill — pre-v39 page activities stay
        // on the shared `legacy-import` agent (degraded, same as today); the
        // `pageOrigin(pageID:)` read accessor degrades `agentName` to
        // `"unknown"` and `agentKind` to `"software"` for those rows. A
        // future, guarded, irreversible backfill can repoint historical
        // `activity.agent_id` from `last_edited_by` behind a `wiki_metadata`
        // flag (#page-provenance §5.2 — Phase C, deferred).
        //
        // ⚠ LOAD-BEARING ordering: this step MUST precede the catch-all
        // fallback immediately below. The fallback's guard is keyed on
        // `currentSchemaVersion`, so once this constant is bumped it
        // short-circuits: it re-runs `dropFTS5TablesAndTriggers` (harmless —
        // `DROP … IF EXISTS`) and stamps `user_version`, executing NONE
        // of any new step above it. Any new migration work belongs in its
        // own guarded `if version < N { … }` rung above this block (before
        // the fallback), never as an unguarded sibling after it.
        if version < 39 {
            try db.execute(sql: "PRAGMA user_version = 39;")
            version = 39
        }

        // Step 39 → 40 (chat-message summary, plans/chat-summary.md): adds
        // nullable summary columns to `chat_messages` so each assistant message
        // can carry a cached one-line summary. Mirrors `migrateV35ToV36`
        // (issue #411): guarded `tableColumnInfo` column-presence check +
        // `db.inTransaction(.immediate)` + `ALTER TABLE ADD COLUMN`. The columns
        // are nullable so the migration is a pure schema change with no backfill
        // — pre-feature rows surface as `summary = NULL` and are lazily
        // summarized on first view (chat-summary plan §6.2).
        //
        // LOAD-BEARING: MUST precede the catch-all fallback immediately below
        // (same reason as the v38→39 step above — the fallback re-runs
        // `dropFTS5TablesAndTriggers` and stamps
        // `user_version = currentSchemaVersion`, executing none of any new step
        // after it).
        if version < 40 {
            let columns = try Self.tableColumnInfo("chat_messages", in: db)
            if !columns.contains("summary") {
                try db.inTransaction(.immediate) {
                    try db.execute(sql: "ALTER TABLE chat_messages ADD COLUMN summary TEXT;")
                    try db.execute(sql: "ALTER TABLE chat_messages ADD COLUMN summary_kind TEXT;")
                    try db.execute(sql: "ALTER TABLE chat_messages ADD COLUMN summary_at REAL;")
                    return .commit
                }
            }
            try db.execute(sql: "PRAGMA user_version = 40;")
            version = 40
        }

        // v40→v41: migrate stored system prompts from `$WIKICTL` → bare
        // `wikictl` (which is on PATH), and `wikictl page upsert` →
        // `wikictl page add`. The default prompt was already updated, but
        // existing wikis keep their seeded copy forever (`INSERT OR IGNORE`),
        // and `$WIKICTL` doesn't always expand correctly in the agent's
        // subprocess shell. Idempotent: a no-op on already-migrated prompts.
        // Step 41 → 42: remove the user-editable system_prompt table. The system
        // prompt is now always the compiled `SystemPrompt.defaultBody`
        // (`GeneratedPrompts.systemPromptDefault`). The user-editable copy could drift
        // from the compiled default; removing the table eliminates the drift. The
        // changeToken's systemPrompt fold now derives from a stable hash of the
        // compiled body (see SystemPromptTokenContributor).
        if version < 42 {
            try db.execute(sql: "DROP TABLE IF EXISTS system_prompt;")
            try db.execute(sql: "PRAGMA user_version = 42;")
            version = 42
        }

        // Step 41 → 42 (was 40 → 41): migrate $WIKICTL → wikictl in the system
        // prompt body. This migration is no longer active (the table is dropped in
        // the step above), but is left in place for historical reference.
        if version < 41 {
            if let row = try Row.fetchOne(
                db,
                sql: "SELECT body_markdown FROM system_prompt WHERE id = 1;"
            ),
               let body = row["body_markdown"] as String?,
               body.contains("$WIKICTL") {
                let migrated = body
                    .replacingOccurrences(of: "$WIKICTL", with: "wikictl")
                    .replacingOccurrences(
                        of: "wikictl page upsert", with: "wikictl page add"
                    )
                try db.execute(
                    sql: "UPDATE system_prompt SET body_markdown = ?, updated_at = ? WHERE id = 1;",
                    arguments: [migrated, Date.timeIntervalSinceReferenceDate]
                )
            }
            try db.execute(sql: "PRAGMA user_version = 41;")
            version = 41
        }

        // v42→v43: add acp_session_id to the chats table (#830). Stores the ACP
        // session ID so a continued chat can attempt resumeSession/loadSession
        // instead of re-seeding a preamble. Nullable: NULL for all existing
        // chats (they predate resume) and for chats whose resume permanently
        // failed. Idempotent via the column-existence guard.
        if version < 43 {
            if !(try Self.hasColumn("acp_session_id", on: "chats", in: db)) {
                try db.execute(sql: "ALTER TABLE chats ADD COLUMN acp_session_id TEXT;")
            }
            try db.execute(sql: "PRAGMA user_version = 43;")
            version = 43
        }

        // v43->v44: incremental in-flight turn persistence (#826). Adds
        // `is_draft` (0 = finalized, 1 = a mid-generation checkpoint not yet
        // finalized) and `draft_handle` (a launcher-generated ULID used as the
        // upsert key for streaming rows) to `chat_messages`. Both nullable /
        // default-0 so every pre-existing row is finalized with no backfill.
        // The partial unique index allows many NULL handles (standard SQLite
        // behavior) while enforcing one row per live handle. #830/#849 own
        // v43; this plan owns v43->v44.
        if version < 44 {
            let columns = try Self.tableColumnInfo("chat_messages", in: db)
            if !columns.contains("is_draft") {
                try db.inTransaction(.immediate) {
                    try db.execute(sql: "ALTER TABLE chat_messages ADD COLUMN is_draft INTEGER NOT NULL DEFAULT 0;")
                    try db.execute(sql: "ALTER TABLE chat_messages ADD COLUMN draft_handle TEXT;")
                    return .commit
                }
            }
            if !(try Self.hasIndex("chat_messages_draft_handle", in: db)) {
                try db.execute(sql: """
                CREATE UNIQUE INDEX IF NOT EXISTS chat_messages_draft_handle
                    ON chat_messages(draft_handle) WHERE draft_handle IS NOT NULL;
                """)
            }
            try db.execute(sql: "PRAGMA user_version = 44;")
            version = 44
        }

        // v44→v45: per-chat model override (chat composer picker). Lets the
        // user pin a provider + model to ONE chat, outranking both the "chat"
        // stage pin and the global default provider for that chat only.
        // Nullable: NULL for every existing chat (no override) and for chats
        // created before this change. Idempotent via the column-existence
        // guard.
        if version < 45 {
            if !(try Self.hasColumn("model_provider_id", on: "chats", in: db)) {
                try db.execute(sql: "ALTER TABLE chats ADD COLUMN model_provider_id TEXT;")
            }
            if !(try Self.hasColumn("model_id", on: "chats", in: db)) {
                try db.execute(sql: "ALTER TABLE chats ADD COLUMN model_id TEXT;")
            }
            try db.execute(sql: "PRAGMA user_version = 45;")
            version = 45
        }

        // v45→v46: destructive chat-subsystem rebuild for issue #982 Phase 2.
        // Preserve all non-chat wiki data, but delete and recreate chat-owned
        // tables (`chats`, `chat_messages`, durable turns, typed transcript,
        // chat_search`, `chat_chunks`) so the new persistence contract starts
        // from a clean boundary. Existing `[[chat:...]]` links may become
        // unresolved after this reset by design.
        if version < 46 {
            try db.inTransaction(.immediate) {
                try Self.rebuildChatSubsystemV46(in: db)
                try Self.createWikiMetadataTable(in: db)
                try db.execute(sql: """
                INSERT INTO wiki_metadata (key, value) VALUES (?, ?)
                ON CONFLICT(key) DO UPDATE SET value = excluded.value;
                """, arguments: [Self.tantivyRebuildMarkerKey, "1"])
                try db.execute(sql: "PRAGMA user_version = 46;")
                return .commit
            }
            version = 46
        }

        // v46→v47: durable notice and failure identities. These IDs are part
        // of `item_json`, so this keeps `chat_transcript_items` table shape
        // unchanged. The transaction stamps the version only after every
        // legacy payload has been rewritten successfully.
        if version < 47 {
            try db.inTransaction(.immediate) {
                try Self.assignLegacyTranscriptItemIDsV47(in: db)
                try db.execute(sql: "PRAGMA user_version = 47;")
                return .commit
            }
            version = 47
        }

        // v47→v48: typed durable chat usage and immutable page-version source
        // provenance. FK enforcement is checked BEFORE opening the immediate
        // transaction: SQLite cannot enable it safely mid-transaction.
        if version < 48 {
            try schemaForeignKeyChecker.verifyEnforcement(db)
            try db.inTransaction(.immediate) {
                try migrateV47ToV48(in: db)
                try db.execute(sql: "PRAGMA user_version = 48;")
                return .commit
            }
            version = 48
        }

        // v48→v49: dynamic renderer wiki settings and wiki-scoped renderer
        // event journal foundation. This step must stay before the catch-all
        // fallback so existing v48 databases get the dedicated tables.
        if version < 49 {
            try db.inTransaction(.immediate) {
                try Self.createRendererSettingsTablesV49(in: db)
                try db.execute(sql: "PRAGMA user_version = 49;")
                return .commit
            }
            version = 49
        }

        // v49→v50: source-scoped presentation modes are independent of
        // renderer references, so an automatic renderer choice can still
        // restore Rendered or Split without inventing a stored preference.
        if version < 50 {
            try db.inTransaction(.immediate) {
                try Self.createRendererSourcePresentationsTableV50(in: db)
                try db.execute(sql: "PRAGMA user_version = 50;")
                return .commit
            }
            version = 50
        }

        // v50→v51: chats persist configured user intent separately from the
        // last catalog-resolved or runtime-confirmed effective thinking value.
        if version < 51 {
            try db.inTransaction(.immediate) {
                if !(try Self.hasColumn("configured_thinking_option_id", on: "chats", in: db)) {
                    try db.execute(sql: "ALTER TABLE chats ADD COLUMN configured_thinking_option_id TEXT NULL;")
                }
                if !(try Self.hasColumn("effective_thinking_option_id", on: "chats", in: db)) {
                    try db.execute(sql: "ALTER TABLE chats ADD COLUMN effective_thinking_option_id TEXT NULL;")
                }
                try db.execute(sql: "PRAGMA user_version = 51;")
                return .commit
            }
            version = 51
        }

        // v51→v52: exact-version OKF trust, lifecycle, and freshness metadata.
        // This is additive and intentionally performs no historical backfill.
        if version < 52 {
            try schemaForeignKeyChecker.verifyEnforcement(db)
            try db.inTransaction(.immediate) {
                try Self.createOKFTrustTablesV52(in: db)
                try db.execute(sql: "PRAGMA user_version = 52;")
                return .commit
            }
            version = 52
        }

        // v52→v53: remove the chat-level `summary`/`summary_at` columns. The
        // mirrored one-line answer summary (issue #411) is no longer read
        // anywhere — the sidebar row shows the stored title and the creation
        // date — and the per-message summaries in `chat_messages` (which feed
        // the outline) are unaffected. Guarded like every other step so
        // already-converged databases pass through.
        if version < 53 {
            try db.inTransaction(.immediate) {
                try Self.dropChatSummaryColumnsV53(in: db)
                try db.execute(sql: "PRAGMA user_version = 53;")
                return .commit
            }
            version = 53
        }

        // v53→v54: the per-message summary moves onto `chat_transcript_items`
        // (issue #1266). The summary is consumed by transcript reads (the chat
        // outline), so it belongs on the durable transcript row, keyed by the
        // durable cursor — not on the compatibility `chat_messages`
        // projection, keyed by an unrelated `PageID`. The step:
        //   1. adds `summary`/`summary_kind`/`summary_at` to
        //      `chat_transcript_items`,
        //   2. backfills them from `chat_messages` through the documented
        //      seq↔cursor mapping (`cursor = seq + 1`),
        //   3. rewrites skills-budget-warning rows (titles + summaries)
        //      written before the derivation/summarizer seams stripped the
        //      warning themselves (7937b383 / bb3e7884), so the display-time
        //      compensations and their tests delete cleanly,
        //   4. drops the summary columns from `chat_messages`, leaving it a
        //      pure export/index projection with no app-owned state.
        if version < 54 {
            try db.inTransaction(.immediate) {
                try Self.moveMessageSummaryToTranscriptItemsV54(in: db)
                try db.execute(sql: "PRAGMA user_version = 54;")
                return .commit
            }
            version = 54
        }

        // v54→v55: fetcher packages. Two changes, both metadata-preserving:
        //   1. The retained Zotero-named provenance columns on `sources`
        //      become the provider-neutral `external_item_key` /
        //      `external_item_title` (a fetcher package is not a Zotero
        //      concept; the values move with the rename, nothing drops).
        //   2. The fetch lifecycle rides on the source: a nullable
        //      `fetch_state` (`pending` → `formatJobPending` → `complete`)
        //      plus the exact fetch producer (`fetch_producer` JSON). NULL
        //      means "never a fetch source". Byteless `application/zotero`
        //      rows the sync created before this schema are backfilled to
        //      `pending` so they remain fetchable; no old package/selection
        //      execution is implied.
        //
        // Chat-only fixtures (some tests build a DB with only the chat
        // tables) have no `sources` table at all: every step is guarded on
        // table existence, not just column existence.
        if version < 55 {
            try db.inTransaction(.immediate) {
                let hasSources = try Self.tableExists("sources", in: db)
                if hasSources, try Self.hasColumn("zotero_item_key", on: "sources", in: db) {
                    try db.execute(sql: "ALTER TABLE sources RENAME COLUMN zotero_item_key TO external_item_key;")
                }
                if hasSources, try Self.hasColumn("zotero_item_title", on: "sources", in: db) {
                    try db.execute(sql: "ALTER TABLE sources RENAME COLUMN zotero_item_title TO external_item_title;")
                }
                if hasSources, try Self.hasColumn("fetch_state", on: "sources", in: db) == false {
                    try db.execute(sql: "ALTER TABLE sources ADD COLUMN fetch_state TEXT;")
                }
                if hasSources, try Self.hasColumn("fetch_producer", on: "sources", in: db) == false {
                    try db.execute(sql: "ALTER TABLE sources ADD COLUMN fetch_producer TEXT;")
                }
                if hasSources {
                    try db.execute(sql: """
                    UPDATE sources SET fetch_state = 'pending'
                    WHERE fetch_state IS NULL AND byte_size = 0 AND content_hash IS NULL
                      AND mime_type = 'application/zotero';
                    """)
                }
                try db.execute(sql: "PRAGMA user_version = 55;")
                return .commit
            }
            version = 55
        }

        // v55→v56: the per-wiki strategy document (`wiki_strategy`) — the
        // wiki-specific editorial instructions singleton. Modeled on the
        // historical `system_prompt`/`wiki_index` singletons (one row pinned
        // to `id = 1` by a CHECK), with two deliberate differences:
        //   1. NO seed row — **absence of a row is the Default strategy**.
        //      The first save (or first reset) creates the row at revision 1.
        //   2. A reset never deletes the row: it writes a tombstone
        //      (`name`/`instructions` NULL) so the revision stays monotonic
        //      across reset. Reads treat a tombstone exactly like absence.
        // The revision column doubles as the change-token fold input.
        if version < 56 {
            try db.inTransaction(.immediate) {
                try Self.createWikiStrategyTableV56(in: db)
                try db.execute(sql: "PRAGMA user_version = 56;")
                return .commit
            }
            version = 56
        }

        // v56→v57: a change revision that only increases. The change token
        // folded COUNT and SUM(version) per table, so two writes could cancel
        // out: delete a page at version 1, create another, and the token was
        // unchanged, so the File Provider saw "nothing changed". A single-row
        // `change_revision` table is bumped by triggers on every INSERT,
        // UPDATE, and DELETE of the tables the token covers, and the token
        // appends it as its last field.
        if version < 57 {
            try db.inTransaction(.immediate) {
                try Self.createChangeRevisionV57(in: db)
                try db.execute(sql: "PRAGMA user_version = 57;")
                return .commit
            }
            version = 57
        }

        // v57→v58: per-chat composer attachments (`chat_attachments`). One row
        // per attached target, ordered by `position`, so the composer's chips
        // survive tab close and app restart. The target is stored as a checked
        // kind tag ('page' | 'source' | 'chat') plus the raw ULID text — raw
        // strings at this boundary only; display names resolve fresh at
        // restore. Existing chats migrate to an empty set (nothing to
        // backfill).
        if version < 58 {
            try db.inTransaction(.immediate) {
                try Self.createChatAttachmentsTableV58(in: db)
                try db.execute(sql: "PRAGMA user_version = 58;")
                return .commit
            }
            version = 58
        }

        // v58→v59: track source embedding certificates and pending work.
        // Existing chunks remain available without a certificate.
        if version < 59 {
            try db.inTransaction(.immediate) {
                try Self.createSourceEmbeddingStateTableV59(in: db)
                try db.execute(sql: "PRAGMA user_version = 59;")
                return .commit
            }
            version = 59
        }

        if version < 60 {
            try db.inTransaction(.immediate) {
                try Self.createIngestionWorkspaces(in: db)
                try db.execute(sql: "PRAGMA user_version = 60;")
                return .commit
            }
            version = 60
        }

        if version < 61 {
            try db.inTransaction(.immediate) {
                try Self.createWorkspaceIndexConflicts(in: db)
                // Older chat-only schemas have no workspace data to backfill.
                guard try db.tableExists("workspaces") else {
                    try db.execute(sql: "PRAGMA user_version = 61;")
                    return .commit
                }
                // Older retry code could leave an open workspace with parked conflicts.
                try db.execute(sql: """
                    UPDATE workspaces SET status = 'conflicted'
                    WHERE status = 'open' AND EXISTS (
                        SELECT 1 FROM workspace_conflicts c WHERE c.workspace_id = workspaces.id
                    );
                    """)
                let main = try Self.workspaceMainIndex(on: db).body
                let rows = try Row.fetchAll(db, sql: """
                    SELECT id, index_body, index_base_version FROM workspaces
                    WHERE status = 'conflicted' AND index_body IS NOT NULL;
                    """)
                for row in rows {
                    let id: String = row["id"]
                    let proposed: String = row["index_body"]
                    let base: String? = row["index_base_version"]
                    let hasPageConflict = try Int.fetchOne(db, sql: """
                        SELECT 1 FROM workspace_conflicts WHERE workspace_id = ? LIMIT 1;
                        """, arguments: [id]) != nil
                    // Old index-only conflicts left no conflict row. Preserve the
                    // proposal for review even if main has since moved again.
                    if hasPageConflict {
                        let baseline = base ?? ""
                        guard main != baseline,
                              case .conflict = Diff3.merge(base: baseline, ours: main, theirs: proposed)
                        else { continue }
                    }
                    // This row carries no recorded main index version on
                    // purpose: a legacy conflict was never recorded against a
                    // known main. A resolution of it therefore fails closed
                    // with REASON_CONFLICT_CHANGED until a republish re-parks
                    // it through the live merge arm, which writes the live
                    // version. KeepCurrent still applies and needs no version.
                    try db.execute(sql: "INSERT INTO workspace_index_conflicts (workspace_id) VALUES (?);",
                                   arguments: [id])
                }
                try db.execute(sql: "PRAGMA user_version = 61;")
                return .commit
            }
            version = 61
        }

        // Step 61 → 62: `workspace_index_conflicts` records main's index
        // version at park time, so the resolution precheck can detect an
        // index edit on main between the review and the commit. Additive
        // and guarded by the version above: a database already at 62 never
        // re-runs the `ALTER TABLE`.
        if version < 62 {
            try db.inTransaction(.immediate) {
                if try Self.tableExists("workspace_index_conflicts", in: db),
                   try !(Self.hasColumn(
                       "main_index_version", on: "workspace_index_conflicts", in: db)) {
                    try db.execute(
                        sql: "ALTER TABLE workspace_index_conflicts ADD COLUMN main_index_version INTEGER;")
                }
                try db.execute(sql: "PRAGMA user_version = 62;")
                return .commit
            }
            version = 62
        }

        // Catch-all fallback: any DB older than `currentSchemaVersion` whose
        // per-step work has not been added above (the steady-state guard for a
        // genuine currentSchemaVersion bump). Drops FTS5 + stamps
        // `user_version` so the read-only File Provider handle never sees a
        // half-migrated schema. Idempotent (`DROP … IF EXISTS`). Mirrors the
        // historical SQLiteWikiStore ladder terminator. The version-specific
        // step above is the one that runs on a real upgrade; this only fires
        // if a future contributor bumps `currentSchemaVersion` without adding
        // an explicit step (defensive — emits a loud reminder in the form of
        // a redundant `PRAGMA user_version = N`).
        if version < Self.currentSchemaVersion {
            try Self.dropFTS5TablesAndTriggers(in: db)
            try db.execute(sql: "PRAGMA user_version = \(Self.currentSchemaVersion);")
            version = Self.currentSchemaVersion
        }
    }

    // MARK: - Schema introspection helpers (idempotency guards)

    /// True when `table.column` exists. Mirrors the
    /// `pragma_table_info` COUNT column-existence check used throughout the
    /// `SQLiteWikiStore` ladder.
    private static func hasColumn(
        _ column: String, on table: String, in db: Database
    ) throws -> Bool {
        let count = try Int.fetchOne(
            db,
            sql: "SELECT COUNT(*) FROM pragma_table_info('\(table)') WHERE name='\(column)';"
        ) ?? 0
        return count != 0
    }

    /// True when a named index exists in `sqlite_master`.
    private static func hasIndex(_ name: String, in db: Database) throws -> Bool {
        let count = try Int.fetchOne(
            db,
            sql: "SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name='\(name)';"
        ) ?? 0
        return count != 0
    }

    /// True when a table named `name` exists.
    private static func tableExists(_ name: String, in db: Database) throws -> Bool {
        let count = try Int.fetchOne(
            db,
            sql: "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='\(name)';"
        ) ?? 0
        return count != 0
    }

    /// Returns the column-name set of `table` via `pragma_table_info`. Mirrors
    /// `SQLiteWikiStore.tableColumnInfo`.
    private static func tableColumnInfo(_ table: String, in db: Database) throws -> Set<String> {
        let rows = try String.fetchAll(
            db,
            sql: "SELECT name FROM pragma_table_info('\(table)');"
        )
        return Set(rows)
    }

    /// Run a one-row PRAGMA/SELECT and return column 0 as `String`. Mirrors
    /// `SQLiteWikiStore.queryScalarText` for the few ladder sites that need a
    /// scalar text value (e.g. `SELECT sql FROM sqlite_master …`).
    private static func queryScalarText(_ sql: String, in db: Database) throws -> String {
        try String.fetchOne(db, sql: sql) ?? ""
    }

    private static func createRendererSettingsTablesV49(in db: Database) throws {
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS renderer_wiki_enablement (
            package_id TEXT PRIMARY KEY,
            is_enabled INTEGER NOT NULL CHECK (is_enabled IN (0, 1)),
            updated_at TEXT NOT NULL CHECK (
                length(updated_at) >= 25 AND
                substr(updated_at, -6, 1) IN ('+', '-') AND
                substr(updated_at, -3, 1) = ':'
            )
        );
        """)
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS renderer_source_preferences (
            source_id TEXT PRIMARY KEY REFERENCES sources(id) ON DELETE CASCADE,
            reference_kind TEXT NOT NULL CHECK (reference_kind IN ('exact', 'logical')),
            package_id TEXT NOT NULL,
            package_version TEXT,
            registration_id TEXT NOT NULL,
            updated_at TEXT NOT NULL CHECK (
                length(updated_at) >= 25 AND
                substr(updated_at, -6, 1) IN ('+', '-') AND
                substr(updated_at, -3, 1) = ':'
            ),
            CHECK ((reference_kind = 'exact' AND package_version IS NOT NULL) OR
                   (reference_kind = 'logical' AND package_version IS NULL))
        );
        """)
        try db.execute(sql: "CREATE INDEX IF NOT EXISTS renderer_source_preferences_package ON renderer_source_preferences(package_id, registration_id);")
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS renderer_event_sequence (
            scope TEXT PRIMARY KEY CHECK (scope = 'wiki'),
            next_sequence INTEGER NOT NULL CHECK (next_sequence >= 1)
        );
        """)
        try db.execute(sql: "INSERT OR IGNORE INTO renderer_event_sequence(scope, next_sequence) VALUES ('wiki', 1);")
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS renderer_event_journal (
            sequence INTEGER PRIMARY KEY CHECK (sequence >= 1),
            event_id TEXT NOT NULL UNIQUE,
            scope_kind TEXT NOT NULL CHECK (scope_kind = 'wiki'),
            scope_id TEXT NOT NULL,
            payload_json TEXT NOT NULL,
            committed_at TEXT NOT NULL CHECK (
                length(committed_at) >= 25 AND
                substr(committed_at, -6, 1) IN ('+', '-') AND
                substr(committed_at, -3, 1) = ':'
            )
        );
        """)
        try db.execute(sql: "CREATE UNIQUE INDEX IF NOT EXISTS renderer_event_journal_scope_sequence ON renderer_event_journal(scope_kind, scope_id, sequence);")
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS renderer_event_process_leases (
            lease_id TEXT PRIMARY KEY,
            subsystem_id TEXT NOT NULL,
            process_id INTEGER NOT NULL,
            executable_identity TEXT NOT NULL,
            host_identity TEXT,
            started_at TEXT NOT NULL,
            created_at TEXT NOT NULL,
            last_heartbeat_at TEXT NOT NULL,
            status TEXT NOT NULL CHECK (status IN ('active', 'retired', 'expired')),
            retired_at TEXT
        );
        """)
        try db.execute(sql: "CREATE INDEX IF NOT EXISTS renderer_event_process_leases_subsystem ON renderer_event_process_leases(subsystem_id, status);")
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS renderer_event_cursors (
            subsystem_id TEXT NOT NULL,
            lease_id TEXT NOT NULL REFERENCES renderer_event_process_leases(lease_id) ON DELETE CASCADE,
            sequence INTEGER NOT NULL CHECK (sequence >= 0),
            updated_at TEXT NOT NULL,
            PRIMARY KEY (subsystem_id, lease_id)
        );
        """)
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS renderer_event_checkpoints (
            subsystem_id TEXT PRIMARY KEY,
            sequence INTEGER NOT NULL CHECK (sequence >= 0),
            updated_at TEXT NOT NULL
        );
        """)
        try createRendererSourcePresentationsTableV50(in: db)
    }

    private static func createOKFTrustTablesV52(in db: Database) throws {
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS page_okf_metadata (
            page_version_id TEXT PRIMARY KEY REFERENCES page_versions(id) ON DELETE CASCADE,
            status TEXT CHECK (status IS NULL OR status IN ('draft', 'stable', 'deprecated')),
            stale_after REAL,
            freshness_policy_json TEXT,
            projection_revision INTEGER NOT NULL DEFAULT 0 CHECK (projection_revision >= 0),
            updated_at REAL NOT NULL
        );
        """)
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS source_markdown_okf_metadata (
            source_markdown_version_id TEXT PRIMARY KEY REFERENCES source_markdown_versions(id) ON DELETE CASCADE,
            status TEXT CHECK (status IS NULL OR status IN ('draft', 'stable', 'deprecated')),
            stale_after REAL,
            freshness_policy_json TEXT,
            projection_revision INTEGER NOT NULL DEFAULT 0 CHECK (projection_revision >= 0),
            updated_at REAL NOT NULL
        );
        """)
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS page_okf_verifications (
            id TEXT PRIMARY KEY,
            page_version_id TEXT NOT NULL REFERENCES page_versions(id) ON DELETE CASCADE,
            activity_id TEXT NOT NULL REFERENCES activities(id),
            basis_json TEXT NOT NULL,
            verified_at REAL NOT NULL,
            removed_at REAL,
            removed_by_activity_id TEXT REFERENCES activities(id),
            correction_reason_json TEXT,
            CHECK ((removed_at IS NULL AND removed_by_activity_id IS NULL AND correction_reason_json IS NULL)
                OR (removed_at IS NOT NULL AND removed_by_activity_id IS NOT NULL))
        );
        """)
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS source_markdown_okf_verifications (
            id TEXT PRIMARY KEY,
            source_markdown_version_id TEXT NOT NULL REFERENCES source_markdown_versions(id) ON DELETE CASCADE,
            activity_id TEXT NOT NULL REFERENCES activities(id),
            basis_json TEXT NOT NULL,
            verified_at REAL NOT NULL,
            removed_at REAL,
            removed_by_activity_id TEXT REFERENCES activities(id),
            correction_reason_json TEXT,
            CHECK ((removed_at IS NULL AND removed_by_activity_id IS NULL AND correction_reason_json IS NULL)
                OR (removed_at IS NOT NULL AND removed_by_activity_id IS NOT NULL))
        );
        """)
        try db.execute(sql: """
        CREATE INDEX IF NOT EXISTS page_okf_verifications_target_order
            ON page_okf_verifications(page_version_id, verified_at, id);
        CREATE INDEX IF NOT EXISTS page_okf_verifications_activity
            ON page_okf_verifications(activity_id);
        CREATE INDEX IF NOT EXISTS page_okf_verifications_correction_activity
            ON page_okf_verifications(removed_by_activity_id);
        CREATE INDEX IF NOT EXISTS source_markdown_okf_verifications_target_order
            ON source_markdown_okf_verifications(source_markdown_version_id, verified_at, id);
        CREATE INDEX IF NOT EXISTS source_markdown_okf_verifications_activity
            ON source_markdown_okf_verifications(activity_id);
        CREATE INDEX IF NOT EXISTS source_markdown_okf_verifications_correction_activity
            ON source_markdown_okf_verifications(removed_by_activity_id);
        """)
    }

    private static func createRendererSourcePresentationsTableV50(in db: Database) throws {
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS renderer_source_presentations (
            source_id TEXT PRIMARY KEY REFERENCES sources(id) ON DELETE CASCADE,
            presentation_mode TEXT NOT NULL CHECK (presentation_mode IN ('source', 'rendered', 'split')),
            updated_at TEXT NOT NULL CHECK (
                length(updated_at) >= 25 AND
                substr(updated_at, -6, 1) IN ('+', '-') AND
                substr(updated_at, -3, 1) = ':'
            )
        );
        """)
    }

    /// Classification deliberately combines exact column namespaces with the
    /// normalized SQL contract. A partially-added v48 column is never guessed
    /// into a valid table because a rebuild could otherwise discard data.
    enum ChatTurnsSchemaClassification: Equatable {
        case v47
        case v48
        case partialChatTurnsShape
        case unknownChatTurnsDefinition
    }

    static func classifyChatTurnsSchema(
        columns: Set<String>, normalizedSQL: String
    ) -> ChatTurnsSchemaClassification {
        if columns == chatTurnsV47Columns,
           normalizedSQL == normalizedSchemaSQL(chatTurnsV47CreateSQL) {
            return .v47
        }
        if columns == chatTurnsV48Columns,
           normalizedSQL == normalizedSchemaSQL(
               chatTurnsV48CreateSQL.replacingOccurrences(of: "chat_turns_v48", with: "chat_turns")
           ) {
            return .v48
        }
        if !columns.intersection(chatTurnsV48Columns).isEmpty,
           columns.isSubset(of: chatTurnsV48Columns) {
            return .partialChatTurnsShape
        }
        return .unknownChatTurnsDefinition
    }

    static func normalizedSchemaSQL(_ sql: String) -> String {
        sql.lowercased()
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "if not exists", with: "")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ";"))
    }

    /// The transactional v48 body. The caller owns the immediate transaction
    /// and stamps `user_version` only after this returns successfully.
    func migrateV47ToV48(in db: Database) throws {
        do {
            let columns = try Self.tableColumnInfo("chat_turns", in: db)
            let tableSQL = try Self.queryScalarText(
                "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'chat_turns';", in: db)
            let classification = Self.classifyChatTurnsSchema(
                columns: columns,
                normalizedSQL: Self.normalizedSchemaSQL(tableSQL)
            )

            // A previously interrupted external migration may have left this
            // shadow table. Ordinary SQLite rollback never does, but its
            // cleanup must happen before either final table creation or hooks.
            try db.execute(sql: "DROP TABLE IF EXISTS chat_turns_v48;")

            switch classification {
            case .v47:
                try schemaV48MigrationHooks.afterShadowCleanup()
                try db.execute(sql: Self.chatTurnsV48CreateSQL)
                let sourceCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM chat_turns;") ?? 0
                try db.execute(sql: """
                INSERT INTO chat_turns_v48 (
                    chat_id, turn_id, command_id, ordinal, state, user_text, context_refs_json,
                    submitted_at, edited_at, claim_id, claimed_at, provider_submitted_at,
                    provider_session_id, terminal_message, provider_id, model_id, finished_at,
                    input_tokens, output_tokens, thought_tokens, cache_read_tokens,
                    cache_write_tokens, cost_decimal, currency
                )
                SELECT
                    chat_id, turn_id, command_id, ordinal, state, user_text, context_refs_json,
                    submitted_at, edited_at, claim_id, claimed_at, provider_submitted_at,
                    provider_session_id, terminal_message, NULL, NULL, NULL, NULL, NULL, NULL,
                    NULL, NULL, NULL, NULL
                FROM chat_turns;
                """)
                let copiedCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM chat_turns_v48;") ?? 0
                let observedCopiedCount = try schemaV48MigrationHooks.afterChatCopy(sourceCount, copiedCount)
                guard sourceCount == observedCopiedCount else {
                    throw SchemaV48MigrationError.copyCountMismatch(
                        sourceCount: sourceCount, copiedCount: observedCopiedCount)
                }
                try db.execute(sql: "DROP TABLE chat_turns;")
                try db.execute(sql: "ALTER TABLE chat_turns_v48 RENAME TO chat_turns;")
                try Self.createChatTurnsIndexes(in: db)

            case .v48:
                // An already-final table with a rewound user_version is safe:
                // metadata tables/indexes below are idempotent and no rows move.
                break
            case .partialChatTurnsShape:
                throw SchemaV48MigrationError.partialChatTurnsShape
            case .unknownChatTurnsDefinition:
                throw SchemaV48MigrationError.unknownChatTurnsDefinition
            }

            try Self.createMetadataProvenanceTablesV48(in: db)
            let violations: [ForeignKeyCheckViolation]
            do {
                violations = try schemaForeignKeyChecker.check(db)
            } catch {
                throw SchemaV48MigrationError.foreignKeyCheckerFailed(underlying: error)
            }
            if !violations.isEmpty {
                // Tolerate databases that accumulated orphaned rows while
                // foreign-key enforcement was off (e.g. a source deleted
                // through a path that bypassed cascades): complete the
                // ON DELETE CASCADE cleanup that should have removed the
                // children, then re-check. Non-cascade orphans (and NOT NULL /
                // UNIQUE corruption) are left for the re-check to reject, so
                // genuinely unrepairable damage still aborts the migration.
                let removed = try Self.reconcileCascadingOrphans(in: db)
                if removed > 0 {
                    DebugLog.store("v48 reconcile removed \(removed) orphaned row(s) before foreign-key re-check")
                }
                let remaining: [ForeignKeyCheckViolation]
                do {
                    remaining = try schemaForeignKeyChecker.check(db)
                } catch {
                    throw SchemaV48MigrationError.foreignKeyCheckerFailed(underlying: error)
                }
                guard remaining.isEmpty else {
                    throw SchemaV48MigrationError.foreignKeyViolation(remaining)
                }
            }
        } catch let error as SchemaV48MigrationError {
            throw error
        } catch let error as DatabaseError {
            throw SchemaV48MigrationError.constraintViolation(String(describing: error))
        } catch {
            throw SchemaV48MigrationError.migrationFailure(String(describing: error))
        }
    }

    // MARK: - Shared table builders (fresh-path + migration step parity)

    /// Create the five graph-model objects tables (§4.1–4.3): `blobs`,
    /// `agents`, `activities`, `source_versions`, `refs`. Idempotent
    /// (`IF NOT EXISTS`) — called by both the fresh path (via
    /// `createFreshSchema`) and the v19→20 migration step so the two stay
    /// schema-identical.
    private static func createObjectsTablesV20(in db: Database) throws {
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS blobs (
            hash       TEXT PRIMARY KEY,
            byte_size  INTEGER NOT NULL,
            content    BLOB NOT NULL
        );
        """)
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS agents (
            id           TEXT PRIMARY KEY,
            kind         TEXT NOT NULL,
            name         TEXT NOT NULL,
            version      TEXT,
            external_ref TEXT
        );
        """)
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS activities (
            id           TEXT PRIMARY KEY,
            kind         TEXT NOT NULL,
            agent_id     TEXT NOT NULL REFERENCES agents(id),
            plan         TEXT,
            external_ref TEXT,
            started_at   REAL NOT NULL,
            ended_at     REAL
        );
        """)
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS source_versions (
            id                TEXT PRIMARY KEY,
            source_id         TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
            parent_id         TEXT,
            blob_hash         TEXT REFERENCES blobs(hash),
            mime_type         TEXT,
            original_path     TEXT,
            thumbnail_hash    TEXT REFERENCES blobs(hash),
            activity_id       TEXT REFERENCES activities(id),
            external_identity TEXT,
            fetched_at        REAL NOT NULL
        );
        """)
        try db.execute(sql: "CREATE INDEX IF NOT EXISTS source_versions_source ON source_versions(source_id, id);")
        // UNIQUE partial index for byteless-source dedup: keeps the
        // external_identity lookup O(log n) AND provides a DB-level backstop
        // against the SELECT-then-INSERT TOCTOU (a concurrent wikictl writer
        // could pass the dedup check and both insert). NULL external_identity
        // values are not equal in SQLite, so multiple NULLs coexist fine.
        try db.execute(sql: """
        CREATE UNIQUE INDEX IF NOT EXISTS source_versions_byteless_eid
            ON source_versions(external_identity) WHERE blob_hash IS NULL;
        """)
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS refs (
            kind       TEXT NOT NULL CHECK (kind IN ('source-content','source-derived','page-content')),
            owner_id   TEXT NOT NULL,
            version_id TEXT NOT NULL,
            generation INTEGER NOT NULL DEFAULT 1,
            updated_at REAL NOT NULL,
            PRIMARY KEY (kind, owner_id)
        );
        """)
    }

    /// Create the `page_versions` table (v30, W0 — PR #312). Mirrors the
    /// `source_versions` pattern: append-only, ULID-ordered chain, blob-backed
    /// body, PROV activity linkage. `IF NOT EXISTS`: idempotent so a DB rewound
    /// for testing already has it.
    private static func createPageVersionsV30(in db: Database) throws {
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS page_versions (
            id               TEXT PRIMARY KEY,
            page_id          TEXT NOT NULL REFERENCES pages(id) ON DELETE CASCADE,
            parent_id        TEXT,
            merge_parent_id  TEXT,
            blob_hash        TEXT NOT NULL REFERENCES blobs(hash),
            title            TEXT NOT NULL,
            activity_id      TEXT REFERENCES activities(id),
            saved_at         REAL NOT NULL
        );
        """)
        try db.execute(sql: "CREATE INDEX IF NOT EXISTS page_versions_page ON page_versions(page_id, id);")
    }

    /// Create the workspace tables (v31, W1 — PR #312). Called by both the
    /// fresh path and the v30→31 migration step so the two stay
    /// schema-identical.
    private static func createWorkspacesV31(in db: Database) throws {
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS workspaces (
            id               TEXT PRIMARY KEY,
            name             TEXT,
            status           TEXT NOT NULL DEFAULT 'open',
            activity_id      TEXT REFERENCES activities(id),
            index_body       TEXT,
            index_base_version TEXT,
            created_at       REAL NOT NULL,
            updated_at       REAL NOT NULL
        );
        """)
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS workspace_refs (
            workspace_id  TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
            kind           TEXT NOT NULL CHECK (kind = 'page-content'),
            owner_id       TEXT NOT NULL,
            base_version_id TEXT,
            version_id     TEXT,
            blob_hash      TEXT REFERENCES blobs(hash),
            title          TEXT,
            updated_at     REAL NOT NULL,
            PRIMARY KEY (workspace_id, kind, owner_id)
        );
        """)
    }

    /// Create the `workspace_conflicts` table (v32, W3 — PR #312). 
    /// `IF NOT EXISTS`: idempotent.
    private static func createWorkspaceConflictsV32(in db: Database) throws {
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS workspace_conflicts (
            workspace_id    TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
            page_id         TEXT NOT NULL,
            base_version_id TEXT,
            main_version_id TEXT,
            ws_version_id   TEXT NOT NULL,
            created_at      REAL NOT NULL,
            PRIMARY KEY (workspace_id, page_id)
        );
        """)
    }

    /// Create the two persisted-chat-history tables (issue #119 phase 1):
    /// `chats` (one row per chat) and `chat_messages` (one row per
    /// persistable `AgentEvent`, `event_json` verbatim). Called by both the
    /// fresh path and the v23→25 migration step so the two stay
    /// schema-identical.
    private static func createChatTablesV23(in db: Database) throws {
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS chats (
            id                 TEXT PRIMARY KEY,
            kind               TEXT NOT NULL,
            title              TEXT NOT NULL,
            created_at         REAL NOT NULL,
            updated_at         REAL NOT NULL,
            acp_session_id     TEXT,
            model_provider_id  TEXT,
            model_id           TEXT,
            configured_thinking_option_id TEXT NULL,
            effective_thinking_option_id  TEXT NULL
        );
        """)
        try db.execute(sql: "CREATE INDEX IF NOT EXISTS chats_updated ON chats(updated_at);")
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS chat_messages (
            id          TEXT PRIMARY KEY,
            chat_id     TEXT NOT NULL REFERENCES chats(id) ON DELETE CASCADE,
            seq         INTEGER NOT NULL,
            role        TEXT NOT NULL,
            event_json  TEXT NOT NULL,
            text        TEXT NOT NULL DEFAULT '',
            created_at  REAL NOT NULL,
            summary     TEXT,
            summary_kind TEXT,
            summary_at  REAL,
            is_draft    INTEGER NOT NULL DEFAULT 0,
            draft_handle TEXT
        );
        """)
        try db.execute(sql: "CREATE UNIQUE INDEX IF NOT EXISTS chat_messages_seq ON chat_messages(chat_id, seq);")
        try db.execute(sql: """
        CREATE UNIQUE INDEX IF NOT EXISTS chat_messages_draft_handle
            ON chat_messages(draft_handle) WHERE draft_handle IS NOT NULL;
        """)
    }

    /// v58: per-chat composer attachment targets (create-chat-with-
    /// attachments persistence). `kind` is a checked tag — 'page', 'source',
    /// or 'chat' — and `raw_id` the target's raw ULID text; display names are
    /// NOT stored (they resolve fresh at restore). `position` preserves chip
    /// order. Created in BOTH the ladder step and the fresh schema.
    private static func createChatAttachmentsTableV58(in db: Database) throws {
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS chat_attachments (
            chat_id   TEXT NOT NULL REFERENCES chats(id) ON DELETE CASCADE,
            kind      TEXT NOT NULL,
            raw_id    TEXT NOT NULL,
            position  INTEGER NOT NULL,
            PRIMARY KEY (chat_id, position)
        );
        """)
        try db.execute(sql: """
        CREATE INDEX IF NOT EXISTS chat_attachments_by_chat
            ON chat_attachments(chat_id);
        """)
    }

    /// Create the chat-search tables (issue #245): `chat_chunks` (per-chunk
    /// cosine embeddings, mirroring `page_chunks`/`source_chunks`) and the
    /// `chat_search` content sidecar (kept as an ordinary table post-#634 —
    /// no FTS5 virtual table on top; Tantivy is the sole BM25 leg).
    private static func createChatSearchTables(in db: Database) throws {
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS chat_chunks (
            chat_id   TEXT NOT NULL REFERENCES chats(id) ON DELETE CASCADE,
            chunk_idx INTEGER NOT NULL,
            embedding BLOB NOT NULL,
            PRIMARY KEY (chat_id, chunk_idx)
        ) WITHOUT ROWID;
        """)
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS chat_search (
            chat_id TEXT PRIMARY KEY REFERENCES chats(id) ON DELETE CASCADE,
            title   TEXT NOT NULL,
            body    TEXT NOT NULL
        );
        """)
    }

    /// Create Phase 2 durable turn + typed transcript tables.
    private static func createChatPhase2TablesV46(in db: Database) throws {
        try db.execute(sql: chatTurnsV47CreateSQL.replacingOccurrences(
            of: "CREATE TABLE chat_turns", with: "CREATE TABLE IF NOT EXISTS chat_turns"
        ))
        try db.execute(sql: """
        CREATE UNIQUE INDEX IF NOT EXISTS chat_turns_command_id
            ON chat_turns(chat_id, command_id);
        """)
        try db.execute(sql: """
        CREATE UNIQUE INDEX IF NOT EXISTS chat_turns_ordinal
            ON chat_turns(chat_id, ordinal);
        """)
        try db.execute(sql: """
        CREATE UNIQUE INDEX IF NOT EXISTS chat_turns_claim_id
            ON chat_turns(claim_id) WHERE claim_id IS NOT NULL;
        """)

        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS chat_transcript_items (
            chat_id               TEXT NOT NULL REFERENCES chats(id) ON DELETE CASCADE,
            cursor                INTEGER NOT NULL,
            item_kind             TEXT NOT NULL,
            item_json             TEXT NOT NULL,
            projected_event_json  TEXT,
            projected_text        TEXT NOT NULL DEFAULT '',
            created_at            REAL NOT NULL,
            PRIMARY KEY (chat_id, cursor)
        ) WITHOUT ROWID;
        """)
    }

    static let chatTurnsV47Columns: Set<String> = [
        "chat_id", "turn_id", "command_id", "ordinal", "state", "user_text",
        "context_refs_json", "submitted_at", "edited_at", "claim_id", "claimed_at",
        "provider_submitted_at", "provider_session_id", "terminal_message",
    ]

    static let chatTurnsV48Columns: Set<String> = chatTurnsV47Columns.union([
        "provider_id", "model_id", "finished_at", "input_tokens", "output_tokens",
        "thought_tokens", "cache_read_tokens", "cache_write_tokens", "cost_decimal", "currency",
    ])

    static let chatTurnsV47CreateSQL = """
    CREATE TABLE chat_turns (
        chat_id                TEXT NOT NULL REFERENCES chats(id) ON DELETE CASCADE,
        turn_id                TEXT NOT NULL,
        command_id             TEXT NOT NULL,
        ordinal                INTEGER NOT NULL,
        state                  TEXT NOT NULL,
        user_text              TEXT NOT NULL,
        context_refs_json      TEXT NOT NULL,
        submitted_at           REAL NOT NULL,
        edited_at              REAL,
        claim_id               TEXT,
        claimed_at             REAL,
        provider_submitted_at  REAL,
        provider_session_id    TEXT,
        terminal_message       TEXT,
        PRIMARY KEY (chat_id, turn_id)
    );
    """

    static let chatTurnsV48CreateSQL = """
    CREATE TABLE chat_turns_v48 (
        chat_id                TEXT NOT NULL REFERENCES chats(id) ON DELETE CASCADE,
        turn_id                TEXT NOT NULL,
        command_id             TEXT NOT NULL,
        ordinal                INTEGER NOT NULL,
        state                  TEXT NOT NULL,
        user_text              TEXT NOT NULL,
        context_refs_json      TEXT NOT NULL,
        submitted_at           REAL NOT NULL,
        edited_at              REAL,
        claim_id               TEXT,
        claimed_at             REAL,
        provider_submitted_at  REAL,
        provider_session_id    TEXT,
        terminal_message       TEXT,
        provider_id            TEXT,
        model_id               TEXT,
        finished_at            REAL,
        input_tokens           INTEGER CHECK (input_tokens IS NULL OR input_tokens >= 0),
        output_tokens          INTEGER CHECK (output_tokens IS NULL OR output_tokens >= 0),
        thought_tokens         INTEGER CHECK (thought_tokens IS NULL OR thought_tokens >= 0),
        cache_read_tokens      INTEGER CHECK (cache_read_tokens IS NULL OR cache_read_tokens >= 0),
        cache_write_tokens     INTEGER CHECK (cache_write_tokens IS NULL OR cache_write_tokens >= 0),
        cost_decimal           TEXT,
        currency               TEXT,
        CHECK (finished_at IS NULL OR claimed_at IS NULL OR finished_at >= claimed_at),
        CHECK ((cost_decimal IS NULL AND currency IS NULL) OR (cost_decimal IS NOT NULL AND currency IS NOT NULL)),
        PRIMARY KEY (chat_id, turn_id)
    );
    """

    private static func createChatTurnsV48(in db: Database, tableName: String = "chat_turns") throws {
        // SQLite's ALTER TABLE RENAME records the final name with quotes. Use
        // the same spelling on the fresh path so sqlite_master normalization is
        // byte-identical after a v47 upgrade.
        let finalTableName = tableName == "chat_turns" ? "\"chat_turns\"" : tableName
        let sql = chatTurnsV48CreateSQL.replacingOccurrences(of: "chat_turns_v48", with: finalTableName)
        try db.execute(sql: sql)
        try createChatTurnsIndexes(in: db)
    }

    private static func createChatTurnsIndexes(in db: Database) throws {
        try db.execute(sql: "CREATE UNIQUE INDEX IF NOT EXISTS chat_turns_command_id ON chat_turns(chat_id, command_id);")
        try db.execute(sql: "CREATE UNIQUE INDEX IF NOT EXISTS chat_turns_ordinal ON chat_turns(chat_id, ordinal);")
        try db.execute(sql: "CREATE UNIQUE INDEX IF NOT EXISTS chat_turns_claim_id ON chat_turns(claim_id) WHERE claim_id IS NOT NULL;")
    }

    /// The CURRENT transcript-items shape (fresh schema path). Fresh databases
    /// stamp `user_version = currentSchemaVersion` directly without running
    /// the ladder, so this creator must always carry the latest columns — the
    /// v54 `summary` trio (#1266). The ladder's v46 rebuild uses the
    /// historical `createChatPhase2TablesV46` shape and gains the columns
    /// through the v54 migration step instead.
    private static func createChatTranscriptItemsV54(in db: Database) throws {
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS chat_transcript_items (
            chat_id               TEXT NOT NULL REFERENCES chats(id) ON DELETE CASCADE,
            cursor                INTEGER NOT NULL,
            item_kind             TEXT NOT NULL,
            item_json             TEXT NOT NULL,
            projected_event_json  TEXT,
            projected_text        TEXT NOT NULL DEFAULT '',
            created_at            REAL NOT NULL,
            summary               TEXT,
            summary_kind          TEXT,
            summary_at            REAL,
            PRIMARY KEY (chat_id, cursor)
        ) WITHOUT ROWID;
        """)
    }

    /// Final v48 provenance relations. Writer threading is intentionally
    /// deferred to Phase 3; the schema and typed readers land in Phase 1.
    private static func createMetadataProvenanceTablesV48(in db: Database) throws {
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS page_version_sources (
            page_version_id TEXT NOT NULL REFERENCES page_versions(id) ON DELETE CASCADE,
            source_id TEXT NOT NULL REFERENCES sources(id) ON DELETE RESTRICT,
            role TEXT NOT NULL CHECK (role IN ('primary', 'supporting', 'quoted')),
            PRIMARY KEY (page_version_id, source_id, role)
        ) WITHOUT ROWID;
        """)
        try db.execute(sql: """
        CREATE INDEX IF NOT EXISTS page_version_sources_source
            ON page_version_sources(source_id, page_version_id);
        """)
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS workspace_ref_sources (
            workspace_id TEXT NOT NULL,
            kind TEXT NOT NULL CHECK (kind = 'page-content'),
            owner_id TEXT NOT NULL,
            source_id TEXT NOT NULL REFERENCES sources(id) ON DELETE RESTRICT,
            role TEXT NOT NULL CHECK (role IN ('primary', 'supporting', 'quoted')),
            PRIMARY KEY (workspace_id, kind, owner_id, source_id, role),
            FOREIGN KEY (workspace_id, kind, owner_id)
                REFERENCES workspace_refs(workspace_id, kind, owner_id) ON DELETE CASCADE
        ) WITHOUT ROWID;
        """)
        try db.execute(sql: """
        CREATE INDEX IF NOT EXISTS workspace_ref_sources_source
            ON workspace_ref_sources(source_id, workspace_id, owner_id);
        """)
    }

    /// Best-effort repair of orphaned foreign-key children, restricted to
    /// `ON DELETE CASCADE` constraints. Such rows are children the schema
    /// promised to remove when their parent was deleted; deleting them now
    /// just completes a cascade that never ran because foreign-key
    /// enforcement was off at the time (e.g. a `sources` row deleted through
    /// a path that bypassed cascades, leaving `source_chunks` /
    /// `source_search` / `source_markdown_versions` / `source_versions`
    /// behind). Those four tables are leaves — nothing references them — so
    /// the delete is safe even with enforcement on.
    ///
    /// Driven entirely by `PRAGMA foreign_key_check` + `foreign_key_list`
    /// introspection, so it handles composite keys and `WITHOUT ROWID`
    /// tables without targeting rowids (which `foreign_key_check` reports as
    /// NULL for `WITHOUT ROWID` children). Non-cascade orphans are
    /// deliberately left in place for the caller's re-check to reject.
    /// Returns the number of rows removed.
    private static func reconcileCascadingOrphans(in db: Database) throws -> Int {
        // foreign_key_check columns: table | rowid | parent | fkid. It is a
        // real diagnostic that reports violations regardless of enforcement
        // state. Only the distinct set of child tables matters here; the
        // per-row detail comes from foreign_key_list below.
        let checkRows = try Row.fetchAll(db, sql: "PRAGMA foreign_key_check")
        let violatedTables = Set(checkRows.compactMap { row -> String? in row["table"] as String? })

        var removed = 0
        for table in violatedTables {
            // foreign_key_list columns: id | seq | table(parent) | from | to |
            // on_update | on_delete | match. A composite key spans several
            // rows sharing the same `id`; the parent table and on_delete
            // action are constant across those rows.
            let fkRows = try Row.fetchAll(
                db, sql: "PRAGMA foreign_key_list(\(Self.quoteIdentifier(table)));")
            struct FKGroup {
                var parent: String
                var onDelete: String
                var columns: [(from: String, to: String)] = []
            }
            var groups: [Int: FKGroup] = [:]
            for row in fkRows {
                let id: Int = row["id"]
                let parent: String = row["table"]
                let fromColumn: String = row["from"]
                let toColumn: String = row["to"]
                let onDelete = (row["on_delete"] as String?).map { $0.uppercased() } ?? ""
                if groups[id] != nil {
                    groups[id]?.columns.append((fromColumn, toColumn))
                } else {
                    groups[id] = FKGroup(parent: parent, onDelete: onDelete, columns: [(fromColumn, toColumn)])
                }
            }

            let child = Self.quoteIdentifier(table)
            for group in groups.values where group.onDelete == "CASCADE" {
                let parent = Self.quoteIdentifier(group.parent)
                // match-simple semantics: a row violates the FK only when
                // every FK column is non-null AND no parent row matches.
                let notNull = group.columns
                    .map { "\(Self.quoteIdentifier($0.from)) IS NOT NULL" }
                    .joined(separator: " AND ")
                let match = group.columns
                    .map { "\(parent).\(Self.quoteIdentifier($0.to)) = \(child).\(Self.quoteIdentifier($0.from))" }
                    .joined(separator: " AND ")
                try db.execute(sql: """
                DELETE FROM \(child)
                WHERE \(notNull)
                  AND NOT EXISTS (SELECT 1 FROM \(parent) WHERE \(match));
                """)
                removed += try Int.fetchOne(db, sql: "SELECT changes()") ?? 0
            }
        }
        return removed
    }

    /// Quote a trusted SQL identifier (table/column name from our own schema
    /// introspection) for safe interpolation into built SQL.
    private static func quoteIdentifier(_ name: String) -> String {
        "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func rebuildChatSubsystemV46(in db: Database) throws {
        for table in [
            "chat_transcript_items",
            "chat_turns",
            "chat_chunks",
            "chat_search",
            "chat_messages",
            "chats",
        ] {
            try db.execute(sql: "DROP TABLE IF EXISTS \(table);")
        }
        try createChatTablesV23(in: db)
        try createChatSearchTables(in: db)
        try createChatPhase2TablesV46(in: db)
    }

    /// Create the `wiki_metadata` key-value table (v37, issue #477). Stores
    /// one-time work flags like the link-reconcile version so they survive
    /// model recreation between launches. `IF NOT EXISTS` — idempotent for DBs
    /// rewound in testing.
    private static func createWikiMetadataTable(in db: Database) throws {
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS wiki_metadata (
            key   TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        """)
    }

    // MARK: - FTS5 drop (issue #634, v37 → v38)

    /// Drop the FTS5 external-content virtual tables + their sync triggers.
    /// Tantivy is now the sole BM25 leg (PR #649); the FTS5 leg has no readers.
    /// The `source_search` / `chat_search` content sidecars are kept as ordinary
    /// tables (still written by `upsertSourceSearch`/`upsertChatSearch` — they
    /// become harmless orphan writes). All `DROP` statements are `IF EXISTS` so
    /// a fresh DB forced through the ladder (which never created them at v13/v28)
    /// is a no-op. Mirrors the SQLiteWikiStore ladder's v37→v38 step.
    private static func dropFTS5TablesAndTriggers(in db: Database) throws {
        // Triggers first: a trigger on a content table references its FTS5
        // target, so dropping triggers before tables is the safe order. Each
        // trigger was created `IF NOT EXISTS`-guarded in `createFreshSchema` /
        // the v12→v13 / v27→v28 migration steps.
        let triggers = [
            "pages_fts_ai", "pages_fts_ad", "pages_fts_au",
            "sources_fts_ai", "sources_fts_ad", "sources_fts_au",
            "chats_fts_ai", "chats_fts_ad", "chats_fts_au",
        ]
        for trigger in triggers {
            try db.execute(sql: "DROP TRIGGER IF EXISTS \(trigger);")
        }
        // The virtual tables themselves (with their shadow b-trees).
        for table in ["pages_fts", "sources_fts", "chats_fts"] {
            try db.execute(sql: "DROP TABLE IF EXISTS \(table);")
        }
    }

    // MARK: - Data-migration helpers (v19 → v38)

    /// The v19→20 migration step (graph-model Phase 1): move source content
    /// out of the mutable `sources.content` column into immutable,
    /// content-addressed `blobs`, an append-only `source_versions` chain, a
    /// PROV-DM `agents`/`activities` substrate, and a single mutable `refs`
    /// pointer. Each existing source gets one v1 version + one ref + a blob
    /// whose hash reuses the v19 `content_hash` (same SHA-256). Then
    /// `sources.content` is DROPPED.
    ///
    /// Faithful translation of `SQLiteWikiStore.migrateV19ToV20`. All DML is
    /// inside one `db.inTransaction(.immediate)` (the GRDB equivalent of
    /// `withTransaction`): if the pre-migration assertion fails, the whole step
    /// rolls back harmlessly.
    private static func migrateV19ToV20(in db: Database) throws {
        try db.inTransaction(.immediate) {
            // 1. Create the five objects tables (idempotent — IF NOT EXISTS).
            try createObjectsTablesV20(in: db)

            let hasContentColumn = try Self.hasColumn("content", on: "sources", in: db)
            guard hasContentColumn else { return .commit }

            // 0. Pre-migration assertion (silent-data-loss guard).
            let unhashed = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM sources WHERE content_hash IS NULL OR content_hash = '';"
            ) ?? 0
            if unhashed != 0 {
                try Self.backfillContentHashes(in: db)
                let recheck = try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM sources WHERE content_hash IS NULL OR content_hash = '';"
                ) ?? 0
                guard recheck == 0 else {
                    throw WikiStoreError.unexpected(
                        "v20 migration: \(recheck) source(s) still lack a content_hash after backfill — refusing to drop content")
                }
            }

            // 2. Seed one legacy agent.
            let legacyAgentID = ULID.generate()
            try db.execute(
                sql: "INSERT INTO agents (id, kind, name) VALUES (?, 'software', 'legacy-import');",
                arguments: [legacyAgentID])

            // 3. For each existing source: blob + activity + v1 version + ref.
            let now = Date().timeIntervalSince1970
            struct SourceRow {
                let id: String; let content: Data; let hash: String
                let mime: String?; let byteSize: Int; let createdAt: Double
            }
            let sourceRows = try Row.fetchAll(db, sql: """
            SELECT id, content, content_hash, mime_type, byte_size, created_at
            FROM sources;
            """).map { row -> SourceRow in
                // GRDB's optional binding: `String?` is nil for SQL NULL.
                let mime: String? = row["mime_type"]
                return SourceRow(
                    id: row["id"],
                    content: row["content"],
                    hash: row["content_hash"],
                    mime: mime,
                    byteSize: row["byte_size"],
                    createdAt: row["created_at"]
                )
            }

            for source in sourceRows {
                try db.execute(
                    sql: "INSERT OR IGNORE INTO blobs (hash, byte_size, content) VALUES (?, ?, ?);",
                    arguments: [source.hash, source.byteSize, source.content])

                let activityID = ULID.generate()
                try db.execute(sql: """
                INSERT INTO activities (id, kind, agent_id, started_at, ended_at)
                VALUES (?, 'import', ?, ?, ?);
                """, arguments: [activityID, legacyAgentID, source.createdAt, source.createdAt])

                let versionID = ULID.generate()
                try db.execute(sql: """
                INSERT INTO source_versions (id, source_id, parent_id, blob_hash,
                                             mime_type, activity_id, fetched_at)
                VALUES (?, ?, NULL, ?, ?, ?, ?);
                """, arguments: [versionID, source.id, source.hash, source.mime, activityID, source.createdAt])

                try db.execute(sql: """
                INSERT INTO refs (kind, owner_id, version_id, generation, updated_at)
                VALUES ('source-content', ?, ?, 1, ?);
                """, arguments: [source.id, versionID, now])
            }

            // 4. Drop the content column.
            try db.execute(sql: "ALTER TABLE sources DROP COLUMN content;")
        return .commit
        }
    }

    /// The v20→21 migration step (graph-model Phase 2). CAS-moves each legacy
    /// row's inline `content` into a blob. Faithful translation of
    /// `SQLiteWikiStore.migrateV20ToV21`.
    private static func migrateV20ToV21(in db: Database) throws {
        try db.inTransaction(.immediate) {
            let hasSMV = try Self.tableExists("source_markdown_versions", in: db)
            guard hasSMV else { return .commit }

            for (col, decl) in [
                ("activity_id", "TEXT REFERENCES activities(id)"),
                ("source_version_id", "TEXT"),
                ("blob_hash", "TEXT REFERENCES blobs(hash)"),
                ("mime_type", "TEXT NOT NULL DEFAULT 'text/markdown'"),
            ] {
                let present = try Self.hasColumn(col, on: "source_markdown_versions", in: db)
                guard !present else { continue }
                try db.execute(sql: "ALTER TABLE source_markdown_versions ADD COLUMN \(col) \(decl);")
            }

            let unmigrated = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM source_markdown_versions WHERE blob_hash IS NULL;"
            ) ?? 0
            guard unmigrated != 0 else { return .commit }

            let legacyAgentID: String
            if let existing = try String.fetchOne(
                db,
                sql: "SELECT id FROM agents WHERE name = ? LIMIT 1;",
                arguments: [ExtractionBackend.legacyAgentName]
            ) {
                legacyAgentID = existing
            } else {
                legacyAgentID = ULID.generate()
                try db.execute(
                    sql: "INSERT INTO agents (id, kind, name) VALUES (?, 'software', ?);",
                    arguments: [legacyAgentID, ExtractionBackend.legacyAgentName])
            }

            struct LegacyRow {
                let id: String; let fileID: String
                let content: String; let origin: String; let createdAt: Double
            }
            let rows = try Row.fetchAll(db, sql: """
            SELECT id, file_id, content, origin, created_at
            FROM source_markdown_versions WHERE blob_hash IS NULL;
            """).map { row -> LegacyRow in
                LegacyRow(
                    id: row["id"], fileID: row["file_id"],
                    content: row["content"], origin: row["origin"],
                    createdAt: row["created_at"])
            }
            for row in rows {
                guard !row.content.isEmpty else {
                    throw WikiStoreError.unexpected(
                        "v21 migration: source_markdown_versions row \(row.id) has empty content — refusing to backfill")
                }
            }

            for row in rows {
                let data = Data(row.content.utf8)
                let hash = portableSHA256( data)
                    .map { String(format: "%02x", $0) }.joined()

                try db.execute(
                    sql: "INSERT OR IGNORE INTO blobs (hash, byte_size, content) VALUES (?, ?, ?);",
                    arguments: [hash, Int64(data.count), data])

                var activityID: String? = nil
                if SourceMarkdownOrigin(rawValue: row.origin) == .extraction {
                    let id = ULID.generate()
                    try db.execute(sql: """
                    INSERT INTO activities (id, kind, agent_id, started_at, ended_at)
                    VALUES (?, 'extract', ?, ?, ?);
                    """, arguments: [id, legacyAgentID, row.createdAt, row.createdAt])
                    activityID = id
                }

                var sourceVersionID: SourceVersionID?
                if let svID = try String.fetchOne(
                    db,
                    sql: """
                    SELECT sv.id
                    FROM refs r
                    JOIN source_versions sv ON sv.id = r.version_id
                    WHERE r.kind = 'source-content' AND r.owner_id = ?;
                    """,
                    arguments: [row.fileID]
                ) {
                    sourceVersionID = SourceVersionID(rawValue: svID)
                } else if let svID = try String.fetchOne(
                    db,
                    sql: "SELECT id FROM source_versions WHERE source_id = ? ORDER BY id DESC LIMIT 1;",
                    arguments: [row.fileID]
                ) {
                    sourceVersionID = SourceVersionID(rawValue: svID)
                }

                try db.execute(sql: """
                UPDATE source_markdown_versions
                   SET blob_hash = ?, activity_id = ?, source_version_id = ?,
                       mime_type = 'text/markdown', content = ''
                 WHERE id = ?;
                """, arguments: [hash, activityID, sourceVersionID?.rawValue, row.id])
            }
        return .commit
        }
    }

    /// The v21→v22 migration step (graph-model Phase 4 foundation):
    /// `sources.role` + `source_links` rebuild. Faithful translation of
    /// `SQLiteWikiStore.migrateV21ToV22`.
    private static func migrateV21ToV22(in db: Database) throws {
        try db.inTransaction(.immediate) {
            let hasRole = try Self.hasColumn("role", on: "sources", in: db)
            guard !hasRole else { return .commit }

            try db.execute(sql: "ALTER TABLE sources ADD COLUMN role TEXT NOT NULL DEFAULT 'primary';")

            let hasSourceLinks = try Self.tableExists("source_links", in: db)
            guard hasSourceLinks else { return .commit }
            let hasRoleCol = try Self.hasColumn("role", on: "source_links", in: db)
            guard !hasRoleCol else { return .commit }
            try db.execute(sql: "ALTER TABLE source_links RENAME TO source_links_v21;")
            try db.execute(sql: """
            CREATE TABLE source_links (
                from_page_id TEXT NOT NULL REFERENCES pages(id),
                to_source_id TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
                link_text    TEXT NOT NULL,
                role         TEXT NOT NULL DEFAULT 'cite',
                pinned_version_id TEXT
            );
            """)
            try db.execute(sql: """
            INSERT INTO source_links (from_page_id, to_source_id, link_text, role, pinned_version_id)
            SELECT from_page_id, to_source_id, link_text, 'cite', NULL FROM source_links_v21;
            """)
            try db.execute(sql: "DROP TABLE source_links_v21;")
            try db.execute(sql: """
            CREATE UNIQUE INDEX source_links_edge
                ON source_links(from_page_id, to_source_id, role,
                                COALESCE(pinned_version_id, ''));
            """)
        return .commit
        }
    }

    /// The v22→23 step: canonicalize `[[…]]` links to ULID-stable form.
    /// Faithful translation of `SQLiteWikiStore.migrateV22ToV23`.
    ///
    /// Uses `_Locked` resolver variants that take a `Database` directly — the
    /// public resolvers re-enter `dbWriter.read` and would deadlock inside a
    /// `writeWithoutTransaction` migration.
    private func migrateV22ToV23(in db: Database) throws {
        try db.inTransaction(.immediate) {
            let hasPages = try Self.tableExists("pages", in: db)
            guard hasPages else { return .commit }

            let hasSources = try Self.tableExists("sources", in: db)
            let resolveSource: (String) throws -> SourceID? = hasSources
                ? { [self] in try self.resolveSourceByNameLocked($0, in: db) }
                : { _ in nil }

            let hasChats = try Self.tableExists("chats", in: db)
            let resolveChat: (String) throws -> ChatID? = hasChats
                ? { [self] in try self.resolveChatByTitleLocked($0, in: db) }
                : { _ in nil }

            let rows = try Row.fetchAll(db, sql: "SELECT id, body_markdown FROM pages;")
            let now = Date().timeIntervalSince1970
            for row in rows {
                let id: String = row["id"]
                let body: String = row["body_markdown"]
                guard let canonical = try WikiLinkRewriter.canonicalize(
                    in: body,
                    resolvePage: { [self] in try self.resolveTitleToIDLocked($0, in: db) },
                    resolveSource: resolveSource,
                    resolveChat: resolveChat) else { continue }
                try db.execute(sql: """
                UPDATE pages SET body_markdown = ?, updated_at = ?, version = version + 1 WHERE id = ?;
                """, arguments: [canonical, now, id])
            }
        return .commit
        }
    }

    /// The v28→29 step: rewrite `kind = 'ask'` → `'edit'`.
    private static func migrateV28ToV29(in db: Database) throws {
        let hasChats = try Self.tableExists("chats", in: db)
        guard hasChats else { return }
        try db.execute(sql: "UPDATE chats SET kind = 'edit' WHERE kind = 'ask';")
    }

    /// The v29→30 migration step (W0 — page versioning).
    /// Faithful translation of `SQLiteWikiStore.migrateV29ToV30`.
    private func migrateV29ToV30(in db: Database) throws {
        try db.inTransaction(.immediate) {
            try Self.createPageVersionsV30(in: db)

            let refsExists = try Self.tableExists("refs", in: db)
            if refsExists {
                let refsSQL = try Self.queryScalarText(
                    "SELECT sql FROM sqlite_master WHERE type='table' AND name='refs';", in: db)
                if !refsSQL.contains("CHECK") {
                    try db.execute(sql: """
                    CREATE TABLE _refs_new (
                        kind       TEXT NOT NULL CHECK (kind IN ('source-content','source-derived','page-content')),
                        owner_id   TEXT NOT NULL,
                        version_id TEXT NOT NULL,
                        generation INTEGER NOT NULL DEFAULT 1,
                        updated_at REAL NOT NULL,
                        PRIMARY KEY (kind, owner_id)
                    );
                    """)
                    try db.execute(sql: "INSERT INTO _refs_new (kind, owner_id, version_id, generation, updated_at) SELECT kind, owner_id, version_id, generation, updated_at FROM refs;")
                    try db.execute(sql: "DROP TABLE refs;")
                    try db.execute(sql: "ALTER TABLE _refs_new RENAME TO refs;")
                }
            } else {
                try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS refs (
                    kind       TEXT NOT NULL CHECK (kind IN ('source-content','source-derived','page-content')),
                    owner_id   TEXT NOT NULL,
                    version_id TEXT NOT NULL,
                    generation INTEGER NOT NULL DEFAULT 1,
                    updated_at REAL NOT NULL,
                    PRIMARY KEY (kind, owner_id)
                );
                """)
            }

            let pageCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM page_versions;") ?? 0
            guard pageCount == 0 else { return .commit }

            let hasPages = try Self.tableExists("pages", in: db)
            guard hasPages else { return .commit }

            let legacyAgentID = try legacyImportAgentID(on: db)

            struct PageRow {
                let id: String; let title: String; let body: Data; let createdAt: Double
            }
            let pages = try Row.fetchAll(db, sql: """
            SELECT id, title, body_markdown, created_at FROM pages;
            """).map { row -> PageRow in
                PageRow(
                    id: row["id"], title: row["title"],
                    body: Data((row["body_markdown"] as String).utf8), createdAt: row["created_at"])
            }

            for page in pages {
                let hash = portableSHA256( page.body)
                    .map { String(format: "%02x", $0) }.joined()

                try db.execute(
                    sql: "INSERT OR IGNORE INTO blobs (hash, byte_size, content) VALUES (?, ?, ?);",
                    arguments: [hash, Int64(page.body.count), page.body])

                let activityID = ULID.generate()
                try db.execute(sql: """
                INSERT INTO activities (id, kind, agent_id, started_at, ended_at)
                VALUES (?, 'import', ?, ?, ?);
                """, arguments: [activityID, legacyAgentID, page.createdAt, page.createdAt])

                let versionID = ULID.generate()
                try db.execute(sql: """
                INSERT INTO page_versions (id, page_id, parent_id, blob_hash, title, activity_id, saved_at)
                VALUES (?, ?, NULL, ?, ?, ?, ?);
                """, arguments: [versionID, page.id, hash, page.title, activityID, page.createdAt])
            }
        return .commit
        }
    }

    /// v32 → v33 (#131): provenance columns.
    private static func migrateV32ToV33(in db: Database) throws {
        try db.inTransaction(.immediate) {
            let hasPages = try Self.tableExists("pages", in: db)
            if hasPages {
                let pagesCols = try tableColumnInfo("pages", in: db)
                if !pagesCols.contains("created_by") {
                    try db.execute(sql: "ALTER TABLE pages ADD COLUMN created_by TEXT;")
                }
                if !pagesCols.contains("last_edited_by") {
                    try db.execute(sql: "ALTER TABLE pages ADD COLUMN last_edited_by TEXT;")
                }
            }
            let hasSMV = try Self.tableExists("source_markdown_versions", in: db)
            if hasSMV {
                let smvCols = try tableColumnInfo("source_markdown_versions", in: db)
                if !smvCols.contains("technique") {
                    try db.execute(sql: "ALTER TABLE source_markdown_versions ADD COLUMN technique TEXT;")
                }
            }
        return .commit
        }
    }

    /// v33 → v34 (#multi-writer-hardening Phase 3 — head-ref invariant).
    /// Faithful translation of `SQLiteWikiStore.migrateV33ToV34`.
    private func migrateV33ToV34(in db: Database) throws {
        try db.inTransaction(.immediate) {
            let hasPages = try Self.tableExists("pages", in: db)
            guard hasPages else { return .commit }
            let hasRefs = try Self.tableExists("refs", in: db)
            guard hasRefs else { return .commit }

            let legacyAgentID = try legacyImportAgentID(on: db)
            let now = Date().timeIntervalSince1970

            struct PageRow {
                let id: String; let title: String; let body: Data; let createdAt: Double
            }
            let pages = try Row.fetchAll(db, sql: """
            SELECT p.id, p.title, p.body_markdown, p.created_at
            FROM pages p
            WHERE NOT EXISTS (
                SELECT 1 FROM refs r
                WHERE r.kind = 'page-content' AND r.owner_id = p.id
            );
            """).map { row -> PageRow in
                PageRow(
                    id: row["id"], title: row["title"],
                    body: Data((row["body_markdown"] as String).utf8), createdAt: row["created_at"])
            }

            guard !pages.isEmpty else { return .commit }

            for page in pages {
                var headVersionID: String
                if let maxID = try String.fetchOne(
                    db,
                    sql: "SELECT id FROM page_versions WHERE page_id = ? ORDER BY id DESC LIMIT 1;",
                    arguments: [page.id]
                ) {
                    headVersionID = maxID
                } else {
                    let hash = portableSHA256( page.body)
                        .map { String(format: "%02x", $0) }.joined()

                    try db.execute(
                        sql: "INSERT OR IGNORE INTO blobs (hash, byte_size, content) VALUES (?, ?, ?);",
                        arguments: [hash, Int64(page.body.count), page.body])

                    let activityID = ULID.generate()
                    try db.execute(sql: """
                    INSERT INTO activities (id, kind, agent_id, started_at, ended_at)
                    VALUES (?, 'import', ?, ?, ?);
                    """, arguments: [activityID, legacyAgentID, page.createdAt, page.createdAt])

                    headVersionID = ULID.generate()
                    try db.execute(sql: """
                    INSERT INTO page_versions (id, page_id, parent_id, blob_hash, title, activity_id, saved_at)
                    VALUES (?, ?, NULL, ?, ?, ?, ?);
                    """, arguments: [headVersionID, page.id, hash, page.title, activityID, page.createdAt])
                }

                try db.execute(sql: """
                INSERT INTO refs (kind, owner_id, version_id, generation, updated_at)
                VALUES ('page-content', ?, ?, 1, ?);
                """, arguments: [page.id, headVersionID, now])
            }
        return .commit
        }
    }

    /// v34 → v35 (#multi-writer-hardening Phase 5 — created-page staging).
    private static func migrateV34ToV35(in db: Database) throws {
        let columns = try tableColumnInfo("workspace_refs", in: db)
        guard !columns.contains("blob_hash") else { return }

        try db.inTransaction(.immediate) {
            try db.execute(sql: """
            CREATE TABLE _workspace_refs_new (
                workspace_id  TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
                kind           TEXT NOT NULL CHECK (kind = 'page-content'),
                owner_id       TEXT NOT NULL,
                base_version_id TEXT,
                version_id     TEXT,
                blob_hash      TEXT REFERENCES blobs(hash),
                title          TEXT,
                updated_at     REAL NOT NULL,
                PRIMARY KEY (workspace_id, kind, owner_id)
            );
            """)
            try db.execute(sql: """
            INSERT INTO _workspace_refs_new
                (workspace_id, kind, owner_id, base_version_id, version_id, blob_hash, title, updated_at)
            SELECT workspace_id, kind, owner_id, base_version_id, version_id, NULL, NULL, updated_at
            FROM workspace_refs;
            """)
            try db.execute(sql: "DROP TABLE workspace_refs;")
            try db.execute(sql: "ALTER TABLE _workspace_refs_new RENAME TO workspace_refs;")
        return .commit
        }
    }

    /// The v52→53 migration step: drop the chat-level one-line answer
    /// summary columns (issue #411 successor). The mirrored `chats.summary`
    /// is no longer read anywhere; per-message summaries in `chat_messages`
    /// (which feed the outline) are unaffected.
    private static func dropChatSummaryColumnsV53(in db: Database) throws {
        let columns = try tableColumnInfo("chats", in: db)
        guard columns.contains("summary") || columns.contains("summary_at") else { return }

        if columns.contains("summary") {
            try db.execute(sql: "ALTER TABLE chats DROP COLUMN summary;")
        }
        if columns.contains("summary_at") {
            try db.execute(sql: "ALTER TABLE chats DROP COLUMN summary_at;")
        }
    }

    /// The v53→54 migration step (issue #1266 — summary onto transcript
    /// items + bounded legacy preamble compensations). Idempotent: every
    /// schema change is guarded, and the backfills converge.
    private static func moveMessageSummaryToTranscriptItemsV54(in db: Database) throws {
        // 0. The v46 rebuild guarantees this table exists on every real
        //    ladder path; create it for partial synthetic schemas so the
        //    step stays total (at the historical v46 shape — the ALTERs
        //    below then converge it).
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS chat_transcript_items (
            chat_id               TEXT NOT NULL REFERENCES chats(id) ON DELETE CASCADE,
            cursor                INTEGER NOT NULL,
            item_kind             TEXT NOT NULL,
            item_json             TEXT NOT NULL,
            projected_event_json  TEXT,
            projected_text        TEXT NOT NULL DEFAULT '',
            created_at            REAL NOT NULL,
            PRIMARY KEY (chat_id, cursor)
        ) WITHOUT ROWID;
        """)

        // 1. Add the summary columns. Guarded so fresh-schema databases
        //    (`createChatTranscriptItemsV54` already carries the trio) and
        //    re-runs pass through.
        if !(try hasColumn("summary", on: "chat_transcript_items", in: db)) {
            try db.execute(sql: "ALTER TABLE chat_transcript_items ADD COLUMN summary TEXT;")
        }
        if !(try hasColumn("summary_kind", on: "chat_transcript_items", in: db)) {
            try db.execute(sql: "ALTER TABLE chat_transcript_items ADD COLUMN summary_kind TEXT;")
        }
        if !(try hasColumn("summary_at", on: "chat_transcript_items", in: db)) {
            try db.execute(sql: "ALTER TABLE chat_transcript_items ADD COLUMN summary_at REAL;")
        }

        // 2. Backfill through the documented seq↔cursor mapping: the dense
        //    zero-based `chat_messages.seq` is the one-based durable
        //    transcript cursor minus one. Legacy-only chats (no transcript
        //    items) simply have nothing to backfill into. Guarded on the
        //    source trio existing: `chat_messages` carried it from v40
        //    through v53, but a schema created fresh at ≥54 never had it
        //    (and a v52-era DB reaching this step through the ladder cannot
        //    backfill what was already dropped).
        if try hasColumn("summary", on: "chat_messages", in: db),
           try hasColumn("summary_kind", on: "chat_messages", in: db),
           try hasColumn("summary_at", on: "chat_messages", in: db) {
            try db.execute(sql: """
            UPDATE chat_transcript_items
            SET summary = (
                    SELECT m.summary FROM chat_messages AS m
                    WHERE m.chat_id = chat_transcript_items.chat_id
                      AND m.seq = chat_transcript_items.cursor - 1),
                summary_kind = (
                    SELECT m.summary_kind FROM chat_messages AS m
                    WHERE m.chat_id = chat_transcript_items.chat_id
                      AND m.seq = chat_transcript_items.cursor - 1),
                summary_at = (
                    SELECT m.summary_at FROM chat_messages AS m
                    WHERE m.chat_id = chat_transcript_items.chat_id
                      AND m.seq = chat_transcript_items.cursor - 1)
            WHERE summary IS NULL;
            """)
        }

        // 3a. Sanitize the moved summaries. Rows written before bb3e7884 can
        //    carry the skills-budget warning the summarizer now strips at
        //    derivation time. Warning-only summaries NULL back to
        //    unsummarized so the summarizer recomputes them clean.
        let movedSummaries = try Row.fetchAll(db, sql: """
        SELECT chat_id, cursor, summary FROM chat_transcript_items
        WHERE summary IS NOT NULL;
        """)
        for row in movedSummaries {
            let chatID: String = row["chat_id"]
            let cursor: Int64 = row["cursor"]
            let raw: String = row["summary"]
            let cleaned = AgentPresentationPreamble.visibleText(raw, policy: .completeOnly)
            if let cleaned, !cleaned.isEmpty {
                guard cleaned != raw else { continue }
                try db.execute(sql: """
                UPDATE chat_transcript_items SET summary = ?
                WHERE chat_id = ? AND cursor = ?;
                """, arguments: [cleaned, chatID, cursor])
            } else {
                // Warning-only (visibleText yields nil when nothing
                // substantive remains) or empty: unsummarize the row.
                try db.execute(sql: """
                UPDATE chat_transcript_items
                SET summary = NULL, summary_kind = NULL, summary_at = NULL
                WHERE chat_id = ? AND cursor = ?;
                """, arguments: [chatID, cursor])
            }
        }

        // 3b. Sanitize stored titles. Rows written before 7937b383 store the
        //    warning as (part of) the title. Warning-only titles rewrite to
        //    the provisional question title (exactly what first-send titling
        //    would have written); when no question is recoverable the row
        //    rewrites to genuinely untitled (issue #1265) — displayed as
        //    "New Chat" by the fallback, but retriable by later automatic
        //    title writes. The `chat_search` sidecar carries a title copy,
        //    so it is rewritten in the same pass.
        let chatTitles = try Row.fetchAll(db, sql: "SELECT id, title FROM chats;")
        for row in chatTitles {
            let chatID: String = row["id"]
            let raw: String = row["title"]
            guard !raw.isEmpty else { continue }
            let cleaned = AgentPresentationPreamble.visibleText(raw, policy: .completeOnly)
            let replacement: String?
            switch cleaned {
            case .some(let visible) where !visible.isEmpty && visible != raw:
                // Content-bearing tainted title: keep the cleaned remainder.
                replacement = visible
            case .some(let visible) where !visible.isEmpty:
                // Clean title, already correct.
                replacement = nil
            case .some, .none:
                // Warning-only title (visibleText yields nil when nothing
                // substantive remains): recover the provisional question
                // title — exactly what first-send titling would have
                // written; when no question is recoverable, rewrite to
                // genuinely untitled (issue #1265): the display fallback
                // renders "New Chat", and later automatic title writes can
                // still name the row.
                let firstUserText = try String.fetchOne(db, sql: """
                SELECT text FROM chat_messages
                WHERE chat_id = ? AND role = 'user'
                ORDER BY seq ASC LIMIT 1;
                """, arguments: [chatID])
                replacement = firstUserText
                    .flatMap { ChatSummary.title(fromFirstMessage: $0) } ?? ""
            }
            guard let replacement else { continue }
            try db.execute(sql: "UPDATE chats SET title = ? WHERE id = ?;",
                           arguments: [replacement, chatID])
            try db.execute(sql: "UPDATE chat_search SET title = ? WHERE chat_id = ?;",
                           arguments: [replacement, chatID])
        }

        // 4. Drop the summary columns from `chat_messages`. After this the
        //    compatibility projection carries no app-owned state.
        let messageColumns = try tableColumnInfo("chat_messages", in: db)
        for column in ["summary", "summary_kind", "summary_at"]
        where messageColumns.contains(column) {
            try db.execute(sql: "ALTER TABLE chat_messages DROP COLUMN \(column);")
        }
    }

    /// The v35→36 migration step (issue #411 — chat summary).
    private static func migrateV35ToV36(in db: Database) throws {
        let columns = try tableColumnInfo("chats", in: db)
        guard !columns.contains("summary") else { return }

        try db.inTransaction(.immediate) {
            try db.execute(sql: "ALTER TABLE chats ADD COLUMN summary TEXT;")
            try db.execute(sql: "ALTER TABLE chats ADD COLUMN summary_at REAL;")
        return .commit
        }
    }

    /// One-time backfill for the v18→19 step: hash every existing source's
    /// `content` (SHA-256, hex) into the new `content_hash` column.
    private static func backfillContentHashes(in db: Database) throws {
        let hasContentColumn = try Self.hasColumn("content", on: "sources", in: db)
        guard hasContentColumn else { return }

        struct SourceRow { let id: String; let data: Data }
        let rows = try Row.fetchAll(db, sql: "SELECT id, content FROM sources;")
            .map { row -> SourceRow in
                SourceRow(id: row["id"], data: row["content"])
            }
        for row in rows {
            let hash = portableSHA256( row.data)
                .map { String(format: "%02x", $0) }.joined()
            try db.execute(
                sql: "UPDATE sources SET content_hash = ? WHERE id = ?;",
                arguments: [hash, row.id])
        }
    }

    /// The v17→18 sweep: rewrite unlinkable page titles and source display names.
    private func sanitizeStoredNames(in db: Database) throws {
        let now = Date().timeIntervalSince1970

        let pages = try Row.fetchAll(db, sql: "SELECT id, title FROM pages;")
            .map { row -> (id: String, title: String) in
                (id: row["id"], title: row["title"])
            }
        for page in pages where !WikiNameRules.isLinkable(page.title) {
            let clean = WikiNameRules.sanitized(page.title)
            let slug = try uniqueSlug(from: clean, id: PageID(rawValue: page.id), on: db)
            try db.execute(sql: """
            UPDATE pages SET title = ?, slug = ?, updated_at = ?,
                             version = version + 1 WHERE id = ?;
            """, arguments: [clean, slug, now, page.id])
        }

        let sources = try Row.fetchAll(
            db, sql: "SELECT id, COALESCE(display_name, filename) FROM sources;"
        ).map { row -> (id: String, effectiveName: String) in
            (id: row["id"], effectiveName: row[1])
        }
        for source in sources where !WikiNameRules.isLinkable(source.effectiveName) {
            try db.execute(sql: """
            UPDATE sources SET display_name = ?, updated_at = ?,
                               version = version + 1 WHERE id = ?;
            """, arguments: [WikiNameRules.sanitized(source.effectiveName), now, source.id])
        }
    }

    // MARK: - Locked resolvers (Database-taking, no dbWriter re-entry)

    /// `resolveTitleToID` taking a `Database` directly — safe to call from
    /// inside a migration. The public `resolveTitleToID(_:)` re-enters
    /// `dbWriter.read` and would deadlock.
    private func resolveTitleToIDLocked(_ title: String, in db: Database) throws -> PageID? {
        if let id = try String.fetchOne(
            db,
            sql: "SELECT id FROM pages WHERE title = ? COLLATE NOCASE ORDER BY id ASC LIMIT 1;",
            arguments: [title]
        ) {
            return PageID(rawValue: id)
        }
        return nil
    }

    /// `resolveSourceByName` taking a `Database` directly. Faithful port of
    /// `SQLiteWikiStore.resolveSourceByName` (3-pass: exact → extension-stripped
    /// → loose-key unique). Safe to call from inside a `mutate`/transaction
    /// closure — never re-enters `dbWriter`.
    private func resolveSourceByNameLocked(_ displayName: String, in db: Database) throws -> SourceID? {
        // Pass 1: exact (display_name or filename) match, newest first.
        if let id = try String.fetchOne(
            db,
            sql: """
            SELECT id FROM sources
            WHERE COALESCE(display_name, filename) = ? COLLATE NOCASE
               OR filename = ? COLLATE NOCASE
            ORDER BY updated_at DESC LIMIT 1;
            """,
            arguments: [displayName, displayName]
        ) {
            return SourceID(rawValue: id)
        }
        // Issue #908: imports from the pre-short-ID File Provider projection
        // cite sources as `<filename>–<full-source-id>.md`. Preserve exact
        // filename precedence above, then resolve this legacy presentation
        // form by its embedded source ID when that row still exists.
        if let projectedID = WikiLinkResolver.legacySourceProjectionID(from: displayName),
           let id = try String.fetchOne(
                db,
                sql: "SELECT id FROM sources WHERE id = ? LIMIT 1;",
                arguments: [projectedID.rawValue]
           ) {
            return SourceID(rawValue: id)
        }
        // Pass 2 + 3: scan all sources — extension-stripped match (immediate)
        // and loose-key collection (unique-only at the end).
        let queryLooseKey = WikiNameRules.looseMatchKey(displayName)
        var looseMatches: [SourceID] = []
        let rows = try Row.fetchAll(
            db,
            sql: "SELECT id, COALESCE(display_name, filename) AS name FROM sources ORDER BY updated_at DESC;"
        )
        for row in rows {
            let id: String = row["id"]
            let name: String = row["name"]
            if (name as NSString).deletingPathExtension.caseInsensitiveCompare(displayName) == .orderedSame {
                return SourceID(rawValue: id)
            }
            if !queryLooseKey.isEmpty, WikiNameRules.looseMatchKey(name) == queryLooseKey {
                looseMatches.append(SourceID(rawValue: id))
            }
        }
        // Pass 3: lenient, unique-only.
        return looseMatches.count == 1 ? looseMatches[0] : nil
    }

    /// Resolve a parsed link's target to an id, trying every candidate
    /// (name, fragment) reading of the raw target — longest name first — via
    /// `WikiLinkResolver`, so names containing `#` resolve whole. Ported from
    /// `SQLiteWikiStore.resolveLinkTarget`, but takes a `Database` and a
    /// resolver closure `(String, Database) throws -> ID?` (the `*Locked`
    /// variants) so it can run inside the write transaction without re-entering
    /// `dbWriter`.
    private func resolveLinkTarget<ID>(
        _ link: ParsedLink,
        using resolve: (String, Database) throws -> ID?,
        in db: Database
    ) throws -> ID? {
        let raw = link.fragment.map { "\(link.target)#\($0)" } ?? link.target
        for split in WikiLinkResolver.candidateSplits(of: raw) {
            if let id = try resolve(split.base, db) { return id }
        }
        return nil
    }

    /// If `link.target` is a canonical ULID naming an existing row, return that
    /// id directly (Phase 5). Ported from `SQLiteWikiStore.canonicalLinkID` but
    /// does the existence check via `String.fetchOne` rather than the public
    /// `getPage`/`getSource` (those open their own `dbWriter.read` and would
    /// re-enter). Returns `nil` for non-canonical targets or ids naming no row
    /// so the caller can fall back to name resolution.
    private func canonicalLinkID(_ link: ParsedLink, in db: Database) throws -> PageID? {
        guard WikiLinkParser.isCanonicalULID(link.target) else { return nil }
        let id = PageID(rawValue: link.target)
        switch link.linkType {
        case .page:
            return try String.fetchOne(
                db, sql: "SELECT id FROM pages WHERE id = ?;", arguments: [id.rawValue]
            ) != nil ? id : nil
        case .source:
            return try String.fetchOne(
                db, sql: "SELECT id FROM sources WHERE id = ?;", arguments: [id.rawValue]
            ) != nil ? id : nil
        case .chat:
            return try String.fetchOne(
                db, sql: "SELECT id FROM chats WHERE id = ?;", arguments: [id.rawValue]
            ) != nil ? id : nil
        }
    }

    /// The derived-markdown chain (`[smvID]`) for `sourceID`, ULID-asc =
    /// chronological (index 0 = v1). Locked variant of
    /// `SQLiteWikiStore.derivedVersionIDs` — runs against the given `db`.
    private func derivedVersionIDsLocked(sourceID: SourceID, in db: Database) throws -> [SourceMarkdownVersionID] {
        let rows = try String.fetchAll(
            db,
            sql: "SELECT id FROM source_markdown_versions WHERE file_id = ? ORDER BY id ASC;",
            arguments: [sourceID.rawValue]
        )
        return rows.map { SourceMarkdownVersionID(rawValue: $0) }
    }

    /// Resolve an `@vN` ordinal (1-based) to the concrete smv id for
    /// `sourceID`, or `nil` when out of range. Locked variant of
    /// `SQLiteWikiStore.resolveVersionPin` — runs against the given `db`.
    private func resolveVersionPin(
        _ pin: String, sourceID: SourceID, in db: Database
    ) throws -> SourceMarkdownVersionID? {
        guard let ordinal = Int(pin), ordinal >= 1 else { return nil }
        let ids = try derivedVersionIDsLocked(sourceID: sourceID, in: db)
        let idx = ordinal - 1
        return idx < ids.count ? ids[idx] : nil
    }

    /// `resolveChatByTitle` taking a `Database` directly.
    private func resolveChatByTitleLocked(_ title: String, in db: Database) throws -> ChatID? {
        if let id = try String.fetchOne(
            db,
            sql: "SELECT id FROM chats WHERE title = ? COLLATE NOCASE ORDER BY id ASC LIMIT 1;",
            arguments: [title]
        ) {
            return ChatID(rawValue: id)
        }
        return nil
    }

    /// Build the complete current schema (v47 end-state) on a fresh `Database`.
    /// Mirrors `SQLiteWikiStore.createFreshSchemaV20()` + the additive tables
    /// from v23–v47. All DDL is `IF NOT EXISTS`-guarded so re-running on an
    /// already-current DB is a no-op (idempotent for GRDB's migrator).
    private static func createFreshSchema(on db: Database) throws {
        let now = Date().timeIntervalSince1970

        // Core page model.
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS pages (
            id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            slug TEXT NOT NULL,
            body_markdown TEXT NOT NULL DEFAULT '',
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            version INTEGER NOT NULL DEFAULT 1,
            created_by TEXT,
            last_edited_by TEXT
        );
        """)
        try db.execute(sql: "CREATE UNIQUE INDEX IF NOT EXISTS pages_slug_unique ON pages(slug);")

        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS attachments (
            id TEXT PRIMARY KEY,
            page_id TEXT,
            filename TEXT NOT NULL,
            mime_type TEXT,
            data BLOB NOT NULL,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            version INTEGER NOT NULL DEFAULT 1,
            FOREIGN KEY(page_id) REFERENCES pages(id)
        );
        """)

        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS page_links (
            from_page_id TEXT NOT NULL,
            to_page_id TEXT NOT NULL,
            link_text TEXT NOT NULL,
            PRIMARY KEY (from_page_id, to_page_id),
            FOREIGN KEY(from_page_id) REFERENCES pages(id),
            FOREIGN KEY(to_page_id) REFERENCES pages(id)
        );
        """)

        // Sources — final shape (v2 + v6 + v9 + v10 + v19 + v20 + v55).
        // v20: the `content` column is GONE — bytes live in immutable `blobs`.
        // v55: the Zotero-named provenance columns are the provider-neutral
        // `external_item_key`/`external_item_title`, and the fetcher
        // lifecycle (`fetch_state` + its exact `fetch_producer`) rides on
        // the source row.
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS sources (
            id TEXT PRIMARY KEY,
            filename TEXT NOT NULL,
            ext TEXT NOT NULL DEFAULT '',
            mime_type TEXT,
            byte_size INTEGER NOT NULL,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            version INTEGER NOT NULL DEFAULT 1,
            ingested_at REAL,
            external_item_key TEXT,
            external_item_title TEXT,
            display_name TEXT,
            content_hash TEXT,
            role TEXT NOT NULL DEFAULT 'primary',
            fetch_state TEXT,
            fetch_producer TEXT
        );
        """)
        try db.execute(sql: "CREATE INDEX IF NOT EXISTS ingested_files_created ON sources(created_at);")
        try db.execute(sql: "CREATE INDEX IF NOT EXISTS sources_content_hash ON sources(content_hash);")

        // Processed-markdown version chain (v8, v10 rename).
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS source_markdown_versions (
            id                TEXT PRIMARY KEY,
            file_id           TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
            parent_id         TEXT,
            origin            TEXT NOT NULL,
            note              TEXT,
            created_at        REAL NOT NULL,
            activity_id       TEXT REFERENCES activities(id),
            source_version_id TEXT,
            blob_hash         TEXT REFERENCES blobs(hash),
            mime_type         TEXT NOT NULL DEFAULT 'text/markdown',
            technique         TEXT
        );
        """)
        try db.execute(sql: """
        CREATE INDEX IF NOT EXISTS file_markdown_versions_file
            ON source_markdown_versions(file_id, id);
        """)

        // source_links (v10 create, v11 cascade, v22 rowid + role/pin).
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS source_links (
            from_page_id TEXT NOT NULL REFERENCES pages(id),
            to_source_id TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
            link_text    TEXT NOT NULL,
            role         TEXT NOT NULL DEFAULT 'cite',
            pinned_version_id TEXT
        );
        """)
        try db.execute(sql: """
        CREATE UNIQUE INDEX IF NOT EXISTS source_links_edge
            ON source_links(from_page_id, to_source_id, role,
                            COALESCE(pinned_version_id, ''));
        """)

        // Singleton documents (seeded) + append-only log.
        // Note: system_prompt table removed in v42 → always use compiled default.
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS log (
            id TEXT PRIMARY KEY,
            ts REAL NOT NULL,
            kind TEXT NOT NULL,
            title TEXT NOT NULL,
            note TEXT
        );
        """)
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS wiki_index (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            body_markdown TEXT NOT NULL DEFAULT '',
            updated_at REAL NOT NULL,
            version INTEGER NOT NULL DEFAULT 1
        );
        """)
        // Seed the singletons (guarded so existing rows are untouched).
        // Note: system_prompt table removed in v42 → always use compiled default.
        try db.execute(sql: """
        INSERT OR IGNORE INTO wiki_index (id, body_markdown, updated_at, version)
        VALUES (1, ?, ?, 1);
        """, arguments: [WikiIndex.defaultBody, now])

        // Wiki strategy (v56) — the per-wiki editorial instructions singleton.
        // Deliberately NOT seeded: absence of a row is the Default strategy.
        try Self.createWikiStrategyTableV56(in: db)

        // Per-chunk embeddings (v14).
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS page_chunks (
            page_id TEXT NOT NULL REFERENCES pages(id) ON DELETE CASCADE,
            chunk_idx INTEGER NOT NULL,
            embedding BLOB NOT NULL,
            PRIMARY KEY (page_id, chunk_idx)
        ) WITHOUT ROWID;
        """)
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS source_chunks (
            source_id TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
            chunk_idx INTEGER NOT NULL,
            embedding BLOB NOT NULL,
            PRIMARY KEY (source_id, chunk_idx)
        ) WITHOUT ROWID;
        """)
        try Self.createSourceEmbeddingStateTableV59(in: db)
        try Self.createIngestionWorkspaces(in: db)
        try Self.createWorkspaceIndexConflicts(in: db)

        // v13 search sidecar (kept as an ordinary table post-#634; Tantivy
        // is the sole BM25 leg, no FTS5 virtual table on top).
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS source_search (
            source_id TEXT PRIMARY KEY REFERENCES sources(id) ON DELETE CASCADE,
            title     TEXT NOT NULL,
            body      TEXT NOT NULL
        );
        """)

        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS embedding_meta (
            id INTEGER PRIMARY KEY CHECK(id = 1),
            embedder TEXT NOT NULL
        );
        """)
        try db.execute(sql: "INSERT OR IGNORE INTO embedding_meta(id, embedder) VALUES (1, 'nlembedding-512');")

        // Bookmark nodes (Bookmarks sidebar tree).
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS bookmark_nodes (
            id            TEXT PRIMARY KEY,
            parent_id     TEXT REFERENCES bookmark_nodes(id) ON DELETE CASCADE,
            position      INTEGER NOT NULL DEFAULT 0,
            kind          TEXT NOT NULL,
            label         TEXT,
            target_id     TEXT,
            created_at    REAL NOT NULL DEFAULT 0,
            updated_at    REAL NOT NULL DEFAULT 0
        );
        """)
        try db.execute(sql: "CREATE INDEX IF NOT EXISTS bookmark_nodes_parent ON bookmark_nodes(parent_id, position);")

        // v20: graph-model objects tables (blobs, agents, activities,
        // source_versions, refs).
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS blobs (
            hash       TEXT PRIMARY KEY,
            byte_size  INTEGER NOT NULL,
            content    BLOB NOT NULL
        );
        """)
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS agents (
            id           TEXT PRIMARY KEY,
            kind         TEXT NOT NULL,
            name         TEXT NOT NULL,
            version      TEXT,
            external_ref TEXT
        );
        """)
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS activities (
            id           TEXT PRIMARY KEY,
            kind         TEXT NOT NULL,
            agent_id     TEXT NOT NULL REFERENCES agents(id),
            plan         TEXT,
            external_ref TEXT,
            started_at   REAL NOT NULL,
            ended_at     REAL
        );
        """)
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS source_versions (
            id                TEXT PRIMARY KEY,
            source_id         TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
            parent_id         TEXT,
            blob_hash         TEXT REFERENCES blobs(hash),
            mime_type         TEXT,
            original_path     TEXT,
            thumbnail_hash    TEXT REFERENCES blobs(hash),
            activity_id       TEXT REFERENCES activities(id),
            external_identity TEXT,
            fetched_at        REAL NOT NULL
        );
        """)
        try db.execute(sql: "CREATE INDEX IF NOT EXISTS source_versions_source ON source_versions(source_id, id);")
        try db.execute(sql: """
        CREATE UNIQUE INDEX IF NOT EXISTS source_versions_byteless_eid
            ON source_versions(external_identity) WHERE blob_hash IS NULL;
        """)
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS refs (
            kind       TEXT NOT NULL CHECK (kind IN ('source-content','source-derived','page-content')),
            owner_id   TEXT NOT NULL,
            version_id TEXT NOT NULL,
            generation INTEGER NOT NULL DEFAULT 1,
            updated_at REAL NOT NULL,
            PRIMARY KEY (kind, owner_id)
        );
        """)

        // v25: persisted chat history (chats + chat_messages), including the
        // current additive thinking-selection columns.
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS chats (
            id                 TEXT PRIMARY KEY,
            kind               TEXT NOT NULL,
            title              TEXT NOT NULL,
            created_at         REAL NOT NULL,
            updated_at         REAL NOT NULL,
            acp_session_id     TEXT,
            model_provider_id  TEXT,
            model_id           TEXT,
            configured_thinking_option_id TEXT NULL,
            effective_thinking_option_id  TEXT NULL
        );
        """)
        try db.execute(sql: "CREATE INDEX IF NOT EXISTS chats_updated ON chats(updated_at);")
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS chat_messages (
            id          TEXT PRIMARY KEY,
            chat_id     TEXT NOT NULL REFERENCES chats(id) ON DELETE CASCADE,
            seq         INTEGER NOT NULL,
            role        TEXT NOT NULL,
            event_json  TEXT NOT NULL,
            text        TEXT NOT NULL DEFAULT '',
            created_at  REAL NOT NULL,
            is_draft    INTEGER NOT NULL DEFAULT 0,
            draft_handle TEXT
        );
        """)
        try db.execute(sql: "CREATE UNIQUE INDEX IF NOT EXISTS chat_messages_seq ON chat_messages(chat_id, seq);")
        try db.execute(sql: """
        CREATE UNIQUE INDEX IF NOT EXISTS chat_messages_draft_handle
            ON chat_messages(draft_handle) WHERE draft_handle IS NOT NULL;
        """)

        // v58: per-chat composer attachment targets (see
        // `createChatAttachmentsTableV58` — same DDL as the ladder step).
        try Self.createChatAttachmentsTableV58(in: db)

        // v28: chat semantic search (chat_chunks) + the `chat_search` sidecar
        // (kept as an ordinary table post-#634 — written by `upsertChatSearch`,
        // no FTS5 reader).
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS chat_chunks (
            chat_id   TEXT NOT NULL REFERENCES chats(id) ON DELETE CASCADE,
            chunk_idx INTEGER NOT NULL,
            embedding BLOB NOT NULL,
            PRIMARY KEY (chat_id, chunk_idx)
        ) WITHOUT ROWID;
        """)
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS chat_search (
            chat_id TEXT PRIMARY KEY REFERENCES chats(id) ON DELETE CASCADE,
            title   TEXT NOT NULL,
            body    TEXT NOT NULL
        );
        """)
        try createChatTurnsV48(in: db)
        try createChatTranscriptItemsV54(in: db)

        // v30: page versions (W0).
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS page_versions (
            id               TEXT PRIMARY KEY,
            page_id          TEXT NOT NULL REFERENCES pages(id) ON DELETE CASCADE,
            parent_id        TEXT,
            merge_parent_id  TEXT,
            blob_hash        TEXT NOT NULL REFERENCES blobs(hash),
            title            TEXT NOT NULL,
            activity_id      TEXT REFERENCES activities(id),
            saved_at         REAL NOT NULL
        );
        """)
        try db.execute(sql: "CREATE INDEX IF NOT EXISTS page_versions_page ON page_versions(page_id, id);")

        // v31: workspaces (W1).
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS workspaces (
            id               TEXT PRIMARY KEY,
            name             TEXT,
            status           TEXT NOT NULL DEFAULT 'open',
            activity_id      TEXT REFERENCES activities(id),
            index_body       TEXT,
            index_base_version TEXT,
            created_at       REAL NOT NULL,
            updated_at       REAL NOT NULL
        );
        """)
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS workspace_refs (
            workspace_id  TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
            kind           TEXT NOT NULL CHECK (kind = 'page-content'),
            owner_id       TEXT NOT NULL,
            base_version_id TEXT,
            version_id     TEXT,
            blob_hash      TEXT REFERENCES blobs(hash),
            title          TEXT,
            updated_at     REAL NOT NULL,
            PRIMARY KEY (workspace_id, kind, owner_id)
        );
        """)

        // v32: workspace conflicts (W3).
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS workspace_conflicts (
            workspace_id    TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
            page_id         TEXT NOT NULL,
            base_version_id TEXT,
            main_version_id TEXT,
            ws_version_id   TEXT NOT NULL,
            created_at      REAL NOT NULL,
            PRIMARY KEY (workspace_id, page_id)
        );
        """)

        // v37: wiki metadata (key-value table for one-time work flags).
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS wiki_metadata (
            key   TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        """)
        try createMetadataProvenanceTablesV48(in: db)
        try createRendererSettingsTablesV49(in: db)
        try createOKFTrustTablesV52(in: db)
        // Last: the triggers need every covered table to exist.
        try createChangeRevisionV57(in: db)
    }

    // MARK: - Internal helpers (mirrors of SQLiteWikiStore privates)

    /// Derive a slug from a title, appending a ULID suffix on collision.
    /// Mirrors `SQLiteWikiStore.uniqueSlug`.
    private func uniqueSlug(from title: String, id: PageID, on db: Database) throws -> String {
        let base = Self.slugify(title)
        if try !slugExists(base, excluding: id, on: db) { return base }
        let suffix = String(id.rawValue.prefix(6)).lowercased()
        return "\(base)-\(suffix)"
    }

    /// Lowercased, space→`-`, stripped to `[a-z0-9-]`. Mirrors
    /// `SQLiteWikiStore.slugify`.
    private static func slugify(_ title: String) -> String {
        let collapsed = SlugUtils.slugBase(title)
        return collapsed.isEmpty ? "untitled" : collapsed
    }

    /// True when a page (other than `excluding`) already has `slug`.
    private func slugExists(_ slug: String, excluding id: PageID, on db: Database) throws -> Bool {
        let count = try Int.fetchOne(
            db,
            sql: "SELECT COUNT(*) FROM pages WHERE slug = ? AND id != ?;",
            arguments: [slug, id.rawValue]
        ) ?? 0
        return count > 0
    }

    /// Get-or-create the `legacy-import` agent row, returning its id.
    /// Mirrors `SQLiteWikiStore.legacyImportAgentID`. Used as the fallback
    /// when a page mutation has no author identity (nil/empty `created_by` /
    /// `last_edited_by` — pre-v39 rows, legacy callers). Page-PROV (#page-
    /// provenance) routes authored saves through `ensureAgent(name:kind:)`
    /// so the activity carries the REAL `chat:<id>` / `agent:<kind>` /
    /// `user` / model-id identity; this stays as the degraded path.
    private func legacyImportAgentID(on db: Database) throws -> String {
        if let id = try String.fetchOne(
            db,
            sql: "SELECT id FROM agents WHERE name = 'legacy-import' LIMIT 1;"
        ) {
            return id
        }
        let id = ULID.generate()
        try db.execute(sql: """
        INSERT INTO agents (id, kind, name) VALUES (?, 'software', 'legacy-import');
        """, arguments: [id])
        return id
    }

    /// Map a provenance author string (#131 / #397) to an `agents.kind`
    /// value, mirroring the writer shapes documented in
    /// `plans/wikictl-author-provenance.md`. The write seam threads the SAME
    /// `chat:<id>` / `agent:<kind>` / `user` / model-id string that
    /// `created_by`/`last_edited_by` carry into `ensureAgent(name:kind:)`,
    /// so page activities point at REAL named agents (not the shared
    /// `legacy-import`). `nil`/empty falls back to `"software"` (the
    /// `legacyImportAgentID` path degrades the same as today — no data loss).
    ///
    /// `chat:<id>` and `agent:<kind>` are ULID-suffixed by construction
    /// (`AgentLauncher.startInteractiveQuery` / `WIKI_AUTHOR` env), so they
    /// cannot collide with a stray page titled `chat:…` on `ensureAgent`'s
    /// `(name, kind)` dedup.
    ///
    /// Implementation note (#797): this is a thin shim over the single source
    /// of truth — `PageAuthor(rawValue: author).agentKind.rawValue`. The
    /// mapping is defined ONCE in `WikiFSTypes` and shared by every
    /// construction/parse site (`AgentLauncher.authorForRun`, `ProvenancePanel`,
    /// the tests). Signature kept (`String? -> String`) so
    /// `appendPageVersionLocked` and other callers are untouched.
    private func authorKind(_ author: String?) -> String {
        PageAuthor(rawValue: author).agentKind.rawValue
    }

    /// Resolve the agent for a page mutation's activity: if `author` carries a
    /// `chat:`/`agent:`/`user`/model-id identity, dedup a REAL named agent on
    /// `(name, kind)` via `ensureAgent`; otherwise degrade to the shared
    /// `legacy-import` (pre-v39 behaviour). `db:`-taking so it composes inside
    /// `mutate(event:_:)` bodies (the page-provenance write seam — see
    /// `appendPageVersionLocked` + `createPage`).
    private func ensurePageAuthorAgent(
        _ author: String?, on db: Database
    ) throws -> String {
        guard let author, !author.isEmpty else {
            return try legacyImportAgentID(on: db)
        }
        return try ensureAgent(
            name: author, kind: authorKind(author), on: db)
    }

    // MARK: - Change revision (v57)

    /// The tables whose writes advance `change_revision`: every table a
    /// ``ChangeTokenContributor`` reads. Keep it in step with
    /// `tokenContributors`; `ChangeRevisionTests` checks that each table has
    /// its three triggers.
    static let changeRevisionTables = [
        "pages", "sources", "log", "wiki_index", "source_markdown_versions",
        "source_versions", "refs", "activities", "bookmark_nodes",
        "chats", "chat_messages",
        "page_okf_metadata", "source_markdown_okf_metadata", "wiki_strategy",
    ]

    /// The trigger operations, by name suffix.
    private static let changeRevisionTriggerOperations = [
        ("ai", "INSERT"), ("au", "UPDATE"), ("ad", "DELETE"),
    ]

    /// The name of the trigger that bumps the revision on `operation`
    /// (`ai`/`au`/`ad`) of `table`.
    static func changeRevisionTriggerName(table: String, operation: String) -> String {
        "change_revision_\(table)_\(operation)"
    }

    /// The Markdown version ID is diagnostic and may survive version deduplication.
    /// A non-null chunk count marks a certificate, including a valid empty set.
    private static func createSourceEmbeddingStateTableV59(in db: Database) throws {
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS source_embedding_state (
            source_id TEXT PRIMARY KEY REFERENCES sources(id) ON DELETE CASCADE,
            markdown_version_id TEXT,
            markdown_kind TEXT,
            blob_hash TEXT,
            title_bytes BLOB,
            embedder TEXT,
            chunk_revision INTEGER,
            chunk_count INTEGER,
            pending INTEGER NOT NULL DEFAULT 1,
            cutover INTEGER NOT NULL DEFAULT 0
        ) WITHOUT ROWID;
        """)
    }

    /// v57 DDL, shared by the migration step and `createFreshSchema` so a
    /// migrated DB and a fresh DB are identical. Creates the single-row
    /// `change_revision` table (seeded at 0) and, for each covered table that
    /// exists, an AFTER INSERT, UPDATE, and DELETE trigger that adds 1.
    /// Everything is `IF NOT EXISTS`-guarded, so re-running it only adds what
    /// is missing. Tables that do not exist yet (test fixtures that build
    /// only part of the schema) are skipped; the post-ladder call in
    /// `migrateIfNeeded` adds their triggers once a later step creates them.
    ///
    /// SQLite triggers run once per row. A bulk write (a cascade delete of a
    /// chat's messages) bumps the revision once per row: one single-row update
    /// each, inside the writer's transaction. A reader never sees a partial
    /// bump because the write commits atomically.
    static func createChangeRevisionV57(in db: Database) throws {
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS change_revision (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            revision INTEGER NOT NULL
        );
        """)
        try db.execute(sql: "INSERT OR IGNORE INTO change_revision (id, revision) VALUES (1, 0);")
        for table in changeRevisionTables where try tableExists(table, in: db) {
            for (suffix, operation) in changeRevisionTriggerOperations {
                let name = changeRevisionTriggerName(table: table, operation: suffix)
                try db.execute(sql: """
                CREATE TRIGGER IF NOT EXISTS \(name) AFTER \(operation) ON \(table)
                BEGIN
                    UPDATE change_revision SET revision = revision + 1 WHERE id = 1;
                END;
                """)
            }
        }
    }

    /// The current change revision, `0` before v57 (a read-only connection to
    /// a DB the app has not migrated yet).
    internal func changeRevisionValue(on db: Database) -> Int64 {
        resilientScalar("SELECT COALESCE((SELECT revision FROM change_revision WHERE id = 1), 0);", on: db)
    }

    // MARK: - changeToken (File Provider sync anchor)

    /// The whole-database change token — the File Provider sync anchor and
    /// durable per-wiki ground truth. Folds `COUNT`/`SUM` over every table
    /// into one ``ChangeToken``, assembled from per-kind
    /// ``ChangeTokenContributor``s in registration order, then appends the
    /// v57 change revision.
    ///
    /// The folds alone can collide: two writes can leave every count and sum
    /// unchanged (delete a page at version 1, create another). The change
    /// revision only increases, on every write to a covered table, so the
    /// token changes on every write. It is not a contributor because it
    /// belongs to no single ``ResourceKind``.
    ///
    /// The registry order is load-bearing: it reproduces the historical
    /// 14-field ``ChangeToken/rawString`` byte-for-byte. The
    /// `ChangeTokenContributorTests` contributor-order test + the rawString
    /// round-trip test enforce that.
    public func changeToken() throws -> ChangeToken {
        try dbWriter.read { db in
            var token = ChangeToken()
            for contributor in Self.tokenContributors {
                token.apply(try contributor.fold(in: self, on: db))
            }
            token.changeRevision = changeRevisionValue(on: db)
            return token
        }
    }

    // MARK: - Renderer settings compatibility

    /// Reads the retired per-wiki enablement data so historical databases remain
    /// inspectable. Current renderer availability does not consult these rows.
    public func listRendererWikiEnablement() throws -> [RendererWikiEnablement] {
        try dbWriter.read { db in
            try Row.fetchAll(db, sql: """
            SELECT package_id, is_enabled, updated_at
            FROM renderer_wiki_enablement
            ORDER BY package_id;
            """).map(Self.rendererWikiEnablement(from:))
        }
    }

    public func rendererWikiEnablement(packageID: RendererPackageID) throws -> RendererWikiEnablement? {
        try dbWriter.read { db in
            try Row.fetchOne(
                db,
                sql: "SELECT package_id, is_enabled, updated_at FROM renderer_wiki_enablement WHERE package_id = ?;",
                arguments: [packageID.rawValue]
            ).map(Self.rendererWikiEnablement(from:))
        }
    }

    /// Persists the historical row and journal event for compatibility only.
    /// Current renderer availability does not consult this value.
    public func setRendererWikiEnablement(packageID: RendererPackageID, isEnabled: Bool) throws {
        let event = RendererSettingsChangeEvent.wikiEnablementSet(packageID: packageID, isEnabled: isEnabled)
        try mutateRendererSettings(event: event) { db, committedAt in
            try db.execute(sql: """
            INSERT INTO renderer_wiki_enablement (package_id, is_enabled, updated_at)
            VALUES (?, ?, ?)
            ON CONFLICT(package_id) DO UPDATE SET
                is_enabled = excluded.is_enabled,
                updated_at = excluded.updated_at;
            """, arguments: [packageID.rawValue, isEnabled ? 1 : 0, committedAt.rawValue])
        }
    }

    public func listRendererSourcePreferences() throws -> [RendererSourcePreference] {
        try dbWriter.read { db in
            try Row.fetchAll(db, sql: """
            SELECT source_id, reference_kind, package_id, package_version, registration_id, updated_at
            FROM renderer_source_preferences
            ORDER BY source_id;
            """).map(Self.rendererSourcePreference(from:))
        }
    }

    public func rendererSourcePreference(sourceID: SourceID) throws -> RendererSourcePreference? {
        try dbWriter.read { db in
            try Row.fetchOne(
                db,
                sql: """
                SELECT source_id, reference_kind, package_id, package_version, registration_id, updated_at
                FROM renderer_source_preferences
                WHERE source_id = ?;
                """,
                arguments: [sourceID.rawValue]
            ).map(Self.rendererSourcePreference(from:))
        }
    }

    public func setRendererSourcePreference(sourceID: SourceID, preference: RendererPreferenceReference) throws {
        let event = RendererSettingsChangeEvent.sourcePreferenceSet(sourceID: sourceID, preference: preference)
        try mutateRendererSettings(event: event) { db, committedAt in
            let persisted = Self.persistedPreferenceColumns(preference)
            try db.execute(sql: """
            INSERT INTO renderer_source_preferences (
                source_id, reference_kind, package_id, package_version, registration_id, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(source_id) DO UPDATE SET
                reference_kind = excluded.reference_kind,
                package_id = excluded.package_id,
                package_version = excluded.package_version,
                registration_id = excluded.registration_id,
                updated_at = excluded.updated_at;
            """, arguments: [
                sourceID.rawValue,
                persisted.kind,
                persisted.packageID,
                persisted.packageVersion,
                persisted.registrationID,
                committedAt.rawValue,
            ])
        }
    }

    public func removeRendererSourcePreference(sourceID: SourceID) throws {
        let event = RendererSettingsChangeEvent.sourcePreferenceRemoved(sourceID: sourceID)
        try mutateRendererSettings(event: event) { db, _ in
            try db.execute(sql: "DELETE FROM renderer_source_preferences WHERE source_id = ?;", arguments: [sourceID.rawValue])
        }
    }

    public func rendererSourcePresentation(sourceID: SourceID) throws -> RendererSourcePresentation? {
        try dbWriter.read { db in
            try Row.fetchOne(
                db,
                sql: "SELECT source_id, presentation_mode, updated_at FROM renderer_source_presentations WHERE source_id = ?;",
                arguments: [sourceID.rawValue]
            ).map(Self.rendererSourcePresentation(from:))
        }
    }

    public func setRendererSourcePresentation(sourceID: SourceID, presentation: RendererSourcePresentationMode) throws {
        let event = RendererSettingsChangeEvent.sourcePresentationSet(sourceID: sourceID, presentation: presentation)
        try mutateRendererSettings(event: event) { db, committedAt in
            try db.execute(sql: """
            INSERT INTO renderer_source_presentations (source_id, presentation_mode, updated_at)
            VALUES (?, ?, ?)
            ON CONFLICT(source_id) DO UPDATE SET
                presentation_mode = excluded.presentation_mode,
                updated_at = excluded.updated_at;
            """, arguments: [sourceID.rawValue, presentation.rawValue, committedAt.rawValue])
        }
    }

    public func removeRendererSourcePresentation(sourceID: SourceID) throws {
        let event = RendererSettingsChangeEvent.sourcePresentationRemoved(sourceID: sourceID)
        try mutateRendererSettings(event: event) { db, _ in
            try db.execute(sql: "DELETE FROM renderer_source_presentations WHERE source_id = ?;", arguments: [sourceID.rawValue])
        }
    }

    public func rendererSettingsJournalRecords() throws -> [PersistedWikiStoreChangeRecord] {
        try dbWriter.read { db in
            try Row.fetchAll(db, sql: """
            SELECT sequence, event_id, scope_id, payload_json, committed_at
            FROM renderer_event_journal
            ORDER BY sequence;
            """).map(Self.rendererJournalRecord(from:))
        }
    }

    func corruptRendererJournalEventIDForTesting(_ rawEventID: String) throws {
        try dbWriter.write { db in
            try db.execute(sql: "UPDATE renderer_event_journal SET event_id = ?;", arguments: [rawEventID])
        }
    }

    // MARK: - Wiki strategy (per-wiki editorial document, v56)

    /// The `ResourceChangeEvent.id` for the strategy singleton. The strategy
    /// is one row per wiki, so a stable constant name — not an id from any
    /// other namespace — identifies it in event payloads.
    private static let wikiStrategyEventID = "wiki_strategy"

    /// v56 DDL, shared by the migration step and `createFreshSchema` so a
    /// migrated DB and a fresh DB are byte-identical. `IF NOT EXISTS`-guarded
    /// like every other fresh-schema table.
    static func createWikiStrategyTableV56(in db: Database) throws {
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS wiki_strategy (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            name TEXT,
            instructions TEXT,
            revision INTEGER NOT NULL,
            updated_at REAL NOT NULL
        );
        """)
    }

    /// The stored row, exactly as persisted. `instructions == nil` is a
    /// Default tombstone (or, with `row == nil`, the wiki was never written).
    private struct WikiStrategyRow {
        var name: String?
        var instructions: String?
        var revision: WikiStrategyRevision
        var updatedAt: Date

        var strategy: WikiStrategy? {
            guard let instructions else { return nil }
            return WikiStrategy(
                name: name ?? "",
                instructions: instructions,
                revision: revision,
                updatedAt: updatedAt
            )
        }
    }

    private func wikiStrategyRow(on db: Database) throws -> WikiStrategyRow? {
        try Row.fetchOne(
            db,
            sql: "SELECT name, instructions, revision, updated_at FROM wiki_strategy WHERE id = 1;"
        ).map { row in
            WikiStrategyRow(
                name: row["name"],
                instructions: row["instructions"],
                revision: WikiStrategyRevision(rawValue: row["revision"]),
                updatedAt: Date(timeIntervalSince1970: row["updated_at"])
            )
        }
    }

    public func getWikiStrategy() throws -> WikiStrategy? {
        try dbWriter.read { db in
            try wikiStrategyRow(on: db)?.strategy
        }
    }

    /// Both values from ONE committed row (`dbWriter.read` serializes reads
    /// against writes), so the strategy body and the revision can never be
    /// observed from different commits.
    public func getWikiStrategyState() throws -> WikiStrategyState {
        try dbWriter.read { db in
            let row = try wikiStrategyRow(on: db)
            return WikiStrategyState(strategy: row?.strategy, revision: row?.revision)
        }
    }

    public func wikiStrategyRevision() throws -> WikiStrategyRevision? {
        try dbWriter.read { db in
            try wikiStrategyRow(on: db)?.revision
        }
    }

    /// What one save actually did, for the event seam: the protocol outcome
    /// plus the `ChangeKind` a changed write emits (`nil` when nothing was
    /// written, so `mutate` skips the emit).
    private struct WikiStrategyWriteResult {
        var outcome: WikiStrategySaveOutcome
        var change: ChangeKind?
    }

    @discardableResult
    public func saveWikiStrategy(
        name: String,
        instructions: String,
        expectedRevision: WikiStrategyRevision?
    ) throws -> WikiStrategySaveOutcome {
        // Validate + normalize BEFORE opening the write: limits are rejected
        // visibly and never truncate; whitespace-only instructions normalize
        // to a reset request (nil).
        let input = try WikiStrategy.validatedInput(name: name, instructions: instructions)
        let result: WikiStrategyWriteResult = try mutate(event: { result in
            guard let change = result.change else { return nil }
            return self.localEvent(.strategy, id: Self.wikiStrategyEventID, change: change)
        }) { db in
            let row = try wikiStrategyRow(on: db)
            let rowRevision = row?.revision

            // CAS — compare the editor's expected revision (including
            // absence as nil) against the committed row, inside the same
            // transaction as the write. A mismatch leaves no trace.
            guard rowRevision == expectedRevision else {
                throw WikiStrategyConflictError(
                    expectedRevision: expectedRevision,
                    currentRevision: rowRevision,
                    currentStrategy: row?.strategy
                )
            }

            let currentStrategy = row?.strategy

            if let newInstructions = input.instructions {
                // A live strategy request. Unchanged (same normalized name
                // and instructions) is a no-op: no write, no revision
                // advance, no event.
                if let currentStrategy,
                   currentStrategy.name == input.name,
                   currentStrategy.instructions == newInstructions {
                    return WikiStrategyWriteResult(outcome: .unchanged, change: nil)
                }
                let newRevision = (rowRevision ?? .absent).next
                // Return the same timestamp representation that the persisted
                // Unix-epoch value decodes to on the next read.
                let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970)
                let strategy = WikiStrategy(
                    name: input.name,
                    instructions: newInstructions,
                    revision: newRevision,
                    updatedAt: now
                )
                try db.execute(sql: """
                INSERT INTO wiki_strategy (id, name, instructions, revision, updated_at)
                VALUES (1, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    name = excluded.name,
                    instructions = excluded.instructions,
                    revision = excluded.revision,
                    updated_at = excluded.updated_at;
                """, arguments: [
                    input.name,
                    newInstructions,
                    newRevision.rawValue,
                    now.timeIntervalSince1970,
                ])
                return WikiStrategyWriteResult(
                    outcome: .saved(revision: newRevision, strategy: strategy),
                    change: currentStrategy == nil ? .created : .updated
                )
            }

            // A reset request (whitespace-only instructions). Resetting a
            // wiki already at Default is a no-op; resetting a live strategy
            // writes a tombstone so the revision stays monotonic.
            guard currentStrategy != nil else {
                return WikiStrategyWriteResult(outcome: .unchanged, change: nil)
            }
            let newRevision = (rowRevision ?? .absent).next
            // Epoch round-trip, matching the save path above. Both write
            // paths keep one representation for the updated_at column.
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970)
            try db.execute(sql: """
            INSERT INTO wiki_strategy (id, name, instructions, revision, updated_at)
            VALUES (1, NULL, NULL, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = NULL,
                instructions = NULL,
                revision = excluded.revision,
                updated_at = excluded.updated_at;
            """, arguments: [newRevision.rawValue, now.timeIntervalSince1970])
            return WikiStrategyWriteResult(
                outcome: .saved(revision: newRevision, strategy: nil),
                change: .deleted
            )
        }
        return result.outcome
    }

    private func mutateRendererSettings(
        event: RendererSettingsChangeEvent,
        _ body: (Database, RFC3339Timestamp) throws -> Void
    ) throws {
        var pending: RendererSettingsChangeEvent?
        try dbWriter.unsafeReentrantWrite { db in
            try db.inSavepoint {
                let committedAt = rendererEventClock.now()
                try body(db, committedAt)
                try appendRendererJournalRecord(event: event, committedAt: committedAt, on: db)
                pending = event
                return .commit
            }
        }
        if let pending {
            eventBus?.emitRendererSettings(pending)
            rendererWikiWakePoster(wikiID)
        }
    }

    private func appendRendererJournalRecord(
        event: RendererSettingsChangeEvent,
        committedAt: RFC3339Timestamp,
        on db: Database
    ) throws {
        let sequence = try Self.nextRendererSequence(on: db)
        let eventID = rendererEventIDGenerator.nextEventID()
        let record = try PersistedWikiStoreChangeRecord(
            eventID: eventID,
            sequence: sequence,
            scope: .wiki(wikiID),
            payload: .rendererSettings(event),
            committedAt: committedAt
        )
        let payloadData = try JSONEncoder().encode(record.payload)
        guard let payloadJSON = String(data: payloadData, encoding: .utf8) else {
            throw WikiStoreError.unexpected("Renderer event payload was not valid UTF-8 JSON")
        }
        try db.execute(sql: """
        INSERT INTO renderer_event_journal (
            sequence, event_id, scope_kind, scope_id, payload_json, committed_at
        ) VALUES (?, ?, 'wiki', ?, ?, ?);
        """, arguments: [
            Int64(sequence),
            eventID.uuidString,
            wikiID.rawValue,
            payloadJSON,
            committedAt.rawValue,
        ])
    }

    private static func nextRendererSequence(on db: Database) throws -> UInt64 {
        let next = try Int64.fetchOne(
            db,
            sql: "SELECT next_sequence FROM renderer_event_sequence WHERE scope = 'wiki';"
        ) ?? 1
        try db.execute(
            sql: "UPDATE renderer_event_sequence SET next_sequence = ? WHERE scope = 'wiki';",
            arguments: [next + 1]
        )
        return UInt64(next)
    }

    private static func rendererWikiEnablement(from row: Row) throws -> RendererWikiEnablement {
        try RendererWikiEnablement(
            packageID: RendererPackageID(validating: row["package_id"]),
            isEnabled: (row["is_enabled"] as Int64) != 0,
            updatedAt: RFC3339Timestamp(validating: row["updated_at"])
        )
    }

    private static func rendererSourcePreference(from row: Row) throws -> RendererSourcePreference {
        try RendererSourcePreference(
            sourceID: SourceID(rawValue: row["source_id"]),
            preference: rendererPreferenceReference(from: row),
            updatedAt: RFC3339Timestamp(validating: row["updated_at"])
        )
    }

    private static func rendererSourcePresentation(from row: Row) throws -> RendererSourcePresentation {
        guard let presentation = RendererSourcePresentationMode(rawValue: row["presentation_mode"]) else {
            throw WikiStoreError.unexpected("Unknown renderer source presentation mode")
        }
        return try RendererSourcePresentation(
            sourceID: SourceID(rawValue: row["source_id"]),
            presentation: presentation,
            updatedAt: RFC3339Timestamp(validating: row["updated_at"]))
    }

    private static func rendererJournalRecord(from row: Row) throws -> PersistedWikiStoreChangeRecord {
        let payloadJSON: String = row["payload_json"]
        let payloadData = Data(payloadJSON.utf8)
        let payload = try JSONDecoder().decode(WikiStoreChangeEvent.self, from: payloadData)
        let rawEventID: String = row["event_id"]
        guard let eventID = UUID(uuidString: rawEventID) else {
            throw WikiStoreError.invalidRendererEventID(rawEventID)
        }
        return try PersistedWikiStoreChangeRecord(
            eventID: eventID,
            sequence: UInt64(row["sequence"] as Int64),
            scope: .wiki(WikiID(rawValue: row["scope_id"])),
            payload: payload,
            committedAt: RFC3339Timestamp(validating: row["committed_at"])
        )
    }

    private static func rendererPreferenceReference(from row: Row) throws -> RendererPreferenceReference {
        let packageID = try RendererPackageID(validating: row["package_id"])
        let registrationID = try RendererRegistrationID(validating: row["registration_id"])
        let kind: String = row["reference_kind"]
        switch kind {
        case "exact":
            guard let versionRaw: String = row["package_version"] else {
                throw WikiStoreError.unexpected("Exact renderer preference is missing package version")
            }
            return .exact(RendererReference(
                packageID: packageID,
                version: try RendererPackageVersion(validating: versionRaw),
                registrationID: registrationID
            ))
        case "logical":
            return .logical(LogicalRendererReference(packageID: packageID, registrationID: registrationID))
        default:
            throw WikiStoreError.unexpected("Unknown renderer preference kind: \(kind)")
        }
    }

    private static func persistedPreferenceColumns(
        _ preference: RendererPreferenceReference
    ) -> (kind: String, packageID: String, packageVersion: String?, registrationID: String) {
        switch preference {
        case let .exact(reference):
            return (
                "exact",
                reference.packageID.rawValue,
                reference.version.rawValue,
                reference.registrationID.rawValue
            )
        case let .logical(reference):
            return (
                "logical",
                reference.packageID.rawValue,
                nil,
                reference.registrationID.rawValue
            )
        }
    }

    /// Resilient single-value read: returns `0` if the table doesn't exist
    /// (a read connection opened against a pre-migration DB), so
    /// `changeToken()` always answers. Mirrors the `try?` resilience of the
    /// historical SQLiteWikiStore helpers.
    internal func resilientScalar(_ sql: String, on db: Database) -> Int64 {
        DebugLog.trying("resilientScalar", operation: { try Int64.fetchOne(db, sql: sql) }) ?? 0
    }

    /// `COUNT`/`SUM(version)` over `pages`. Unlike the resilient helpers
    /// below, this `try`s and throws if the `pages` table is absent — matching
    /// the pre-2b behavior (the pages fold was the only one that could throw).
    internal func pageCountSum(on db: Database) throws -> (Int64, Int64) {
        let row = try Row.fetchOne(db, sql: "SELECT COUNT(*), COALESCE(SUM(version), 0) FROM pages;")
        return (row?[0] ?? 0, row?[1] ?? 0)
    }

    /// COUNT/SUM(version) over `sources`, resilient to a missing table.
    internal func sourceCountSum(on db: Database) -> (Int64, Int64) {
        guard let row = DebugLog.trying("sourceCountSum", operation: { try Row.fetchOne(db, sql: "SELECT COUNT(*), COALESCE(SUM(version), 0) FROM sources;") }) else {
            return (0, 0)
        }
        return (row[0] ?? 0, row[1] ?? 0)
    }

    internal func systemPromptVersion(on db: Database) -> Int64 {
        // The system_prompt table was removed in v42. Return a stable hash of
        // the compiled default so the changeToken advances when the prompt changes.
        Int64(SystemPrompt.defaultBody.hashValue & 0x7FFFFFFF)
    }
    internal func logRowCount(on db: Database) -> Int64 { resilientScalar("SELECT COUNT(*) FROM log;", on: db) }
    internal func wikiIndexVersion(on db: Database) -> Int64 {
        resilientScalar("SELECT COALESCE(version, 0) FROM wiki_index WHERE id = 1;", on: db)
    }
    internal func sourceMarkdownVersionCount(on db: Database) -> Int64 {
        resilientScalar("SELECT COUNT(*) FROM source_markdown_versions;", on: db)
    }
    internal func sourceVersionCount(on db: Database) -> Int64 {
        resilientScalar("SELECT COUNT(*) FROM source_versions;", on: db)
    }
    internal func refsGenerationSum(on db: Database) -> Int64 {
        resilientScalar("SELECT COALESCE(SUM(generation), 0) FROM refs;", on: db)
    }
    internal func activitiesCount(on db: Database) -> Int64 {
        resilientScalar("SELECT COUNT(*) FROM activities;", on: db)
    }
    internal func bookmarkNodesCount(on db: Database) -> Int64 {
        resilientScalar("SELECT COUNT(*) FROM bookmark_nodes;", on: db)
    }
    internal func chatCount(on db: Database) -> Int64 {
        resilientScalar("SELECT COUNT(*) FROM chats;", on: db)
    }
    internal func chatMessageCount(on db: Database) -> Int64 {
        resilientScalar("SELECT COUNT(*) FROM chat_messages;", on: db)
    }
    internal func okfMetadataRevisionSum(on db: Database) -> Int64 {
        resilientScalar("""
        SELECT
            COALESCE((SELECT SUM(projection_revision) FROM page_okf_metadata), 0)
          + COALESCE((SELECT SUM(projection_revision) FROM source_markdown_okf_metadata), 0);
        """, on: db)
    }
    internal func wikiStrategyRevisionValue(on db: Database) -> Int64 {
        resilientScalar("SELECT COALESCE((SELECT revision FROM wiki_strategy WHERE id = 1), 0);", on: db)
    }

    // MARK: - changeToken contributors (slice 2b)

    /// The per-kind contributors whose folds assemble into ``changeToken()``.
    /// Order is load-bearing: it reproduces the historical 14-field
    /// ``ChangeToken/rawString`` byte-for-byte. A kind may appear more than
    /// once (the historical layout interleaves the system-prompt/log/index
    /// folds between the `sources` table fold and the graph-model source
    /// folds). `internal` so the contributor-exhaustiveness test can read it
    /// (`@testable import`).
    static let tokenContributors: [any ChangeTokenContributor] = [
        PagesTokenContributor(),
        SourceTableTokenContributor(),
        SystemPromptTokenContributor(),
        LogTokenContributor(),
        WikiIndexTokenContributor(),
        SourceDerivedTokenContributor(),
        SourceGraphTokenContributor(),
        BookmarkTokenContributor(),
        ChatTokenContributor(),
        OKFMetadataTokenContributor(),
        StrategyTokenContributor(),
    ]

    internal struct PagesTokenContributor: ChangeTokenContributor {
        let kind: ResourceKind = .page
        func fold(in store: GRDBWikiStore, on db: Database) throws -> ChangeTokenFold {
            let (count, sum) = try store.pageCountSum(on: db)
            return .pages(count: count, versionSum: sum)
        }
    }

    internal struct SourceTableTokenContributor: ChangeTokenContributor {
        let kind: ResourceKind = .source
        func fold(in store: GRDBWikiStore, on db: Database) throws -> ChangeTokenFold {
            let (count, sum) = store.sourceCountSum(on: db)
            return .sourceTable(count: count, versionSum: sum)
        }
    }

    internal struct SystemPromptTokenContributor: ChangeTokenContributor {
        let kind: ResourceKind = .systemPrompt
        func fold(in store: GRDBWikiStore, on db: Database) throws -> ChangeTokenFold {
            .systemPrompt(version: store.systemPromptVersion(on: db))
        }
    }

    internal struct LogTokenContributor: ChangeTokenContributor {
        let kind: ResourceKind = .log
        func fold(in store: GRDBWikiStore, on db: Database) throws -> ChangeTokenFold {
            .log(rowCount: store.logRowCount(on: db))
        }
    }

    internal struct WikiIndexTokenContributor: ChangeTokenContributor {
        let kind: ResourceKind = .wikiIndex
        func fold(in store: GRDBWikiStore, on db: Database) throws -> ChangeTokenFold {
            .wikiIndex(version: store.wikiIndexVersion(on: db))
        }
    }

    /// The derived-alternative fold: the `source_markdown_versions` row count.
    /// Logically a source concern; appears after the index fold in the
    /// historical layout, so it is its own contributor in registry order.
    internal struct SourceDerivedTokenContributor: ChangeTokenContributor {
        let kind: ResourceKind = .source
        func fold(in store: GRDBWikiStore, on db: Database) throws -> ChangeTokenFold {
            .sourceMarkdownVersions(count: store.sourceMarkdownVersionCount(on: db))
        }
    }

    /// The graph-model source folds: `source_versions` count, `refs` generation
    /// sum, `activities` count. Appended at the token tail by Phase 1 (v20);
    /// logically source provenance/version state.
    internal struct SourceGraphTokenContributor: ChangeTokenContributor {
        let kind: ResourceKind = .source
        func fold(in store: GRDBWikiStore, on db: Database) throws -> ChangeTokenFold {
            .sourceGraph(versionCount: store.sourceVersionCount(on: db),
                         refsGenerationSum: store.refsGenerationSum(on: db),
                         activitiesCount: store.activitiesCount(on: db))
        }
    }

    /// Phase D fold: the `bookmark_nodes` row count. A bookmark create/delete
    /// bumps the token so the File Provider re-enumerates the `bookmarks/` tree.
    internal struct BookmarkTokenContributor: ChangeTokenContributor {
        let kind: ResourceKind = .bookmark
        func fold(in store: GRDBWikiStore, on db: Database) throws -> ChangeTokenFold {
            .bookmarks(count: store.bookmarkNodesCount(on: db))
        }
    }

    /// Chat fold (#119 follow-on): the `chats` row count + `chat_messages` row
    /// count. A chat create/delete bumps the count; a message append bumps the
    /// message count. Both advance the token so the FP re-enumerates `chats/`.
    internal struct ChatTokenContributor: ChangeTokenContributor {
        let kind: ResourceKind = .chat
        func fold(in store: GRDBWikiStore, on db: Database) throws -> ChangeTokenFold {
            .chat(count: store.chatCount(on: db), messageCount: store.chatMessageCount(on: db))
        }
    }

    internal struct OKFMetadataTokenContributor: ChangeTokenContributor {
        // Metadata applies to both page and source concepts. One final fold is
        // sufficient because it is a whole-wiki invalidation token.
        let kind: ResourceKind = .page
        func fold(in store: GRDBWikiStore, on db: Database) throws -> ChangeTokenFold {
            .okfMetadata(revisionSum: store.okfMetadataRevisionSum(on: db))
        }
    }

    /// The strategy fold (v56, appended last): the `wiki_strategy` row's
    /// revision, `0` when no row exists. The revision advances on every
    /// changed save — including a reset, whose tombstone keeps it — so any
    /// strategy change moves the whole-wiki token.
    internal struct StrategyTokenContributor: ChangeTokenContributor {
        let kind: ResourceKind = .strategy
        func fold(in store: GRDBWikiStore, on db: Database) throws -> ChangeTokenFold {
            .strategy(revision: store.wikiStrategyRevisionValue(on: db))
        }
    }

    // MARK: - WikiStore protocol: Pages

    public func listPages(sortBy: PageSortOrder) throws -> [WikiPageSummary] {
        try dbWriter.read { db in
            let orderClause: String
            switch sortBy {
            case .lastUpdated:
                orderClause = "ORDER BY updated_at DESC"
            case .newestFirst:
                orderClause = "ORDER BY created_at DESC"
            case .titleAZ:
                orderClause = "ORDER BY title COLLATE NOCASE ASC"
            }
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT id, title, updated_at, created_at FROM pages \(orderClause);"
            )
            return rows.map { row in
                WikiPageSummary(
                    id: PageID(rawValue: row["id"]),
                    title: row["title"],
                    updatedAt: Date(timeIntervalSince1970: row["updated_at"]),
                    createdAt: Date(timeIntervalSince1970: row["created_at"])
                )
            }
        }
    }

    /// The page-row SELECT and mapping `getPage` and the combined
    /// `pageWithHeadVersion` share — one copy, so a projection change (a new
    /// column, an altered mapping) updates every consumer of the pages row
    /// together instead of silently diverging one read from the rest.
    /// Throws `notFound` when the row is missing.
    private static func pageRow(id: PageID, on db: Database) throws -> WikiPage {
        guard let row = try Row.fetchOne(
            db,
            sql: """
            SELECT id, title, slug, body_markdown, created_at, updated_at, version, created_by, last_edited_by
            FROM pages WHERE id = ?;
            """,
            arguments: [id.rawValue]
        ) else {
            throw WikiStoreError.notFound(id)
        }
        let createdBy: String? = row["created_by"]
        let lastEditedBy: String? = row["last_edited_by"]
        return WikiPage(
            id: PageID(rawValue: row["id"]),
            title: row["title"],
            slug: row["slug"],
            bodyMarkdown: row["body_markdown"],
            createdAt: Date(timeIntervalSince1970: row["created_at"]),
            updatedAt: Date(timeIntervalSince1970: row["updated_at"]),
            version: row["version"],
            createdBy: createdBy,
            lastEditedBy: lastEditedBy
        )
    }

    public func getPage(id: PageID) throws -> WikiPage {
        try dbWriter.read { db in
            try Self.pageRow(id: id, on: db)
        }
    }

    /// One snapshot: the page row AND its active page-content version id —
    /// the same resolution rule `pageHeadVersionID` applies (the explicit
    /// `page-content` ref, else the latest version). Both facts come from
    /// ONE `dbWriter.read`, and the ASYNC read overload runs the block
    /// inside an explicit `BEGIN DEFERRED` read transaction — one WAL
    /// snapshot per call, fresh and pair-consistent under concurrent
    /// writes (pinned by
    /// `StoreConcurrencyTests.pageWithHeadVersionPairsMetadataWithItsHeadVersionUnderConcurrentWrites`).
    /// The synchronous overload's `db.isolated` isolation does NOT pin a
    /// fresh per-call snapshot on the reader pool: under the same test it
    /// served stale snapshots and skewing pairs. Overrides the protocol's
    /// compose-two-reads default.
    public func pageWithHeadVersion(id: PageID) async throws -> PageHeadSnapshot {
        try await dbWriter.read { db in
            let page = try Self.pageRow(id: id, on: db)
            return PageHeadSnapshot(
                page: page,
                headVersionID: try Self.quietPageHeadVersionID(pageID: id, on: db))
        }
    }

    public func createPage(
        title: String, body: String, createdBy: String? = nil,
        provenance: [PageVersionSourceInput] = []
    ) throws -> WikiPage {
        try mutate(event: { page in
            self.localEvent(.page, id: page.id.rawValue, change: .created)
        }) { db in
            try self.createPageLocked(title: title, body: body, createdBy: createdBy, provenance: provenance, on: db)
        }
    }

    /// The db-handle core of `createPage(title:body:createdBy:provenance:)`:
    /// page-row insert + first immutable version (with provenance) + slug
    /// mirror seed. NOT a `mutate(event:)` wrapper — no transaction of its
    /// own, no event. `createPage` (public creator) and the composed
    /// `upsertPage(id:title:rawBody:expectation:author:provenance:)` wrap
    /// their own `mutate` around this so each emits exactly one event.
    private func createPageLocked(
        title: String, body: String, createdBy: String?,
        provenance: [PageVersionSourceInput], on db: Database
    ) throws -> WikiPage {
        let title = WikiNameRules.sanitized(title)
        let id = PageID(rawValue: ULID.generate())
        let slug = try self.uniqueSlug(from: title, id: id, on: db)
        let now = Date()
        let nowTS = now.timeIntervalSince1970
        let normalizedProvenance = try self.normalizedPageVersionProvenance(provenance, on: db)

        try db.execute(sql: """
        INSERT INTO pages (id, title, slug, body_markdown, created_at, updated_at, version, created_by, last_edited_by)
        VALUES (?, ?, ?, ?, ?, ?, 1, ?, ?);
        """, arguments: [id.rawValue, title, slug, body, nowTS, nowTS,
                        createdBy, createdBy])

        let bodyData = Data(body.utf8)
        let hash = portableSHA256( bodyData)
            .map { String(format: "%02x", $0) }.joined()
        _ = try self.createPageVersionWithProvenance(on: db, request: .init(
            pageID: id, head: nil, mergeParentID: nil, title: title, body: body,
            bodyData: bodyData, hash: hash, activityAgent: .pageAuthor(createdBy),
            activityKind: "import", now: now, nowTS: nowTS,
            provenance: normalizedProvenance,
            publication: .main(slug: slug, mirrorMutation: .seed)))

        return WikiPage(
            id: id, title: title, slug: slug, bodyMarkdown: body,
            createdAt: now, updatedAt: now, version: 1,
            createdBy: createdBy, lastEditedBy: createdBy
        )
    }

    public func createPage(
        title: String, createdBy: String? = nil,
        provenance: [PageVersionSourceInput] = []
    ) throws -> WikiPage {
        try createPage(title: title, body: "", createdBy: createdBy, provenance: provenance)
    }

    /// 1-arg convenience requirement: forward to the full-signature impl with
    /// `createdBy: nil`. Mirrors `SQLiteWikiStore`'s defaulted-parameter convenience.
    @discardableResult
    public func createPage(title: String) throws -> WikiPage {
        try createPage(title: title, createdBy: nil, provenance: [])
    }

    public func updatePage(
        id: PageID, title: String, body: String, lastEditedBy: String? = nil,
        provenance: [PageVersionSourceInput] = []
    ) throws {
        _ = try mutate(event: { result in
            result.didWrite ? self.localEvent(.page, id: id.rawValue, change: .updated) : nil
        }) { db in
            // Existence check — match the pre-refactor contract that threw
            // `.notFound` when the id is gone (the legacy `guard
            // db.changesCount > 0` ran AFTER the UPDATE; this runs FIRST
            // because the refactored body INSERTs into `page_versions` —
            // whose FK on pages(id) would otherwise throw a raw SQLite
            // `FOREIGN KEY constraint failed` instead of the user-friendly
            // `.notFound`). The savepoint rolls back; `mutate` discards the
            // buffered event (no emit on failure) — see
            // `StoreEmissionReentrancyTests.throwingMutationEmitsNothing`.
            let exists = try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM pages WHERE id = ?;",
                arguments: [id.rawValue]
            ) ?? 0
            guard exists == 1 else { throw WikiStoreError.notFound(id) }

            let title = WikiNameRules.sanitized(title)
            let slug = try self.uniqueSlug(from: title, id: id, on: db)
            let bodyData = Data(body.utf8)
            let hash = portableSHA256( bodyData)
                .map { String(format: "%02x", $0) }.joined()
            let now = Date()
            let nowTS = now.timeIntervalSince1970
            let normalizedProvenance = try self.normalizedPageVersionProvenance(provenance, on: db)

            // Page provenance (#page-provenance): the CAS-off path (no
            // `expectedHeadVersionID`, the `wikictl` default — see
            // `PageUpsert.writePage`) now appends a `page_versions` +
            // `activities` row just like the CAS path, closing the "records
            // nothing" hole (pre-v39, only the flat `last_edited_by` string
            // survived). Routes through `appendPageVersionLocked` — NOT public
            // `appendPageVersion` — because (a) `mutate`'s doc warns
            // `dbWriter.write` is NOT reentrant (a public mutator that
            // re-calls `mutate` deadlocks), and (b) `appendPageVersion` is
            // itself a `mutate` wrapper that emits `.page .updated`, so a
            // naive delegation would double-emit (the HIGH hazard in §5.3).
            // This method's own `mutate` wrapper is the single emit site; the
            // shared helper emits nothing.
            //
            // The amend-coalescing check (`tryAmendPageVersion`) at line ~6461
            // IS run on this path too — a rapid same-author save within the
            // 5s window amend-coalesces into the head instead of appending a
            // new row (autosave semantics). The plan's AC.3 row-count test
            // accounts for this by using a DISTINCT author from the create so
            // the amend short-circuit does not suppress the new version row.
            let head = try Self.pageHeadVersionIDLocked(pageID: id, on: db)
            if let amendVersionID = try self.tryAmendPageVersion(
                db: db, pageID: id, head: head, title: title, slug: slug,
                body: body, bodyData: bodyData, hash: hash,
                lastEditedBy: lastEditedBy, provenance: normalizedProvenance, now: now, nowTS: nowTS)
            {
                _ = amendVersionID   // amend already touched the mirror.
                return PageVersionProvenanceResult(versionID: amendVersionID, didWrite: true)
            }
            return try self.createPageVersionWithProvenance(on: db, request: .init(
                pageID: id, head: head, mergeParentID: nil, title: title, body: body,
                bodyData: bodyData, hash: hash, activityAgent: .pageAuthor(lastEditedBy),
                activityKind: "edit", now: now, nowTS: nowTS,
                provenance: normalizedProvenance,
                publication: .main(slug: slug, mirrorMutation: .append)))
        }
    }

    /// Compatibility forwarder — the protected contract under `.preserve`.
    /// See `deleteResources(_:)` for the atomicity + event guarantees.
    public func deletePage(id: PageID) throws {
        try deleteResources(ResourceDeletionRequest(target: .page(id), linkPolicy: .preserve))
    }

    public func resolveTitleToID(_ title: String) throws -> PageID? {
        try dbWriter.read { db in
            // Lowest ULID == oldest page on a duplicate-title collision.
            // COLLATE NOCASE: case-insensitive so [[home]] → "Home".
            if let id = try String.fetchOne(
                db,
                sql: "SELECT id FROM pages WHERE title = ? COLLATE NOCASE ORDER BY id ASC LIMIT 1;",
                arguments: [title]
            ) {
                return PageID(rawValue: id)
            }
            return nil
        }
    }

    public func resolveSourceByName(_ displayName: String) throws -> SourceID? {
        try dbWriter.read { db in
            try self.resolveSourceByNameLocked(displayName, in: db)
        }
    }

    public func replaceLinks(from pageID: PageID, parsedLinks: [ParsedLink]) throws {
        // The locked helper now reports whether rows changed (the composed
        // upsert's didWrite needs it); this public mutator keeps its own
        // unconditional `.updated` event, so the Bool is discarded here.
        _ = try mutate(event: { _ in
            self.localEvent(.page, id: pageID.rawValue, change: .updated)
        }) { db in
            try self.replaceLinksLocked(from: pageID, parsedLinks: parsedLinks, on: db)
        }
    }

    // MARK: - Composed page upsert (cumulative ingestion, plan phase 4 §9)

    /// Result payload for the composed upsert: the caller-facing outcome plus
    /// whether the write changed anything — the version write OR the link
    /// rows (a link-graph change alone, e.g. a stale row swept by a no-op
    /// body save, still emits; an unchanged save emits nothing).
    private struct ComposedUpsertResult {
        let outcome: PageUpsert.Outcome
        let didWrite: Bool
    }

    /// The composed page write: title/id resolution, the
    /// `PageWriteExpectation` check, body canonicalization, the
    /// version/provenance write, and link-graph replacement — ONE
    /// `mutate(event:)` transaction, ONE event.
    ///
    /// Event contract (plan phase 4 §9): a changed commit (content OR link
    /// rows) emits exactly one `ResourceChangeEvent` — `.created` for a new
    /// page, `.updated` otherwise — after the transaction commits; a CAS
    /// conflict (`PageConflictError`), a create-only conflict
    /// (`PageCreateConflictError`), a missing expected target
    /// (`PageExpectedTargetMissingError`), a link-write failure, or any other
    /// throw rolls back every content-bearing row (the savepoint) and emits
    /// NOTHING. The body calls only non-emitting `*Locked` helpers — never a
    /// nested public mutator, which would emit before this transaction
    /// commits and could not be suppressed on rollback (see the `mutate()`
    /// seam doc).
    @discardableResult
    public func upsertPage(
        id: PageID?, title: String, rawBody: String,
        expectation: PageWriteExpectation,
        author: String? = nil,
        provenance: [PageVersionSourceInput] = []
    ) throws -> PageUpsert.Outcome {
        let result = try mutate(event: { (result: ComposedUpsertResult) in
            guard result.didWrite else { return nil }
            return self.localEvent(
                .page, id: result.outcome.id.rawValue,
                change: result.outcome.didCreate ? .created : .updated)
        }) { db in
            try self.upsertPageLocked(
                id: id, title: title, rawBody: rawBody, expectation: expectation,
                author: author, provenance: provenance, on: db)
        }
        return result.outcome
    }

    /// The db-handle core of `upsertPage`. Runs entirely inside the caller's
    /// `mutate` savepoint via non-emitting helpers; never opens a
    /// transaction, never emits.
    private func upsertPageLocked(
        id: PageID?, title: String, rawBody: String,
        expectation: PageWriteExpectation,
        author: String?, provenance: [PageVersionSourceInput],
        on db: Database
    ) throws -> ComposedUpsertResult {
        // 1. Sanitize BEFORE resolving (the same rule as the sequential seam):
        //    the raw title would never match a sanitized stored title, so an
        //    unsanitized upsert of the same unlinkable title would otherwise
        //    create a duplicate page on every save.
        let title = WikiNameRules.sanitized(title)

        // 2. Canonicalize the body's `[[…]]` spans with IN-TRANSACTION
        //    resolvers, so the canonical form agrees with the title graph as
        //    of THIS write (a title that resolves here cannot be un-resolved
        //    by a concurrent write before the commit). Same rewriter and
        //    resolution rules as the sequential seam; the PUBLIC resolvers
        //    would re-enter the writer queue (see `replaceLinksLocked`).
        let canonicalBody = (try WikiLinkRewriter.canonicalize(
            in: rawBody,
            resolvePage: { try self.resolveTitleToIDLocked($0, in: db) },
            resolveSource: { try self.resolveSourceByNameLocked($0, in: db) },
            resolveChat: { try self.resolveChatByTitleLocked($0, in: db) })) ?? rawBody

        // 3. Resolve the target INSIDE the transaction: an explicit id wins
        //    (existence-checked); otherwise the title resolves against
        //    committed pages (lowest ULID on a duplicate-title collision).
        let targetID: PageID?
        if let id {
            let exists = try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM pages WHERE id = ?;",
                arguments: [id.rawValue]
            ) ?? 0
            guard exists == 1 else {
                // Legacy unrestricted updates threw `.notFound` (and still
                // do). An expected-head write is different: the caller PINNED
                // this page by id, so its absence since the read is an
                // expected-state conflict (exit 3), never a notFound and
                // never a silent create.
                if case .expectedHead(let expected) = expectation {
                    throw PageExpectedTargetMissingError(
                        pageID: id, expectedHead: expected, title: title)
                }
                throw WikiStoreError.notFound(id)
            }
            targetID = id
        } else {
            targetID = try resolveTitleToIDLocked(title, in: db)
        }

        // Shared tail for both create paths: page row + first version, then
        // the canonical body's links, all in this savepoint.
        func createAndLink() throws -> ComposedUpsertResult {
            let page = try self.createPageLocked(
                title: title, body: canonicalBody, createdBy: author,
                provenance: provenance, on: db)
            _ = try self.replaceLinksLocked(
                from: page.id, parsedLinks: WikiLinkParser.parse(canonicalBody), on: db)
            return ComposedUpsertResult(
                outcome: PageUpsert.Outcome(id: page.id, didCreate: true), didWrite: true)
        }

        // 4. Expected-state gate + content write.
        var expectedHead: PageVersionID?
        if case .expectedHead(let expected) = expectation { expectedHead = expected }
        switch expectation {
        case .expectedAbsence:
            if let id {
                throw WikiStoreError.unexpected(
                    "create-only write (expectedAbsence) cannot target an explicit page id: \(id.rawValue)")
            }
            if let targetID {
                // The create-only race lost: a page appeared under this title
                // since the caller's missing-page read. Report the conflict
                // carrying the existing page's current head so the agent can
                // re-read and reconcile; the savepoint rolls back (nothing
                // content-bearing was written yet on this path).
                let head = try Self.pageHeadVersionIDLocked(pageID: targetID, on: db)
                throw PageCreateConflictError(pageID: targetID, title: title, actualVersionID: head)
            }
            return try createAndLink()
        case .expectedHead, .unrestricted:
            guard let targetID else {
                if let expectedHead {
                    // The title the caller read no longer resolves to ANY
                    // page — deleted or renamed away since the read. Conflict,
                    // never a silent create: an expected-head write pins an
                    // existing page, and only `.unrestricted` keeps the
                    // legacy create-if-missing behavior.
                    throw PageExpectedTargetMissingError(
                        pageID: nil, expectedHead: expectedHead, title: title)
                }
                // Unrestricted + no target: the legacy create.
                return try createAndLink()
            }
            // Existing page: append a version — CAS for `.expectedHead`,
            // blind legacy write for `.unrestricted`. Both route through
            // `appendPageVersionLocked`, whose body IS `updatePage`'s locked
            // body (slug/hash → CAS check → amend-coalescing → append), so
            // unrestricted semantics — including the autosave amendment —
            // are preserved verbatim; only the transaction scope changed.
            // Then replace the canonical body's links in the SAME savepoint
            // so a link failure rolls the version write back. `didWrite`
            // includes the link delta: a link-graph change alone (a stale
            // row swept, a target that stopped resolving) still emits.
            let version = try appendPageVersionLocked(
                pageID: targetID, title: title, body: canonicalBody,
                expectedHeadVersionID: expectedHead,
                lastEditedBy: author, provenance: provenance, on: db)
            let linksChanged = try replaceLinksLocked(
                from: targetID, parsedLinks: WikiLinkParser.parse(canonicalBody), on: db)
            return ComposedUpsertResult(
                outcome: PageUpsert.Outcome(id: targetID, didCreate: false),
                didWrite: version.didWrite || linksChanged)
        }
    }

    /// The db-handle core of `replaceLinks` — same resolution rules, no
    /// transaction, no event. Callers already inside a write transaction (the
    /// protected deletion's unlink rewrites) route through this instead of the
    /// public mutator, which would re-enter the writer queue and deadlock.
    ///
    /// Returns whether the persisted link rows CHANGED (the resolved row set
    /// after the rewrite differs from the set before it). The composed upsert
    /// ORs this into its `didWrite` so a link-graph change alone — a stale
    /// row swept away, a target that stopped resolving — still emits exactly
    /// one event even though the version write was a no-op.
    @discardableResult
    private func replaceLinksLocked(
        from pageID: PageID, parsedLinks: [ParsedLink], on db: Database
    ) throws -> Bool {
        // Delete all existing outgoing page + source links, then insert the
        // resolved subset. Faithful port of `SQLiteWikiStore.replaceLinks`:
        // canonical-ULID targets validate by id (direct row fetch); legacy
        // and forward links resolve by name via `resolveLinkTarget`. All
        // resolvers used here are the `*Locked` variants that take the
        // in-transaction `db` — the public `resolveTitleToID` /
        // `resolveSourceByName` open their own `dbWriter.read`, which would
        // re-enter the DatabasePool's serial queue and hit GRDB's fatal
        // "Database methods are not reentrant".
        let before = try Self.outgoingLinkRowsLocked(pageID, on: db)
        try db.execute(sql: "DELETE FROM page_links WHERE from_page_id = ?;",
                       arguments: [pageID.rawValue])
        try db.execute(sql: "DELETE FROM source_links WHERE from_page_id = ?;",
                       arguments: [pageID.rawValue])
        for link in parsedLinks {
            switch link.linkType {
            case .page:
                let resolved: PageID?
                if let id = try self.canonicalLinkID(link, in: db) {
                    resolved = id
                } else {
                    resolved = try self.resolveLinkTarget(
                        link, using: self.resolveTitleToIDLocked, in: db)
                }
                guard let resolved else { continue }
                try db.execute(sql: """
                INSERT OR IGNORE INTO page_links (from_page_id, to_page_id, link_text)
                VALUES (?, ?, ?);
                """, arguments: [pageID.rawValue, resolved.rawValue, link.linkText])
            case .source:
                let resolved: SourceID?
                if let id = try self.canonicalLinkID(link, in: db) {
                    resolved = SourceID(rawValue: id.rawValue)
                } else {
                    resolved = try self.resolveLinkTarget(
                        link, using: self.resolveSourceByNameLocked, in: db)
                }
                guard let resolved else { continue }
                // Resolve the `@vN` ordinal (1-based) to a concrete smv id;
                // NULL when unpinned or out-of-range (follows the active ref).
                let pinID = try link.versionPin.flatMap {
                    try self.resolveVersionPin($0, sourceID: resolved, in: db)
                }
                // Embed source links (`![[source:…]]`) write a DISTINCT edge
                // with role='embed' — the `source_links_edge` unique index
                // treats (from, to, role, pin) as distinct, so a cite + embed
                // to the same source coexist as separate rows (Phase 4a, AC.3).
                let role = link.isEmbed ? "embed" : "cite"
                try db.execute(sql: """
                INSERT OR IGNORE INTO source_links
                    (from_page_id, to_source_id, link_text, role, pinned_version_id)
                VALUES (?, ?, ?, ?, ?);
                """, arguments: [pageID.rawValue, resolved.rawValue, link.linkText,
                                 role, pinID?.rawValue])
            case .chat:
                // Chat links resolve at render time (no persisted graph edge).
                continue
            }
        }
        return try Self.outgoingLinkRowsLocked(pageID, on: db) != before
    }

    /// Ordered, comparable dump of a page's outgoing `page_links` +
    /// `source_links` rows (every persisted column) — the change fingerprint
    /// `replaceLinksLocked` compares so a composed upsert can emit when the
    /// LINK GRAPH changed even though the body (and therefore the version
    /// write) did not.
    private static func outgoingLinkRowsLocked(
        _ pageID: PageID, on db: Database
    ) throws -> [String] {
        var rows = try String.fetchAll(db, sql: """
            SELECT from_page_id || ':' || to_page_id || ':' || link_text
            FROM page_links WHERE from_page_id = ?
            ORDER BY to_page_id, link_text
            """, arguments: [pageID.rawValue])
        rows += try String.fetchAll(db, sql: """
            SELECT from_page_id || ':' || to_source_id || ':' || link_text
                   || ':' || role || ':' || COALESCE(pinned_version_id, '')
            FROM source_links WHERE from_page_id = ?
            ORDER BY to_source_id, link_text, role
            """, arguments: [pageID.rawValue])
        return rows
    }

    // MARK: - WikiStore protocol: Sources

    /// The active extractor registrations' declared input surface, kept in
    /// sync by the owning `WikiStoreModel`. Registration-driven recognition:
    /// when the byte sniffer resolves a file to a generic archive container
    /// (`application/zip`) but an ACTIVE registration declares the file's
    /// extension or MIME as its input (a `.docx` IS a zip), the registered
    /// type is what the source records — the package's registration is the
    /// declaration that this content has an extraction path. `.none` (the
    /// default) keeps sniff-only behavior.
    public var registeredExtractionInputs: RegisteredExtractionInputs = .none

    /// Source-format claims from the active, validated renderer catalog.
    /// This is the single ingest promotion seam (see ``rendererCanonicalMIME``)
    /// and a repair-candidate input; it stays separate from extractor
    /// registrations because renderer claims imply no extraction path.
    public var registeredRendererSourceTypes: RegisteredRendererSourceTypes = .none

    /// Applies registration-driven promotion to one detection result's
    /// stored MIME. Pure aside from reading `registeredExtractionInputs`.
    private func registeredPromotedMIME(
        _ detected: ContentTypeDetectionResult,
        hints: ContentTypeDetectionHints
    ) -> String? {
        registeredExtractionInputs.promotedMIME(
            detectedMIME: detected.normalizedMIMEType,
            declaredMIME: hints.declaredMIME?.value,
            filenameExtension: hints.filenameExtension)
    }

    private func rendererCanonicalMIME(
        _ detected: ContentTypeDetectionResult,
        hints: ContentTypeDetectionHints,
        data: Data
    ) -> String? {
        guard detected.evidence.contains(where: { $0.origin == .binarySignature }) == false else {
            return nil
        }
        let persistedMIME = detected.normalizedMIMEType
        let declaredMIME = ContentTypeDetector.normalizeMIMEType(hints.declaredMIME?.value)
        let candidateMIME = declaredMIME ?? persistedMIME
        // Extension fallback is a last resort for INCONCLUSIVE MIME only.
        // A caller-declared MIME is authoritative: it either is a claim
        // alias/canonical (strong match) or it conflicts. A sniffed generic
        // result (nil, octet-stream, or probable text/plain) says nothing
        // about format identity, so a declared extension claim may resolve it.
        let allowExtensionFallback: Bool
        if let declaredMIME {
            allowExtensionFallback = declaredMIME == MimeType.octetStream
        } else {
            allowExtensionFallback = persistedMIME == nil
                || persistedMIME == MimeType.octetStream
                || persistedMIME == "text/plain"
        }
        let resolution = registeredRendererSourceTypes.resolve(
            mimeType: candidateMIME,
            filenameExtension: hints.filenameExtension,
            boundedBytes: data,
            bytesAreComplete: data.count <= ContentArtifactValidationLimits.maximumInputByteCount,
            artifactKind: .source,
            allowInconclusiveMIMEExtensionFallback: allowExtensionFallback)
        guard case let .resolved(claim) = resolution else { return nil }
        // A declared non-inconclusive MIME that is not a claim MIME never
        // reaches here as a fallback: `allowExtensionFallback` above keeps the
        // strong tier as the only route, and the strong tier requires the
        // MIME to be a declared claim value.
        return claim.canonicalMIMEType.rawValue
    }

    private static func logContentTypeConflicts(
        _ result: ContentTypeDetectionResult,
        filename: String
    ) {
        guard !result.conflicts.isEmpty else { return }
        let origins = result.conflicts.map(\.conflictingEvidence.origin.rawValue).joined(separator: ",")
        let chosenMIME = result.normalizedMIMEType ?? "nil"
        DebugLog.store(
            "Content type conflict: filename=\(filename) chosen=\(chosenMIME) origins=\(origins)")
    }

    public func addSource(
        filename: String,
        data: Data,
        detectionHints: ContentTypeDetectionHints,
        ingestMetadata: SourceIngestMetadata?,
        provenance: SourceProvenance?,
        role: SourceRole,
        originalPath: String?,
        activityID: String?,
        resolvedDisplayName: String??
    ) throws -> SourceSummary {
        let ext = (filename as NSString).pathExtension.lowercased()
        let fallbackUTIMIME: String? = {
            #if canImport(UniformTypeIdentifiers)
            ext.isEmpty ? nil : UTType(filenameExtension: ext)?.preferredMIMEType
            #else
            nil
            #endif
        }()
        let effectiveHints = ContentTypeDetectionHints(
            declaredMIME: detectionHints.declaredMIME,
            filenameExtension: detectionHints.filenameExtension ?? (ext.isEmpty ? nil : ext),
            utiMIME: detectionHints.utiMIME ?? fallbackUTIMIME)
        let detected = ContentTypeDetector.detect(.init(data: data, hints: effectiveHints))
        Self.logContentTypeConflicts(detected, filename: filename)
        return try addSource(
            filename: filename,
            data: data,
            externalItemKey: ingestMetadata?.externalItemID,
            externalItemTitle: ingestMetadata?.externalItemTitle,
            mimeType: detected.normalizedMIMEType,
            provenance: provenance,
            role: role,
            originalPath: originalPath,
            activityID: activityID,
            resolvedDisplayName: resolvedDisplayName)
    }

    public func addSource(
        filename: String, data: Data,
        externalItemKey: String? = nil, externalItemTitle: String? = nil,
        mimeType: String? = nil, provenance: SourceProvenance? = nil,
        role: SourceRole = .primary, originalPath: String? = nil,
        activityID: String? = nil, resolvedDisplayName: String?? = nil
    ) throws -> SourceSummary {
        // Resolve the display name BEFORE entering the locked mutate path
        // (a CSV-ish PDFKit parse would extend the write transaction past the
        // 5 s busy_timeout — issue #229).
        let ext = (filename as NSString).pathExtension.lowercased()
        let utiMime: String? = {
            #if canImport(UniformTypeIdentifiers)
            return ext.isEmpty ? nil : UTType(filenameExtension: ext)?.preferredMIMEType
            #else
            return nil
            #endif
        }()
        let hints = ContentTypeDetectionHints(
            declaredMIME: mimeType.map { .init($0, origin: .trustedGenerated) },
            filenameExtension: ext.isEmpty ? nil : ext,
            utiMIME: utiMime)
        let detection = ContentTypeDetector.detect(.init(data: data, hints: hints))
        // Registration-driven recognition: the ONE authoritative promotion
        // site. Every ingestion path funnels through this addSource, and a
        // registered zip-container input (a `.docx`) must store its
        // registered type even though the trusted declared MIME also loses
        // to the archive signature in `chooseEvidence` — the ACTIVE
        // registration's declared input is the more specific read.
        let mime = rendererCanonicalMIME(detection, hints: hints, data: data)
            ?? registeredPromotedMIME(detection, hints: hints)
            ?? detection.normalizedMIMEType
        Self.logContentTypeConflicts(detection, filename: filename)
        let displayName: String?
        if let resolved = resolvedDisplayName ?? DisplayNameResolver.resolve(
            filename: filename, data: data, mimeType: mime,
            externalItemTitle: externalItemTitle) {
            displayName = WikiNameRules.sanitized(resolved)
        } else if !WikiNameRules.isLinkable(filename) {
            displayName = WikiNameRules.sanitized(filename)
        } else {
            displayName = nil
        }

        return try mutate(event: { source in
            self.localEvent(.source, id: source.id.rawValue, change: .created)
        }) { db in
            guard data.count <= Self.ingestByteCap else {
                throw WikiStoreError.unexpected(
                    "source \(data.count) bytes exceeds cap \(Self.ingestByteCap)")
            }
            let contentHash = portableSHA256( data)
                .map { String(format: "%02x", $0) }.joined()

            // Dedup against sources.content_hash.
            if let dupRow = try Row.fetchOne(
                db,
                sql: """
                SELECT id, filename, ext, mime_type, byte_size, created_at, updated_at, version,
                       external_item_key, external_item_title, display_name, role
                FROM sources WHERE content_hash = ? LIMIT 1;
                """,
                arguments: [contentHash]
            ) {
                let existing = try Self.readSourceSummary(from: dupRow)
                throw WikiStoreError.duplicateContent(existing: existing)
            }

            let id = SourceID(rawValue: ULID.generate())
            let now = Date()
            let nowTS = now.timeIntervalSince1970
            let sourceID = id.rawValue

            // 0. The sources identity row FIRST (FK target for source_versions
            //    and refs).
            try db.execute(sql: """
            INSERT INTO sources
              (id, filename, ext, mime_type, byte_size, created_at, updated_at, version,
               external_item_key, external_item_title, display_name, content_hash, role)
            VALUES (?, ?, ?, ?, ?, ?, ?, 1, ?, ?, ?, ?, ?);
            """, arguments: [sourceID, filename, ext, mime, Int64(data.count),
                            nowTS, nowTS,
                            externalItemKey, externalItemTitle, displayName,
                            contentHash, role.rawValue])

            // 1. Blob (identical bytes = one row, ever).
            try db.execute(sql: """
            INSERT OR IGNORE INTO blobs (hash, byte_size, content) VALUES (?, ?, ?);
            """, arguments: [contentHash, Int64(data.count), data])

            // 2. Import/fetch activity + associated agent. When provenance is
            //    present, seed a real provider agent + activity carrying
            //    plan/external_ref; otherwise the synthetic legacy-import agent
            //    + a bare 'import' activity (byte-identical to pre-Phase-3).
            //    When activityID is provided (Phase 4 snapshot), reuse it.
            let resolvedActivityID: String
            if let activityID {
                resolvedActivityID = activityID
            } else {
                let agentID: String
                let activityKind: String
                if let prov = provenance {
                    agentID = try self.ensureAgent(
                        name: prov.agentName, kind: prov.agentKind,
                        version: prov.agentVersion, externalRef: nil, on: db)
                    activityKind = prov.activityKind
                } else {
                    agentID = try self.legacyImportAgentID(on: db)
                    activityKind = "import"
                }
                resolvedActivityID = ULID.generate()
                try db.execute(sql: """
                INSERT INTO activities (id, kind, agent_id, plan, external_ref, started_at, ended_at)
                VALUES (?, ?, ?, ?, ?, ?, ?);
                """, arguments: [resolvedActivityID, activityKind, agentID,
                                provenance?.plan, provenance?.externalRef, nowTS, nowTS])
            }

            // 3. v1 version (parent_id NULL, the content blob).
            let versionID = SourceVersionID(rawValue: ULID.generate())
            try db.execute(sql: """
            INSERT INTO source_versions (id, source_id, parent_id, blob_hash,
                                         mime_type, original_path, activity_id, external_identity, fetched_at)
            VALUES (?, ?, NULL, ?, ?, ?, ?, ?, ?);
            """, arguments: [versionID.rawValue, sourceID, contentHash, mime,
                            originalPath, resolvedActivityID,
                            provenance?.externalIdentity, nowTS])

            // 4. Active ref (generation 1).
            try db.execute(sql: """
            INSERT INTO refs (kind, owner_id, version_id, generation, updated_at)
            VALUES ('source-content', ?, ?, 1, ?);
            """, arguments: [sourceID, versionID.rawValue, nowTS])

            // Name-only FTS index entry (the body is indexed once processed
            // markdown is appended). Best-effort; inline (pure SQL).
            self.upsertSourceSearch(sourceID: id, body: "", on: db)

            return SourceSummary(
                id: id, filename: filename, ext: ext, mimeType: mime,
                byteSize: data.count, createdAt: now, updatedAt: now, version: 1,
                externalItemKey: externalItemKey, externalItemTitle: externalItemTitle,
                displayName: displayName, role: role
            )
        }
    }

    /// 2-arg convenience requirement: forward to the full-signature impl with
    /// all trailing args at their defaults (`nil` / `.primary`). Mirrors
    /// `SQLiteWikiStore`'s defaulted-parameter convenience.
    @discardableResult
    public func addSource(filename: String, data: Data) throws -> SourceSummary {
        try addSource(
            filename: filename, data: data,
            externalItemKey: nil, externalItemTitle: nil, mimeType: nil,
            provenance: nil, role: .primary, originalPath: nil,
            activityID: nil, resolvedDisplayName: nil)
    }


    public func addBytelessSource(
        filename: String, mimeType: String? = nil,
        provenance: SourceProvenance, role: SourceRole = .primary
    ) throws -> SourceSummary {
        let mimeType = ContentTypeDetector.normalizeMIMEType(mimeType)
        return try mutate(event: { source in
            self.localEvent(.source, id: source.id.rawValue, change: .created)
        }) { db in
            // Byteless dedup: same external_identity among blob_hash IS NULL versions.
            if let extID = provenance.externalIdentity {
                if let dupRow = try Row.fetchOne(
                    db,
                    sql: """
                    SELECT s.id, s.filename, s.ext, s.mime_type, s.byte_size,
                           s.created_at, s.updated_at, s.version,
                           s.external_item_key, s.external_item_title, s.display_name, s.role
                    FROM sources s
                    JOIN source_versions sv ON sv.source_id = s.id
                    WHERE sv.external_identity = ? AND sv.blob_hash IS NULL
                    LIMIT 1;
                    """,
                    arguments: [extID]
                ) {
                    let existing = try Self.readSourceSummary(from: dupRow)
                    throw WikiStoreError.duplicateContent(existing: existing)
                }
            }

            let id = SourceID(rawValue: ULID.generate())
            let ext = (filename as NSString).pathExtension.lowercased()
            let utiMime: String? = {
                #if canImport(UniformTypeIdentifiers)
                return ext.isEmpty ? nil : UTType(filenameExtension: ext)?.preferredMIMEType
                #else
                return nil
                #endif
            }()
            let mime = mimeType ?? utiMime
            let now = Date()
            // Display-name resolution mirrors addSource — pass empty Data.
            let displayName: String?
            if let resolved = DisplayNameResolver.resolve(
                filename: filename, data: Data(), mimeType: mime,
                externalItemTitle: nil) {
                displayName = WikiNameRules.sanitized(resolved)
            } else if !WikiNameRules.isLinkable(filename) {
                displayName = WikiNameRules.sanitized(filename)
            } else {
                displayName = nil
            }
            let nowTS = now.timeIntervalSince1970
            let sourceID = id.rawValue

            // 0. The sources identity row FIRST (byte_size = 0, content_hash NULL).
            //    A byteless sync source starts in the fetcher lifecycle as
            //    `pending`: it is exactly the shape an active fetcher claims.
            try db.execute(sql: """
            INSERT INTO sources
              (id, filename, ext, mime_type, byte_size, created_at, updated_at, version,
               external_item_key, external_item_title, display_name, content_hash, role, fetch_state)
            VALUES (?, ?, ?, ?, 0, ?, ?, 1, NULL, NULL, ?, NULL, ?, ?);
            """, arguments: [sourceID, filename, ext, mime, nowTS, nowTS,
                            displayName, role.rawValue, SourceFetchState.pending.rawValue])

            // 1. Fetch/import activity + real provider agent (provenance is
            //    required for byteless sources).
            let agentID = try self.ensureAgent(
                name: provenance.agentName, kind: provenance.agentKind,
                version: provenance.agentVersion, externalRef: nil, on: db)
            let activityID = ULID.generate()
            try db.execute(sql: """
            INSERT INTO activities (id, kind, agent_id, plan, external_ref, started_at, ended_at)
            VALUES (?, ?, ?, ?, ?, ?, ?);
            """, arguments: [activityID, provenance.activityKind, agentID,
                            provenance.plan, provenance.externalRef, nowTS, nowTS])

            // 2. v1 content version (blob_hash NULL, external_identity set).
            let versionID = SourceVersionID(rawValue: ULID.generate())
            try db.execute(sql: """
            INSERT INTO source_versions (id, source_id, parent_id, blob_hash,
                                         mime_type, activity_id, external_identity, fetched_at)
            VALUES (?, ?, NULL, NULL, ?, ?, ?, ?);
            """, arguments: [versionID.rawValue, sourceID, mime, activityID,
                            provenance.externalIdentity, nowTS])

            // 3. Active ref (generation 1).
            try db.execute(sql: """
            INSERT INTO refs (kind, owner_id, version_id, generation, updated_at)
            VALUES ('source-content', ?, ?, 1, ?);
            """, arguments: [sourceID, versionID.rawValue, nowTS])

            // Name-only FTS entry (the transcript is indexed when
            // appendProcessedMarkdown runs). Best-effort; inline.
            self.upsertSourceSearch(sourceID: id, body: "", on: db)

            return SourceSummary(
                id: id, filename: filename, ext: ext, mimeType: mime,
                byteSize: 0, createdAt: now, updatedAt: now, version: 1,
                externalItemKey: nil, externalItemTitle: nil,
                displayName: displayName, role: role
            )
        }
    }


    public func listSources() throws -> [SourceSummary] {
        try dbWriter.read { db in
            let rows = try Row.fetchAll(db, sql: """
            SELECT id, filename, ext, mime_type, byte_size, created_at, updated_at,
                   version, ingested_at, external_item_key, external_item_title,
                   display_name, content_hash, role
            FROM sources ORDER BY updated_at DESC;
            """)
            return try rows.map { row in
                try Self.readSourceSummary(from: row)
            }
        }
    }

    public func sourceContent(id: SourceID) throws -> Data {
        try dbWriter.read { db in
            // 1. Resolve the active content version (ref → version, else
            //    default-active MAX(id)). Mirrors `SQLiteWikiStore.sourceContent`.
            let cols = "sv.id, sv.source_id, sv.parent_id, sv.blob_hash"
            var row = try Row.fetchOne(
                db,
                sql: """
                SELECT \(cols)
                FROM refs r
                JOIN source_versions sv ON sv.id = r.version_id
                WHERE r.kind = 'source-content' AND r.owner_id = ?;
                """,
                arguments: [id.rawValue]
            )
            if row == nil {
                // No ref → default-active rule: MAX(id) version.
                row = try Row.fetchOne(
                    db,
                    sql: """
                    SELECT \(cols)
                    FROM source_versions
                    WHERE source_id = ? ORDER BY id DESC LIMIT 1;
                    """,
                    arguments: [id.rawValue]
                )
            }
            guard let row else {
                // No version rows at all → unknown source.
                throw WikiStoreError.sourceNotFound(id)
            }

            // 2. Byteless source (blob_hash IS NULL) → empty Data (never throws).
            //    Mirrors `SQLiteWikiStore.sourceContent`'s explicit byteless path.
            let blobHash: String? = row["blob_hash"]
            guard let blobHash else { return Data() }

            // 3. Read the blob bytes.
            guard let blobRow = try Row.fetchOne(
                db,
                sql: "SELECT content FROM blobs WHERE hash = ?;",
                arguments: [blobHash]
            ) else {
                // A version points at a blob that is missing — an integrity
                // break (blob writes always precede version writes). Treat as
                // byteless (empty Data) rather than crashing, matching
                // `SQLiteWikiStore.sourceContent`'s resilient fallback.
                return Data()
            }
            return blobRow["content"]
        }
    }

    /// Reads one immutable source version directly. Unlike `sourceContent(id:)`,
    /// this method never follows a live ref or the default-active fallback.
    public func sourceContent(versionID: SourceVersionID) throws -> Data {
        try dbWriter.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT blob_hash FROM source_versions WHERE id = ?;",
                arguments: [versionID.rawValue]
            ) else {
                throw WikiStoreError.sourceVersionNotFound(versionID)
            }
            let blobHash: String? = row["blob_hash"]
            guard let blobHash else { return Data() }
            guard let blobRow = try Row.fetchOne(
                db,
                sql: "SELECT content FROM blobs WHERE hash = ?;",
                arguments: [blobHash]
            ) else {
                return Data()
            }
            return blobRow["content"]
        }
    }

    public func rendererInputByteCount(_ input: RendererBridgeInput) throws -> Int? {
        try dbWriter.read { db in
            switch input {
            case .source(let versionID):
                return try Int.fetchOne(
                    db,
                    sql: """
                    SELECT CASE
                        WHEN sv.blob_hash IS NULL THEN 0
                        ELSE b.byte_size
                    END
                    FROM source_versions sv
                    LEFT JOIN blobs b ON b.hash = sv.blob_hash
                    WHERE sv.id = ?;
                    """,
                    arguments: [versionID.rawValue]
                )
            case .markdown(let versionID):
                return try Int.fetchOne(
                    db,
                    sql: """
                    SELECT b.byte_size
                    FROM source_markdown_versions smv
                    JOIN blobs b ON b.hash = smv.blob_hash
                    WHERE smv.id = ?;
                    """,
                    arguments: [versionID.rawValue]
                )
            case .inlineArtifact(let artifact):
                return artifact.bytes.count
            }
        }
    }

    /// Compatibility forwarder — the protected contract under `.preserve`.
    /// Provenance blockers throw the typed restriction before any write.
    /// See `deleteResources(_:)` for the atomicity + event guarantees.
    public func deleteSource(id: SourceID) throws {
        try deleteResources(ResourceDeletionRequest(target: .source(id), linkPolicy: .preserve))
    }

    // MARK: - Protected deletion (issue #219 hardening)
    //
    // One write transaction owns impact discovery, provenance validation,
    // optional link rewrites, mandatory bookmark cleanup, and target deletion.
    // Events are buffered by `mutateBatch` and emitted strictly after commit —
    // a rollback emits nothing, and a missing target emits no false
    // target-deleted event.

    /// TEST SEAM — never passed by production code. `deleteResources` offers
    /// an internal overload taking a `ProtectedDeletionFailurePoint` so tests
    /// can throw at a deterministic stage (default `.none`, the only value
    /// production uses). A parameter, not stored state: nothing to reset, no
    /// unsynchronized access.
    public func deletionImpact(for targets: Set<ResourceDeletionTarget>) throws -> DeletionImpact {
        try dbWriter.read { db in
            try self.deletionImpact(for: targets, on: db)
        }
    }

    @discardableResult
    public func deleteResources(_ request: ResourceDeletionRequest) throws -> ResourceDeletionResult {
        try deleteResources(request, failurePoint: .none)
    }

    /// Internal overload backing the test seam. Internal to the module; app
    /// and CLI code only ever see the public single-argument form.
    func deleteResources(
        _ request: ResourceDeletionRequest,
        failurePoint: ProtectedDeletionFailurePoint
    ) throws -> ResourceDeletionResult {
        try mutateBatch(events: { result in
            var events: [ResourceChangeEvent] = []
            // Rewritten linking pages first …
            for pageID in result.rewrittenPageIDs {
                events.append(self.localEvent(.page, id: pageID.rawValue, change: .updated))
            }
            // … then every removed bookmark leaf (one tree invalidation per
            // leaf — subscribers reload the complete tree, which also picks
            // up renumbered siblings, so no per-sibling position events) …
            for bookmarkID in result.removedBookmarkIDs {
                events.append(self.localEvent(.bookmark, id: bookmarkID.rawValue, change: .deleted))
            }
            // … and finally one deleted event per target row that actually
            // existed (never a false event for a missing id).
            for target in ResourceDeletionTarget.sorted(Set(result.deletedTargets)) {
                switch target {
                case .page(let id):
                    events.append(self.localEvent(.page, id: id.rawValue, change: .deleted))
                case .source(let id):
                    events.append(self.localEvent(.source, id: id.rawValue, change: .deleted))
                }
            }
            return events
        }) { db in
            try self.deleteResourcesLocked(request, failurePoint: failurePoint, on: db)
        }
    }

    /// The db-handle core of the protected deletion. Runs entirely inside the
    /// caller's `mutateBatch` savepoint; never opens a transaction or emits an
    /// event.
    private func deleteResourcesLocked(
        _ request: ResourceDeletionRequest,
        failurePoint: ProtectedDeletionFailurePoint,
        on db: Database
    ) throws -> ResourceDeletionResult {
        let pageIDs = request.pageIDs
        let sourceIDs = request.sourceIDs

        // 1. Recheck the impact INSIDE the write transaction. The pre-delete
        //    snapshot the UI showed is advisory — this re-read is authoritative.
        let impact = try deletionImpact(for: request.targets, on: db)

        // 2. Provenance validation BEFORE the first mutation (AC.6): any
        //    blocker — even one whose citing page is itself selected for
        //    deletion — stops the complete batch with zero writes.
        if let blockers = NonEmptyProvenanceDeletionBlockers(impact.provenanceBlockers) {
            throw WikiStoreError.deletionRestricted(.provenance(blockers))
        }

        // 3. Optional link rewrites (AC.4, AC.5): each distinct linking page
        //    is rewritten at most once, and pages in the deletion set are
        //    excluded (their bodies vanish with them).
        var rewrittenPageIDs: [PageID] = []
        if request.linkPolicy == .unlink {
            for linkingPage in impact.linkingPages {
                if try rewritePageUnlinkingTargets(
                    pageID: linkingPage.pageID,
                    deletedPageIDs: pageIDs,
                    deletedSourceIDs: sourceIDs,
                    on: db)
                {
                    rewrittenPageIDs.append(linkingPage.pageID)
                }
            }
        }
        try throwIfFailureInjected(failurePoint, at: .afterRewrite)

        // 4. Mandatory bookmark cleanup (AC.1, AC.2, AC.14): every leaf
        //    pointing at a deleted target goes, with sibling renumbering —
        //    even when the target row itself is already gone (stale rows).
        let removedBookmarkIDs = try deleteBookmarksMatching(
            pageIDs: pageIDs, sourceIDs: sourceIDs, on: db)
        try throwIfFailureInjected(failurePoint, at: .afterBookmarkCleanup)

        // 5. Target rows + dependent graph rows (AC.14: a missing target is an
        //    idempotent no-op and produces no result entry).
        try throwIfFailureInjected(failurePoint, at: .beforeTargetDeletion)
        var deletedTargets: [ResourceDeletionTarget] = []
        for id in pageIDs {
            if try deletePageTargetRow(id, on: db) { deletedTargets.append(.page(id)) }
        }
        for id in sourceIDs {
            if try deleteSourceTargetRow(id, on: db) { deletedTargets.append(.source(id)) }
        }

        return ResourceDeletionResult(
            deletedTargets: deletedTargets,
            rewrittenPageIDs: rewrittenPageIDs,
            removedBookmarkIDs: removedBookmarkIDs,
            incomingLinkCount: impact.incomingLinkCount)
    }

    /// Throws when the test seam names exactly `expected`. Production runs
    /// with `.none`, which matches nothing.
    private func throwIfFailureInjected(
        _ failurePoint: ProtectedDeletionFailurePoint,
        at expected: ProtectedDeletionFailurePoint
    ) throws {
        guard failurePoint == expected else { return }
        throw WikiStoreError.unexpected(
            "protected deletion failure injected at \(expected) (test seam)")
    }

    /// Computes the deletion impact on an open database handle — shared by the
    /// read-side `deletionImpact(for:)` and the in-transaction recheck inside
    /// `deleteResourcesLocked`, so the preflight snapshot and the write-time
    /// truth can never drift in shape.
    private func deletionImpact(
        for targets: Set<ResourceDeletionTarget>, on db: Database
    ) throws -> DeletionImpact {
        let pageIDs = ResourceDeletionTarget.sorted(targets).compactMap(\.pageID)
        let sourceIDs = ResourceDeletionTarget.sorted(targets).compactMap(\.sourceID)
        let pageStrings = pageIDs.map(\.rawValue)
        let sourceStrings = sourceIDs.map(\.rawValue)

        // Incoming linking pages (both link kinds), excluding pages that are
        // themselves in the deletion set.
        var linkingIDStrings: Set<String> = []
        if !pageStrings.isEmpty {
            let rows = try String.fetchAll(db, sql: """
            SELECT DISTINCT from_page_id FROM page_links
            WHERE to_page_id IN (\(Self.placeholders(pageStrings.count)));
            """, arguments: StatementArguments(pageStrings))
            linkingIDStrings.formUnion(rows)
        }
        if !sourceStrings.isEmpty {
            let rows = try String.fetchAll(db, sql: """
            SELECT DISTINCT from_page_id FROM source_links
            WHERE to_source_id IN (\(Self.placeholders(sourceStrings.count)));
            """, arguments: StatementArguments(sourceStrings))
            linkingIDStrings.formUnion(rows)
        }
        linkingIDStrings.subtract(pageStrings)
        let linkingIDs = linkingIDStrings.sorted().map(PageID.init(rawValue:))

        // Presentation titles for the linking pages (nil when the row vanished).
        var titles: [String: String] = [:]
        if !linkingIDs.isEmpty {
            let linkingStrings = linkingIDs.map(\.rawValue)
            let rows = try Row.fetchAll(db, sql: """
            SELECT id, title FROM pages WHERE id IN (\(Self.placeholders(linkingStrings.count)));
            """, arguments: StatementArguments(linkingStrings))
            for row in rows {
                let rowID: String = row["id"]
                let title: String? = row["title"]
                if let title { titles[rowID] = title }
            }
        }
        let linkingPages = linkingIDs.map { id in
            DeletionLinkingPage(pageID: id, title: titles[id.rawValue])
        }

        // Incoming link EDGE count, excluding edges that start on a page in
        // the deletion set (those spans vanish with their page — they neither
        // survive as ghost links nor get unlinked).
        var incomingLinkCount = 0
        if !pageStrings.isEmpty {
            incomingLinkCount += try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM page_links
            WHERE to_page_id IN (\(Self.placeholders(pageStrings.count)))
              AND from_page_id NOT IN (\(Self.placeholders(pageStrings.count)));
            """, arguments: StatementArguments(pageStrings + pageStrings)) ?? 0
        }
        if !sourceStrings.isEmpty {
            incomingLinkCount += try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM source_links
            WHERE to_source_id IN (\(Self.placeholders(sourceStrings.count)))
              AND from_page_id NOT IN (\(Self.placeholders(pageStrings.count)));
            """, arguments: StatementArguments(sourceStrings + pageStrings)) ?? 0
        }

        // Matching bookmark leaves. Only page/source REF kinds match — folders
        // and chat refs are untouched by construction.
        var matchedNodes: [(id: String, parentID: String?)] = []
        if !pageStrings.isEmpty || !sourceStrings.isEmpty {
            var conditions: [String] = []
            var values: [String] = []
            if !pageStrings.isEmpty {
                conditions.append("(kind = ? AND target_id IN (\(Self.placeholders(pageStrings.count))))")
                values.append(BookmarkNodeKind.pageRef.rawValue)
                values.append(contentsOf: pageStrings)
            }
            if !sourceStrings.isEmpty {
                conditions.append("(kind = ? AND target_id IN (\(Self.placeholders(sourceStrings.count))))")
                values.append(BookmarkNodeKind.sourceRef.rawValue)
                values.append(contentsOf: sourceStrings)
            }
            let rows = try Row.fetchAll(db, sql: """
            SELECT id, parent_id FROM bookmark_nodes
            WHERE \(conditions.joined(separator: " OR "))
            ORDER BY id ASC;
            """, arguments: StatementArguments(values))
            for row in rows {
                let parentID: String? = row["parent_id"]
                matchedNodes.append((row["id"], parentID))
            }
        }

        // Folder display paths (presentation): walk each matched node's parent
        // chain through the folder-label map. Same spelling as the model's
        // `bookmarkDisplayPath` — `"Bookmarks"` for root-level nodes.
        let folderMap = try Self.folderLabels(on: db)
        let matchedBookmarks: [DeletionBookmarkImpact] = matchedNodes.map { node in
            let path = Self.bookmarkFolderPath(
                parentID: node.parentID, folderLabels: folderMap) ?? "Bookmarks"
            return DeletionBookmarkImpact(
                nodeID: BookmarkID(rawValue: node.id),
                folderPath: path)
        }

        // Provenance blockers for the selected sources, in the raw
        // (page, version, source) SQL order, deduplicated across sources.
        var blockers: [ProvenanceDeletionBlocker] = []
        var seenBlockers = Set<ProvenanceDeletionBlocker>()
        for sourceID in sourceIDs {
            for blocker in try provenanceDeletionBlockers(sourceID: sourceID, on: db)?.values ?? [] {
                if seenBlockers.insert(blocker).inserted {
                    blockers.append(blocker)
                }
            }
        }

        return DeletionImpact(
            linkingPages: linkingPages,
            bookmarks: matchedBookmarks,
            provenanceBlockers: blockers,
            incomingLinkCount: incomingLinkCount)
    }

    /// `(?, ?, …)` with `count` placeholders — the expanded IN-clause form.
    /// The store binds IN lists by explicit placeholders (GRDB expands each
    /// bound value), which keeps every argument a plain `String` at the type
    /// level instead of a nested array.
    private static func placeholders(_ count: Int) -> String {
        Array(repeating: "?", count: count).joined(separator: ", ")
    }

    /// All folder nodes as `(id → (parent, label))`, for display-path walks.
    private static func folderLabels(on db: Database) throws -> [String: (parent: String?, label: String)] {
        let rows = try Row.fetchAll(db, sql: """
        SELECT id, parent_id, label FROM bookmark_nodes WHERE kind = ?;
        """, arguments: [BookmarkNodeKind.folder.rawValue])
        var map: [String: (parent: String?, label: String)] = [:]
        for row in rows {
            let parentID: String? = row["parent_id"]
            let label: String? = row["label"]
            map[row["id"]] = (parentID, label ?? "")
        }
        return map
    }

    /// The slash-delimited folder path above `parentID` (`"Bookmarks"` when
    /// the node sits at the root or the chain can't be resolved). Mirrors
    /// `BookmarkNode.displayPath` + the model's `bookmarkDisplayPath`.
    private static func bookmarkFolderPath(
        parentID: String?, folderLabels: [String: (parent: String?, label: String)]
    ) -> String? {
        guard let parentID else { return nil } // root-level → caller says "Bookmarks"
        var segments: [String] = []
        var current: String? = parentID
        var depth = 0
        let maxDepth = 64
        while let id = current, depth < maxDepth {
            depth += 1
            guard let folder = folderLabels[id] else { break }
            if !folder.label.isEmpty { segments.insert(folder.label, at: 0) }
            current = folder.parent
        }
        let path = segments.joined(separator: " / ")
        return path.isEmpty ? nil : path
    }

    /// Rewrites one linking page's body so every span pointing at a deleted
    /// target becomes plain text, then persists the rewrite (new immutable
    /// version + rebuilt link rows) inside the caller's transaction. Returns
    /// `false` when the page was skipped (in the deletion set, missing, or
    /// nothing matched). Only the MATCHING spans change — unrelated links and
    /// protected code ranges stay byte-identical (AC.4) — and the page's
    /// `page_links` / `source_links` rows are rebuilt from the final body in
    /// the same transaction.
    private func rewritePageUnlinkingTargets(
        pageID: PageID,
        deletedPageIDs: [PageID],
        deletedSourceIDs: [SourceID],
        on db: Database
    ) throws -> Bool {
        // Never rewrite a page that is itself being deleted (AC.5).
        guard !deletedPageIDs.contains(pageID) else { return false }
        guard let row = try Row.fetchOne(db, sql: """
        SELECT title, body_markdown FROM pages WHERE id = ?;
        """, arguments: [pageID.rawValue]) else { return false }
        let title: String = row["title"]
        let body: String = row["body_markdown"]

        // Name-based links still resolve here because the target rows are
        // deleted LATER in this same transaction.
        guard let rewritten = try LinkUnlinker.unlink(
            in: body,
            unlinkPageIDs: Set(deletedPageIDs),
            unlinkSourceIDs: Set(deletedSourceIDs),
            resolvePageName: { try self.resolveTitleToIDLocked($0, in: db) },
            resolveSourceName: { try self.resolveSourceByNameLocked($0, in: db) }
        ) else { return false }

        try persistPageRewrite(pageID: pageID, title: title, body: rewritten, on: db)
        return true
    }

    /// Persists one rewritten page through the internal version-write helper —
    /// the same page-version + provenance + mirror + ref rules as `updatePage`
    /// (minus amend coalescing, so a batch rewrite is always a deterministic
    /// new version) — and rebuilds the page's link rows from the final body,
    /// all on the caller's database handle. Emits nothing; the outer
    /// `mutateBatch` owns the event batch.
    private func persistPageRewrite(
        pageID: PageID, title: String, body: String, on db: Database
    ) throws {
        let bodyData = Data(body.utf8)
        let hash = portableSHA256(bodyData)
            .map { String(format: "%02x", $0) }.joined()
        let now = Date()
        let slug = try uniqueSlug(from: title, id: pageID, on: db)
        let head = try Self.pageHeadVersionIDLocked(pageID: pageID, on: db)
        _ = try createPageVersionWithProvenance(on: db, request: .init(
            pageID: pageID, head: head, mergeParentID: nil, title: title, body: body,
            bodyData: bodyData, hash: hash,
            activityAgent: .pageAuthor(PageAuthor.agent("unlink").rawValue),
            activityKind: "edit", now: now, nowTS: now.timeIntervalSince1970,
            provenance: [],
            publication: .main(slug: slug, mirrorMutation: .append)))
        try replaceLinksLocked(
            from: pageID, parsedLinks: WikiLinkParser.parse(body), on: db)
    }

    /// Deletes every bookmark leaf whose (kind, target_id) matches the given
    /// page/source ids, renumbers each affected sibling group, and returns the
    /// removed node ids in deterministic (raw ULID) order.
    private func deleteBookmarksMatching(
        pageIDs: [PageID], sourceIDs: [SourceID], on db: Database
    ) throws -> [BookmarkID] {
        let pageStrings = pageIDs.map(\.rawValue)
        let sourceStrings = sourceIDs.map(\.rawValue)
        guard !pageStrings.isEmpty || !sourceStrings.isEmpty else { return [] }

        var conditions: [String] = []
        var values: [String] = []
        if !pageStrings.isEmpty {
            conditions.append("(kind = ? AND target_id IN (\(Self.placeholders(pageStrings.count))))")
            values.append(BookmarkNodeKind.pageRef.rawValue)
            values.append(contentsOf: pageStrings)
        }
        if !sourceStrings.isEmpty {
            conditions.append("(kind = ? AND target_id IN (\(Self.placeholders(sourceStrings.count))))")
            values.append(BookmarkNodeKind.sourceRef.rawValue)
            values.append(contentsOf: sourceStrings)
        }
        let rows = try Row.fetchAll(db, sql: """
        SELECT id, parent_id FROM bookmark_nodes
        WHERE \(conditions.joined(separator: " OR "))
        ORDER BY id ASC;
        """, arguments: StatementArguments(values))
        guard !rows.isEmpty else { return [] }

        var removedIDs: [String] = []
        var affectedParents: Set<String?> = []
        for row in rows {
            let id: String = row["id"]
            let parentID: String? = row["parent_id"]
            removedIDs.append(id)
            affectedParents.insert(parentID)
        }
        try db.execute(
            sql: "DELETE FROM bookmark_nodes WHERE id IN (\(Self.placeholders(removedIDs.count)));",
            arguments: StatementArguments(removedIDs))
        for parent in affectedParents {
            try Self.renumberBookmarkSiblings(parentID: parent, on: db)
        }
        return removedIDs.map(BookmarkID.init(rawValue:))
    }

    /// Makes one sibling group's positions contiguous (0, 1, 2, …), oldest
    /// first. Shared by `deleteBookmarkNode` and the protected deletion's
    /// batch cleanup.
    private static func renumberBookmarkSiblings(parentID: String?, on db: Database) throws {
        let parentColumn = parentID != nil ? "parent_id = ?" : "parent_id IS NULL"
        let sibRows = try Row.fetchAll(
            db,
            sql: "SELECT id FROM bookmark_nodes WHERE \(parentColumn) ORDER BY position ASC;",
            arguments: parentID.map { [$0] } ?? []
        )
        for (i, row) in sibRows.enumerated() {
            let childID: String = row["id"]
            try db.execute(
                sql: "UPDATE bookmark_nodes SET position = ? WHERE id = ?;",
                arguments: [i, childID]
            )
        }
    }

    /// Deletes one page row and its dependent graph rows (the FK sweep the
    /// legacy `deletePage` owned). Returns `false` when the page row is
    /// already gone (idempotent no-op).
    private func deletePageTargetRow(_ id: PageID, on db: Database) throws -> Bool {
        let exists = try Int.fetchOne(
            db, sql: "SELECT 1 FROM pages WHERE id = ?;",
            arguments: [id.rawValue]) ?? 0
        guard exists == 1 else { return false }
        // FK safety: page_links, attachments, source_links all have FKs
        // onto pages(id) WITHOUT ON DELETE CASCADE (unlike page_chunks).
        // Clear every dependent row first, then delete the page.
        try db.execute(sql: "DELETE FROM page_links WHERE from_page_id = ? OR to_page_id = ?;",
                       arguments: [id.rawValue, id.rawValue])
        try db.execute(sql: "DELETE FROM source_links WHERE from_page_id = ?;",
                       arguments: [id.rawValue])
        try db.execute(sql: "DELETE FROM attachments WHERE page_id = ?;",
                       arguments: [id.rawValue])
        try db.execute(sql: "DELETE FROM refs WHERE owner_id = ? AND kind = 'page-content';",
                       arguments: [id.rawValue])
        try db.execute(sql: "DELETE FROM pages WHERE id = ?;",
                       arguments: [id.rawValue])
        return true
    }

    /// Deletes one source row (its versions cascade; blobs and activities fall
    /// to lazy GC). Returns `false` when the source row is already gone
    /// (idempotent no-op). Provenance validation already ran for the whole
    /// batch before the first mutation.
    private func deleteSourceTargetRow(_ id: SourceID, on db: Database) throws -> Bool {
        let exists = try Int.fetchOne(
            db, sql: "SELECT 1 FROM sources WHERE id = ?;",
            arguments: [id.rawValue]) ?? 0
        guard exists == 1 else { return false }
        try db.execute(sql: "DELETE FROM sources WHERE id = ?;",
                       arguments: [id.rawValue])
        return true
    }

    /// The page-version provenance edges that prevent `sourceID` from being
    /// deleted (issue #219). Read-only wrapper over the private
    /// `provenanceDeletionBlockers` so the model + UI can show the restriction
    /// before attempting a delete that would throw.
    public func sourceProvenanceBlockers(sourceID: SourceID) throws -> [ProvenanceDeletionBlocker] {
        try dbWriter.read { db in
            try self.provenanceDeletionBlockers(sourceID: sourceID, on: db)?.values ?? []
        }
    }

    /// Finds the complete, deterministic provenance impact before source
    /// deletion. Raw ordering remains at this SQLite boundary.
    private func provenanceDeletionBlockers(
        sourceID: SourceID, on db: Database
    ) throws -> NonEmptyProvenanceDeletionBlockers? {
        guard try Self.tableExists("page_version_sources", in: db) else { return nil }
        let rows = try Row.fetchAll(
            db,
            sql: """
            SELECT DISTINCT pvs.source_id, pvs.page_version_id, pv.page_id
            FROM page_version_sources pvs
            JOIN page_versions pv ON pv.id = pvs.page_version_id
            WHERE pvs.source_id = ?
            ORDER BY pv.page_id COLLATE BINARY,
                     pvs.page_version_id COLLATE BINARY,
                     pvs.source_id COLLATE BINARY;
            """,
            arguments: [sourceID.rawValue]
        )
        let blockers = rows.map { row in
            ProvenanceDeletionBlocker(
                sourceID: SourceID(rawValue: row["source_id"]),
                pageVersionID: PageVersionID(rawValue: row["page_version_id"]),
                pageID: PageID(rawValue: row["page_id"])
            )
        }
        return NonEmptyProvenanceDeletionBlockers(blockers)
    }

    /// Column list shared by `sourceOrigin(sourceID:)` and
    /// `sourceOriginsBySource()` so the single and batched reads cannot
    /// drift. Positional — `originFrom(row:)` maps indices 0–8; the batched
    /// query appends the `sources.id` key at index 9. The trailing `runTitle`
    /// subquery is the same one `pageOrigin` uses (#745): it resolves the
    /// chat title for `chat:<id>` agents, NULL for other agent kinds.
    /// Raw 'chat:' prefix stripping — format owned by
    /// `PageAuthor.chat(_:).rawValue`. Do not change the SQL prefix without
    /// updating PageAuthor too (#797).
    static let sourceOriginCols = """
    sv.id,
    a.name, a.kind,
    act.kind, act.plan, act.external_ref,
    sv.external_identity, sv.fetched_at,
    (SELECT c.title FROM chats c WHERE c.id = substr(a.name, 6) AND a.name LIKE 'chat:%')
    """

    public func sourceOrigin(sourceID: SourceID) throws -> SourceOrigin? {
        try dbWriter.read { db in
            // 1. Prefer the active ref.
            if let row = try Row.fetchOne(
                db,
                sql: """
                SELECT \(Self.sourceOriginCols)
                FROM refs r
                JOIN source_versions sv ON sv.id = r.version_id
                LEFT JOIN activities act ON act.id = sv.activity_id
                LEFT JOIN agents a ON a.id = act.agent_id
                WHERE r.kind = 'source-content' AND r.owner_id = ?;
                """,
                arguments: [sourceID.rawValue]
            ) {
                return Self.originFrom(row: row)
            }
            // 2. Fall back to the default-active rule: MAX(id) version.
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT \(Self.sourceOriginCols)
                FROM source_versions sv
                LEFT JOIN activities act ON act.id = sv.activity_id
                LEFT JOIN agents a ON a.id = act.agent_id
                WHERE sv.source_id = ? ORDER BY sv.id DESC LIMIT 1;
                """,
                arguments: [sourceID.rawValue]
            ) else { return nil }
            return Self.originFrom(row: row)
        }
    }

    /// Batched `sourceOrigin(sourceID:)` for ALL sources in one query:
    /// `[SourceID: SourceOrigin]`. Same shared column list, the same
    /// refs-preferred (COALESCE MAX(id)) version resolution, and the same
    /// `originFrom(row:)` mapper as the single-source read, so the two
    /// cannot drift. The key column (`s.id`) is appended LAST (index 9) so
    /// `originFrom(row:)`'s positional indices stay aligned. READ seam — no
    /// mutate/emit. Enumeration must use THIS map, not per-source
    /// `sourceOrigin` calls (N+1).
    public func sourceOriginsBySource() throws -> [SourceID: SourceOrigin] {
        try dbWriter.read { db in
            let rows = try Row.fetchAll(db, sql: """
            SELECT \(Self.sourceOriginCols), s.id
            FROM sources s
            JOIN source_versions sv ON sv.source_id = s.id
                AND sv.id = (
                    SELECT COALESCE(
                        (SELECT r.version_id FROM refs r
                         WHERE r.kind = 'source-content' AND r.owner_id = s.id),
                        (SELECT MAX(sv2.id) FROM source_versions sv2
                         WHERE sv2.source_id = s.id)
                    )
                )
            LEFT JOIN activities act ON act.id = sv.activity_id
            LEFT JOIN agents a ON a.id = act.agent_id;
            """)
            var out: [SourceID: SourceOrigin] = [:]
            out.reserveCapacity(rows.count)
            for row in rows {
                let sourceID: String = row[9]
                out[SourceID(rawValue: sourceID)] = Self.originFrom(row: row)
            }
            return out
        }
    }

    public func sourceMatchingURLIdentity(_ identity: String) throws -> SourceSummary? {
        try dbWriter.read { db in
            let rows = try Row.fetchAll(db, sql: """
            SELECT s.id, s.filename, s.ext, s.mime_type, s.byte_size,
                   s.created_at, s.updated_at, s.version,
                   s.external_item_key, s.external_item_title, s.display_name, s.role,
                   a.plan, a.external_ref, sv.external_identity
            FROM sources s
            JOIN refs r ON r.kind = 'source-content' AND r.owner_id = s.id
            JOIN source_versions sv ON sv.id = r.version_id
            LEFT JOIN activities a ON a.id = sv.activity_id
            ORDER BY s.updated_at DESC;
            """)
            for row in rows {
                let candidates: [String?] = [
                    row["plan"], row["external_ref"], row["external_identity"],
                ]
                if candidates.contains(where: { URLFetchService.urlIdentity($0 ?? "") == identity }) {
                    return try Self.readSourceSummary(from: row)
                }
            }
            return nil
        }
    }

    /// The full edit history for a source — every `source_versions` row joined
    /// to its `activities` → `agents` (the source-side mirror of
    /// `pageEditHistory`). Ordered NEWEST-FIRST (the provenance panel renders
    /// newest at top). Read-only: routes through `dbWriter.read` so this is
    /// safe off-main. READ-ONLY → emits no `ResourceChangeEvent`.
    public func sourceEditHistory(sourceID: SourceID) throws -> [SourceOrigin] {
        try dbWriter.read { db in
            // Same `runTitle` subquery as `sourceOrigin` (#745).
            //
            // Raw 'chat:' prefix stripping — format owned by
            // `PageAuthor.chat(_:).rawValue`. Do not change the SQL prefix
            // without updating PageAuthor too (#797).
            let cols = """
            sv.id,
            a.name, a.kind,
            act.kind, act.plan, act.external_ref,
            sv.external_identity, sv.fetched_at,
            (SELECT c.title FROM chats c WHERE c.id = substr(a.name, 6) AND a.name LIKE 'chat:%')
            """
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT \(cols)
                FROM source_versions sv
                LEFT JOIN activities act ON act.id = sv.activity_id
                LEFT JOIN agents a ON a.id = act.agent_id
                WHERE sv.source_id = ?
                ORDER BY sv.id DESC;
                """,
                arguments: [sourceID.rawValue]
            )
            return rows.map { Self.originFrom(row: $0) }
        }
    }

    /// Decode an origin row. NULL activity/agent columns degrade gracefully.


    public func renameSource(id: SourceID, to newDisplayName: String) throws {
        let renamed: Bool = try mutate(event: { _ in
            self.localEvent(.source, id: id.rawValue, change: .updated)
        }) { db in
            // Display names must stay citable ([[source:name]]) — WikiNameRules.
            let newDisplayName = WikiNameRules.sanitized(newDisplayName)
            // Read the old name under the write lock's snapshot (cross-process TOCTOU).
            let old = try Self.getSourceSummary(id: id, on: db)
            let oldBase = old.displayName ?? old.filename
            guard oldBase != newDisplayName else { return false }
            try db.execute(sql: """
            UPDATE sources SET display_name = ?, updated_at = ?, version = version + 1 WHERE id = ?;
            """, arguments: [newDisplayName, Date().timeIntervalSince1970, id.rawValue])
            try Self.updateSourceEmbeddingHint(id, on: db)
            return true
        }
        // No-op rename: skip the re-embed/FTS work (mirrors the original's
        // `guard renamed else { return }`).
        guard renamed else { return }
        // Post-commit: re-embed + refresh FTS for the new title (best-effort),
        // using the current processed-markdown HEAD body so embedding reflects
        // both the new name and the content.
        if let headBody = DebugLog.trying("reindexSource", operation: { try processedMarkdownHead(sourceID: id)?.content ?? "" }) {
            upsertSourceSearchPostCommit(sourceID: id, body: headBody)
        }
        reembedSource(sourceID: id)
    }

    /// Post-commit FTS upsert for `source_search` (opens its own write so it
    /// must be called AFTER `mutate` returns, never inside).
    private func upsertSourceSearchPostCommit(sourceID: SourceID, body: String) {
        do {
            try dbWriter.write { db in
                self.upsertSourceSearch(sourceID: sourceID, body: body, on: db)
            }
        } catch {
            DebugLog.store("GRDBWikiStore.upsertSourceSearch[\(sourceID.rawValue)] post-commit failed: \(error)")
        }
    }

    /// Fetch one source summary by id on an open `db`. `db:`-taking so it is
    /// safe inside `mutate`. Mirrors `SQLiteWikiStore.getSource`.


    public func setSourceDisplayName(id: SourceID, displayName: String) throws {
        let titleChanged = try mutate(event: { _ in
            self.localEvent(.source, id: id.rawValue, change: .updated)
        }) { db in
            let previous = try Self.sourceEmbeddingTitle(id, on: db)
            try db.execute(sql: """
            UPDATE sources SET display_name = ?, updated_at = ?, version = version + 1
            WHERE id = ?;
            """, arguments: [displayName, Date().timeIntervalSince1970, id.rawValue])
            return try Self.recordSourceEmbeddingTitleChange(id, previous: previous, on: db)
        }
        if titleChanged { reembedSource(sourceID: id) }
    }

    /// Marks the source Ingested by stamping `ingested_at`. The FIRST
    /// completed ingest wins: the UPDATE only touches rows that are not yet
    /// stamped, so re-stamps — a host re-drain, or an agent following the
    /// chat prompt's `wikictl log append --source` ritual after the host
    /// already stamped (#1344) — are no-ops that never rewrite the timestamp.
    ///
    /// The unconditional `mutate()` emission is deliberate: a no-op UPDATE
    /// still emits one `sourceUpdated`, which is a harmless reload. A no-op
    /// means the row was already stamped, or the source row is gone (the
    /// CLI path validates existence first; the host path does not need to —
    /// there is nothing to stamp on a deleted row).
    public func markSourceIngested(id: SourceID) throws {
        try mutate(event: { _ in
            self.localEvent(.source, id: id.rawValue, change: .updated)
        }) { db in
            try db.execute(sql: """
            UPDATE sources SET ingested_at = ?, updated_at = ?
            WHERE id = ? AND ingested_at IS NULL;
            """, arguments: [Date().timeIntervalSince1970,
                            Date().timeIntervalSince1970, id.rawValue])
        }
    }

    public func markedSourceIDs() throws -> Set<String> {
        try dbWriter.read { db in
            let rows = try String.fetchAll(
                db,
                sql: "SELECT id FROM sources WHERE ingested_at IS NOT NULL;"
            )
            return Set(rows)
        }
    }

    // MARK: - WikiStore protocol: Processed markdown versions

    public func appendContentVersion(
        sourceID: SourceID, data: Data, mimeType: String? = nil,
        provenance: SourceProvenance? = nil
    ) throws -> SourceVersion {
        let hints = ContentTypeDetectionHints(
            declaredMIME: mimeType.map { .init($0, origin: .httpResponse) })
        return try appendContentVersion(
            sourceID: sourceID,
            data: data,
            detectionHints: hints,
            provenance: provenance)
    }

    public func appendContentVersion(
        sourceID: SourceID, data: Data,
        detectionHints: ContentTypeDetectionHints,
        provenance: SourceProvenance? = nil
    ) throws -> SourceVersion {
        let filename = try dbWriter.read { db in
            try String.fetchOne(db, sql: "SELECT filename FROM sources WHERE id = ?;", arguments: [sourceID.rawValue])
        }
        guard let filename else {
            throw WikiStoreError.unexpected("source not found: \(sourceID.rawValue)")
        }
        let ext = (filename as NSString).pathExtension.lowercased()
        let fallbackUTIMIME: String? = {
            #if canImport(UniformTypeIdentifiers)
            ext.isEmpty ? nil : UTType(filenameExtension: ext)?.preferredMIMEType
            #else
            nil
            #endif
        }()
        let effectiveHints = ContentTypeDetectionHints(
            declaredMIME: detectionHints.declaredMIME,
            filenameExtension: detectionHints.filenameExtension ?? (ext.isEmpty ? nil : ext),
            utiMIME: detectionHints.utiMIME ?? fallbackUTIMIME)
        let detection = ContentTypeDetector.detect(.init(data: data, hints: effectiveHints))
        let resolvedMime = detection.normalizedMIMEType
        Self.logContentTypeConflicts(detection, filename: filename)
        return try mutate(event: { _ in
            self.localEvent(.source, id: sourceID.rawValue, change: .updated)
        }) { db in
            guard data.count <= Self.ingestByteCap else {
                throw WikiStoreError.unexpected(
                    "source \(data.count) bytes exceeds cap \(Self.ingestByteCap)")
            }
            let contentHash = portableSHA256( data)
                .map { String(format: "%02x", $0) }.joined()
            let now = Date()
            let nowTS = now.timeIntervalSince1970

            // Resolve the current active version (for parent_id + generation).
            let parent = try self.activeContentVersion(sourceID: sourceID, on: db)
            let prevGeneration = try self.refGeneration(sourceID: sourceID, on: db)

            // 1. Blob (identical bytes = one row, ever).
            try db.execute(sql: """
            INSERT OR IGNORE INTO blobs (hash, byte_size, content) VALUES (?, ?, ?);
            """, arguments: [contentHash, Int64(data.count), data])

            // 2. Fetch/import activity + agent. Provenance-present seeds a real
            //    provider agent; otherwise the legacy-import fallback.
            let agentID: String
            let activityKind: String
            if let prov = provenance {
                agentID = try self.ensureAgent(
                    name: prov.agentName, kind: prov.agentKind,
                    version: prov.agentVersion, externalRef: nil, on: db)
                activityKind = prov.activityKind
            } else {
                agentID = try self.legacyImportAgentID(on: db)
                activityKind = "fetch"
            }
            let activityID = ULID.generate()
            try db.execute(sql: """
            INSERT INTO activities (id, kind, agent_id, plan, external_ref, started_at, ended_at)
            VALUES (?, ?, ?, ?, ?, ?, ?);
            """, arguments: [activityID, activityKind, agentID,
                            provenance?.plan, provenance?.externalRef, nowTS, nowTS])

            // 3. New version (parent = current active).
            let versionID = SourceVersionID(rawValue: ULID.generate())
            try db.execute(sql: """
            INSERT INTO source_versions (id, source_id, parent_id, blob_hash,
                                         mime_type, activity_id, external_identity, fetched_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?);
            """, arguments: [versionID.rawValue, sourceID.rawValue, parent?.id.rawValue,
                            contentHash, resolvedMime, activityID,
                            provenance?.externalIdentity, nowTS])

            // 4. UPSERT the active ref (generation + 1).
            let nextGeneration = (prevGeneration ?? 0) + 1
            try db.execute(sql: """
            INSERT INTO refs (kind, owner_id, version_id, generation, updated_at)
            VALUES ('source-content', ?, ?, ?, ?)
            ON CONFLICT(kind, owner_id) DO UPDATE SET
                version_id = excluded.version_id,
                generation = excluded.generation,
                updated_at = excluded.updated_at;
            """, arguments: [sourceID.rawValue, versionID.rawValue, Int64(nextGeneration), nowTS])

            // 5. Refresh the denormalized sources mirror (byte_size, content_hash,
            //    mime_type — keep addSource dedup consistent with the new blob).
            try db.execute(sql: """
            UPDATE sources SET byte_size = ?, content_hash = ?, mime_type = ?, updated_at = ?,
                                version = version + 1, ingested_at = NULL
            WHERE id = ?;
            """, arguments: [Int64(data.count), contentHash, resolvedMime, nowTS,
                            sourceID.rawValue])

            return SourceVersion(
                id: versionID, sourceID: sourceID, parentID: parent?.id,
                blobHash: contentHash,
                mimeType: resolvedMime,
                activityID: activityID,
                externalIdentity: provenance?.externalIdentity, fetchedAt: now
            )
        }
    }

    /// The `attachAcquiredBytes` implementation: one single-`mutate()`
    /// transaction — blob, hash-diff version, mirror refresh (real MIME, ext,
    /// byte size, validated display filename), the neutral external
    /// provenance columns, and the typed fetch lifecycle advance to
    /// `formatJobPending` with its exact fetch producer. Writing the marker
    /// in THIS transaction is what makes a crash after the blob lands
    /// recoverable: the queue startup scan can always find the stranded
    /// format job.
    public func attachAcquiredBytes(
        sourceID: SourceID,
        bytes: Data,
        mimeType: String,
        originalFilename: String?,
        externalItemKey: String?,
        externalItemTitle: String?,
        producer: ExtractionInstalledPackageProducer?
    ) throws -> SourceVersion {
        // A returned display filename is DATA, never a path. Validation
        // matches the wire contract (bounded, separator-free); it may become
        // `sources.filename` so the source row names the acquired file.
        let validatedFilename: String?
        if let originalFilename {
            try ExtractorFetchRequest.validateFilename(originalFilename)
            validatedFilename = originalFilename
        } else {
            validatedFilename = nil
        }
        // The declared MIME is authoritative data from the result frame; the
        // file extension derives from it. Detection stays out of this path:
        // the reviewed package reported the true content type.
        let ext = {
            #if canImport(UniformTypeIdentifiers)
            return UTType(mimeType: mimeType)?.preferredFilenameExtension?.lowercased()
            #else
            return nil
            #endif
        }() ?? ""
        let sanitizedDisplayName = externalItemTitle.map { WikiNameRules.sanitized($0) }
        let producerJSON: Data?
        if let producer {
            producerJSON = try JSONEncoder().encode(producer)
        } else {
            producerJSON = nil
        }
        let (version, titleChanged) = try mutate(event: { _ in
            self.localEvent(.source, id: sourceID.rawValue, change: .updated)
        }) { db in
            let previousTitle = try Self.sourceEmbeddingTitle(sourceID, on: db)
            guard bytes.count <= Self.ingestByteCap else {
                throw WikiStoreError.unexpected(
                    "source \(bytes.count) bytes exceeds cap \(Self.ingestByteCap)")
            }
            guard bytes.isEmpty == false else {
                // An empty acquisition can never become a source blob: it
                // would re-enter the fetch route and loop forever.
                throw WikiStoreError.unexpected(
                    "attachAcquiredBytes refuses empty bytes for \(sourceID.rawValue)")
            }
            let contentHash = portableSHA256( bytes)
                .map { String(format: "%02x", $0) }.joined()
            let now = Date()
            let nowTS = now.timeIntervalSince1970

            guard let existing = try Row.fetchOne(
                db,
                sql: "SELECT content_hash FROM sources WHERE id = ?;",
                arguments: [sourceID.rawValue]
            ) else {
                throw WikiStoreError.sourceNotFound(sourceID)
            }
            let previousHash: String? = existing["content_hash"]
            let bytesChanged = previousHash != contentHash

            // 1. Blob (identical bytes = one row, ever).
            try db.execute(sql: """
            INSERT OR IGNORE INTO blobs (hash, byte_size, content) VALUES (?, ?, ?);
            """, arguments: [contentHash, Int64(bytes.count), bytes])

            let parent = try self.activeContentVersion(sourceID: sourceID, on: db)
            let prevGeneration = try self.refGeneration(sourceID: sourceID, on: db)

            var versionID = parent?.id
            // 2. A new version row only when the bytes actually changed
            //    (hash-diff — the same gate addSource's dedup applies to a
            //    whole-source import). Provenance-only re-syncs reuse the
            //    current version.
            if bytesChanged {
                // Reuse the current version's activity: the download belongs
                // to the same fetch lineage the sync command recorded.
                let activityID: String? = parent?.activityID
                let newVersionID = SourceVersionID(rawValue: ULID.generate())
                try db.execute(sql: """
                INSERT INTO source_versions (id, source_id, parent_id, blob_hash,
                                             mime_type, activity_id, external_identity, fetched_at)
                VALUES (?, ?, ?, ?, ?, ?, NULL, ?);
                """, arguments: [newVersionID.rawValue, sourceID.rawValue, parent?.id.rawValue,
                                contentHash, mimeType, activityID, nowTS])
                // 3. UPSERT the active ref (generation + 1).
                let nextGeneration = (prevGeneration ?? 0) + 1
                try db.execute(sql: """
                INSERT INTO refs (kind, owner_id, version_id, generation, updated_at)
                VALUES ('source-content', ?, ?, ?, ?)
                ON CONFLICT(kind, owner_id) DO UPDATE SET
                    version_id = excluded.version_id,
                    generation = excluded.generation,
                    updated_at = excluded.updated_at;
                """, arguments: [sourceID.rawValue, newVersionID.rawValue,
                                Int64(nextGeneration), nowTS])
                versionID = newVersionID
            }

            // 4. Refresh the denormalized mirror: real MIME, ext from MIME,
            //    byte size, hash, the neutral external-provenance columns,
            //    the validated display filename (when the fetcher supplied
            //    one), and the format-job marker with its exact producer —
            //    all in this one transaction.
            try db.execute(sql: """
            UPDATE sources SET
                mime_type = ?,
                ext = ?,
                byte_size = ?,
                content_hash = ?,
                filename = COALESCE(?, filename),
                external_item_key = COALESCE(?, external_item_key),
                external_item_title = COALESCE(?, external_item_title),
                display_name = COALESCE(?, display_name),
                fetch_state = ?,
                fetch_producer = ?,
                updated_at = ?,
                version = version + 1
            WHERE id = ?;
            """, arguments: [mimeType, ext, Int64(bytes.count), contentHash,
                            validatedFilename,
                            externalItemKey, externalItemTitle, sanitizedDisplayName,
                            SourceFetchState.formatJobPending.rawValue,
                            producerJSON.map { String(decoding: $0, as: UTF8.self) },
                            nowTS, sourceID.rawValue])

            let titleChanged = try Self.recordSourceEmbeddingTitleChange(sourceID, previous: previousTitle, on: db)
            let version = SourceVersion(
                id: versionID ?? SourceVersionID(rawValue: ULID.generate()),
                sourceID: sourceID, parentID: parent?.id,
                blobHash: contentHash,
                mimeType: mimeType,
                activityID: parent?.activityID,
                externalIdentity: nil, fetchedAt: now
            )
            return (version, titleChanged)
        }
        if titleChanged { reembedSource(sourceID: sourceID) }
        return version
    }

    public func setAcquisitionProvenance(
        sourceID: SourceID,
        externalItemKey: String?,
        externalItemTitle: String?,
        displayName: String?
    ) throws {
        let sanitizedDisplayName = displayName.map { WikiNameRules.sanitized($0) }
        let titleChanged = try mutate(event: { _ in
            self.localEvent(.source, id: sourceID.rawValue, change: .updated)
        }) { db in
            let previousTitle = try Self.sourceEmbeddingTitle(sourceID, on: db)
            try db.execute(sql: """
            UPDATE sources SET
                external_item_key = COALESCE(?, external_item_key),
                external_item_title = COALESCE(?, external_item_title),
                display_name = COALESCE(?, display_name),
                updated_at = ?
            WHERE id = ?;
            """, arguments: [externalItemKey, externalItemTitle, sanitizedDisplayName,
                            Date().timeIntervalSince1970, sourceID.rawValue])
            return try Self.recordSourceEmbeddingTitleChange(sourceID, previous: previousTitle, on: db)
        }
        if titleChanged { reembedSource(sourceID: sourceID) }
    }

    /// Marks one fetch source `complete` — the acquisition pipeline is done
    /// (Markdown derived, or the follow-on format job has finished). Idempotent.
    public func markFetchComplete(sourceID: SourceID) throws {
        try mutate(event: { _ in
            self.localEvent(.source, id: sourceID.rawValue, change: .updated)
        }) { db in
            try db.execute(sql: """
            UPDATE sources SET fetch_state = ?, updated_at = ? WHERE id = ?;
            """, arguments: [SourceFetchState.complete.rawValue,
                            Date().timeIntervalSince1970, sourceID.rawValue])
        }
    }

    /// The recovery-scan variant: settles `formatJobPending` → `complete`
    /// ONLY while the source's active content version is still the one the
    /// completed format job was enqueued for. A concurrent re-fetch that
    /// commits a NEWER version (re-marking `formatJobPending` for itself) is
    /// never clobbered by a stale scan's settle — the method returns `false`
    /// without writing, leaving the newer marker for its own scan.
    @discardableResult
    public func markFetchComplete(
        sourceID: SourceID,
        expectedContentVersionID: SourceVersionID
    ) throws -> Bool {
        try mutate(event: { _ in
            self.localEvent(.source, id: sourceID.rawValue, change: .updated)
        }) { db in
            guard let active = try self.activeContentVersion(
                sourceID: sourceID, on: db),
                active.id == expectedContentVersionID else {
                return false
            }
            try db.execute(sql: """
            UPDATE sources SET fetch_state = ?, updated_at = ? WHERE id = ?;
            """, arguments: [SourceFetchState.complete.rawValue,
                            Date().timeIntervalSince1970, sourceID.rawValue])
            return true
        }
    }

    /// The typed fetch lifecycle state of one source. `nil` = never a fetch
    /// source.
    public func fetchState(sourceID: SourceID) throws -> SourceFetchState? {
        try dbWriter.read { db in
            let raw = try String.fetchOne(
                db,
                sql: "SELECT fetch_state FROM sources WHERE id = ?;",
                arguments: [sourceID.rawValue])
            return raw.flatMap(SourceFetchState.init(rawValue:))
        }
    }

    /// Every source still holding a `formatJobPending` marker — the recovery
    /// scan set. The queue startup path runs this per opened wiki and
    /// re-derives the deduped follow-on item (or settles the marker when the
    /// deduped item already completed).
    public func sourcesWithPendingFormatJobs() throws -> [SourceID] {
        try dbWriter.read { db in
            let rows = try Row.fetchAll(db, sql: """
            SELECT id FROM sources WHERE fetch_state = ? ORDER BY updated_at ASC;
            """, arguments: [SourceFetchState.formatJobPending.rawValue])
            return rows.map { SourceID(rawValue: $0["id"] ?? "") }
        }
    }


    public func processedMarkdownHead(sourceID: SourceID) throws -> SourceMarkdownVersion? {
        try dbWriter.read { db in
            // 1. Prefer the source-derived ref.
            if let row = try Row.fetchOne(
                db,
                sql: """
                SELECT \(Self.smvSelectColumns)
                FROM refs r
                JOIN source_markdown_versions smv ON smv.id = r.version_id
                \(Self.smvBlobJoin)
                WHERE r.kind = 'source-derived' AND r.owner_id = ?;
                """,
                arguments: [sourceID.rawValue]
            ) {
                return Self.readMarkdownVersion(from: row)
            }
            // 2. Fall back to MAX(id).
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT \(Self.smvSelectColumns)
                FROM source_markdown_versions smv
                \(Self.smvBlobJoin)
                WHERE smv.file_id = ? ORDER BY smv.id DESC LIMIT 1;
                """,
                arguments: [sourceID.rawValue]
            ) else { return nil }
            return Self.readMarkdownVersion(from: row)
        }
    }


    public func hasProcessedMarkdown(sourceID: SourceID) throws -> Bool {
        try dbWriter.read { db in
            let count = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM source_markdown_versions WHERE file_id = ?;",
                arguments: [sourceID.rawValue]
            ) ?? 0
            return count > 0
        }
    }

    public func dedupProcessedMarkdown(sourceID: SourceID, dryRun: Bool) throws -> ProcessedMarkdownDedupReport {
        if dryRun {
            return try dbWriter.read { db in
                try self.processedMarkdownDedupPlan(sourceID: sourceID, on: db)
            }
        }
        return try mutate(event: { (report: ProcessedMarkdownDedupReport) in
            guard report.collapsedCount > 0 else { return nil }
            return self.localEvent(.source, id: sourceID.rawValue, change: .updated)
        }) { db in
            let report = try self.processedMarkdownDedupPlan(sourceID: sourceID, on: db)
            guard report.collapsedCount > 0 else { return report }
            let head = try self.processedMarkdownHead(sourceID: sourceID, on: db)?.id
            if head != report.keptHeadVersionID {
                try self.upsertMarkdownDerivedRef(sourceID: sourceID, versionID: report.keptHeadVersionID,
                                                  now: Date().timeIntervalSince1970, on: db)
            }
            for run in report.runs {
                for dropped in run.droppedVersionIDs {
                    try db.execute(sql: "UPDATE source_markdown_versions SET parent_id = ? WHERE file_id = ? AND parent_id = ?;",
                                   arguments: [run.keptVersionID.rawValue, sourceID.rawValue, dropped.rawValue])
                    // Version-specific metadata and verifications cascade. Search and chunks
                    // are source-scoped and the active Markdown bytes have not changed.
                    try db.execute(sql: "DELETE FROM source_markdown_versions WHERE id = ?;",
                                   arguments: [dropped.rawValue])
                }
            }
            return report
        }
    }

    private func processedMarkdownDedupPlan(sourceID: SourceID, on db: Database) throws -> ProcessedMarkdownDedupReport {
        _ = try Self.getSourceSummary(id: sourceID, on: db)
        let versions = try Row.fetchAll(db, sql: """
            SELECT id, parent_id, origin, note, technique, blob_hash
            FROM source_markdown_versions WHERE file_id = ? ORDER BY id;
            """, arguments: [sourceID.rawValue]).map { row in
            let id: String = row["id"]
            let parent: String? = row["parent_id"]
            let origin: String = row["origin"]
            let note: String? = row["note"]
            let technique: String? = row["technique"]
            let hash: String? = row["blob_hash"]
            let seedHash = origin == SourceMarkdownOrigin.source.rawValue && note == nil && technique == nil ? hash : nil
            return (id: SourceMarkdownVersionID(rawValue: id), parent: parent.map(SourceMarkdownVersionID.init(rawValue:)), seedHash: seedHash)
        }
        guard let head = try processedMarkdownHead(sourceID: sourceID, on: db)?.id else {
            throw WikiStoreError.noProcessedMarkdown(sourceID)
        }
        let byID = Dictionary(uniqueKeysWithValues: versions.map { ($0.id, $0) })
        let children = Dictionary(grouping: versions.compactMap(\.parent), by: { $0 })
        var replacements: [SourceMarkdownVersionID: SourceMarkdownVersionID] = [:]
        for version in versions {
            guard let parent = version.parent, let hash = version.seedHash,
                  byID[parent]?.seedHash == hash, children[parent]?.count == 1 else { continue }
            replacements[version.id] = parent
        }
        var dropsByKeeper: [SourceMarkdownVersionID: [SourceMarkdownVersionID]] = [:]
        for version in versions where replacements[version.id] != nil {
            var keeper = version.id
            var visited: Set<SourceMarkdownVersionID> = [keeper]
            while let parent = replacements[keeper] {
                guard visited.insert(parent).inserted else {
                    throw WikiStoreError.unexpected("Cycle in processed Markdown history")
                }
                keeper = parent
            }
            dropsByKeeper[keeper, default: []].append(version.id)
        }
        let runs = versions.compactMap { version in
            dropsByKeeper[version.id].map {
                ProcessedMarkdownDedupReport.Run(keptVersionID: version.id, droppedVersionIDs: $0)
            }
        }
        let keptHead = runs.first { $0.droppedVersionIDs.contains(head) }?.keptVersionID ?? head
        return ProcessedMarkdownDedupReport(beforeVersionCount: versions.count,
                                            afterVersionCount: versions.count - replacements.count,
                                            collapsedCount: replacements.count,
                                            keptHeadVersionID: keptHead, runs: runs)
    }

    public func processedMarkdownHistory(sourceID: SourceID) throws -> [SourceMarkdownVersion] {
        try dbWriter.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT \(Self.smvSelectColumns)
                FROM source_markdown_versions smv
                \(Self.smvBlobJoin)
                WHERE smv.file_id = ? ORDER BY smv.id DESC;
                """,
                arguments: [sourceID.rawValue]
            )
            return rows.map { Self.readMarkdownVersion(from: $0) }
        }
    }


    public func processedMarkdownVersion(id: SourceMarkdownVersionID) throws -> SourceMarkdownVersion? {
        try dbWriter.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT \(Self.smvSelectColumns)
                FROM source_markdown_versions smv
                \(Self.smvBlobJoin)
                WHERE smv.id = ?;
                """,
                arguments: [id.rawValue]
            ) else { return nil }
            return Self.readMarkdownVersion(from: row)
        }
    }


    public func sourceDerivedChains() throws -> [SourceID: [SourceMarkdownVersionID]] {
        do {
            return try dbWriter.read { db in
                let rows = try Row.fetchAll(db, sql: """
                SELECT file_id, id FROM source_markdown_versions ORDER BY file_id ASC, id ASC;
                """)
                var chains: [SourceID: [SourceMarkdownVersionID]] = [:]
                for row in rows {
                    let sourceID: String = row["file_id"]
                    let smvID: String = row["id"]
                    chains[SourceID(rawValue: sourceID), default: []]
                        .append(SourceMarkdownVersionID(rawValue: smvID))
                }
                return chains
            }
        } catch {
            DebugLog.store("GRDBWikiStore.sourceDerivedChains failed: \(error)")
            return [:]
        }
    }


    public func embedDescriptors() throws -> [SourceID: SourceEmbedDescriptor] {
        do {
            return try dbWriter.read { db in
                let rows = try Row.fetchAll(db, sql: """
                SELECT s.id, sv.mime_type, sv.external_identity, a.name, act.plan
                FROM sources s
                JOIN source_versions sv ON sv.source_id = s.id
                    AND sv.id = (
                        SELECT COALESCE(
                            (SELECT r.version_id FROM refs r
                             WHERE r.kind = 'source-content' AND r.owner_id = s.id),
                            (SELECT MAX(sv2.id) FROM source_versions sv2
                             WHERE sv2.source_id = s.id)
                        )
                    )
                LEFT JOIN activities act ON act.id = sv.activity_id
                LEFT JOIN agents a ON a.id = act.agent_id
                WHERE sv.blob_hash IS NULL;
                """)
                var out: [SourceID: SourceEmbedDescriptor] = [:]
                for row in rows {
                    let idStr: String = row["id"]
                    let mime: String? = row["mime_type"]
                    let externalIdentity: String? = row["external_identity"]
                    let agentName: String? = row["name"]
                    let planURL: String? = row["plan"]
                    let id = SourceID(rawValue: idStr)
                    out[id] = SourceEmbedDescriptor(
                        id: id,
                        mimeType: mime,
                        externalIdentity: externalIdentity,
                        agentName: agentName,
                        planURL: planURL)
                }
                return out
            }
        } catch {
            DebugLog.store("GRDBWikiStore.embedDescriptors failed: \(error)")
            return [:]
        }
    }


    // MARK: - WikiStore protocol: Website snapshots

    public func ensureFetchActivity(provenance: SourceProvenance) throws -> String {
        try mutate(event: { _ in nil }) { db in
            let agentID = try self.ensureAgent(
                name: provenance.agentName, kind: provenance.agentKind,
                version: provenance.agentVersion, externalRef: nil, on: db)
            let activityID = ULID.generate()
            let nowTS = Date().timeIntervalSince1970
            try db.execute(sql: """
            INSERT INTO activities (id, kind, agent_id, plan, external_ref, started_at, ended_at)
            VALUES (?, ?, ?, ?, ?, ?, ?);
            """, arguments: [activityID, provenance.activityKind, agentID,
                            provenance.plan, provenance.externalRef, nowTS, nowTS])
            return activityID
        }
    }


    public func addSnapshotImage(
        filename: String,
        data: Data,
        detectionHints: ContentTypeDetectionHints,
        originalPath: String,
        sourceURL: URL,
        activityID: String,
        role: SourceRole
    ) throws -> SourceSummary {
        let detected = ContentTypeDetector.detect(.init(data: data, hints: detectionHints))
        return try addSnapshotImage(
            filename: filename,
            data: data,
            mimeType: detected.normalizedMIMEType,
            originalPath: originalPath,
            sourceURL: sourceURL,
            activityID: activityID,
            role: role)
    }

    public func addSnapshotImage(
        filename: String, data: Data, mimeType: String?,
        originalPath: String, sourceURL: URL,
        activityID: String, role: SourceRole
    ) throws -> SourceSummary {
        let ext = (filename as NSString).pathExtension.lowercased()
        let utiMIME: String? = {
            #if canImport(UniformTypeIdentifiers)
            ext.isEmpty ? nil : UTType(filenameExtension: ext)?.preferredMIMEType
            #else
            nil
            #endif
        }()
        let hints = ContentTypeDetectionHints(
            declaredMIME: mimeType.map { .init($0, origin: .httpResponse) },
            filenameExtension: ext.isEmpty ? nil : ext,
            utiMIME: utiMIME)
        let detection = ContentTypeDetector.detect(.init(data: data, hints: hints))
        let mime = detection.normalizedMIMEType
        Self.logContentTypeConflicts(detection, filename: filename)
        let displayName: String?
        if let resolved = DisplayNameResolver.resolve(
            filename: filename, data: data, mimeType: mime, externalItemTitle: nil) {
            displayName = WikiNameRules.sanitized(resolved)
        } else if !WikiNameRules.isLinkable(filename) {
            displayName = WikiNameRules.sanitized(filename)
        } else {
            displayName = nil
        }

        return try mutate(event: { source in
            self.localEvent(.source, id: source.id.rawValue, change: .created)
        }) { db in
            guard data.count <= Self.ingestByteCap else {
                throw WikiStoreError.unexpected(
                    "source \(data.count) bytes exceeds cap \(Self.ingestByteCap)")
            }
            let contentHash = portableSHA256( data)
                .map { String(format: "%02x", $0) }.joined()
            let id = SourceID(rawValue: ULID.generate())
            let now = Date()
            let nowTS = now.timeIntervalSince1970
            let sourceID = id.rawValue

            // 0. Fresh sources identity row (NO content_hash dedup).
            try db.execute(sql: """
            INSERT INTO sources
              (id, filename, ext, mime_type, byte_size, created_at, updated_at, version,
               external_item_key, external_item_title, display_name, content_hash, role)
            VALUES (?, ?, ?, ?, ?, ?, ?, 1, NULL, NULL, ?, ?, ?);
            """, arguments: [sourceID, filename, ext, mime, Int64(data.count),
                            nowTS, nowTS,
                            displayName, contentHash, role.rawValue])

            // 1. Blob (identical bytes = one row, ever).
            try db.execute(sql: """
            INSERT OR IGNORE INTO blobs (hash, byte_size, content) VALUES (?, ?, ?);
            """, arguments: [contentHash, Int64(data.count), data])

            // 2. v1 version bound to the shared activity + original_path +
            //    external_identity = the resolved source URL.
            let versionID = SourceVersionID(rawValue: ULID.generate())
            try db.execute(sql: """
            INSERT INTO source_versions (id, source_id, parent_id, blob_hash,
                                         mime_type, original_path, activity_id, external_identity, fetched_at)
            VALUES (?, ?, NULL, ?, ?, ?, ?, ?, ?);
            """, arguments: [versionID.rawValue, sourceID, contentHash, mime,
                            originalPath, activityID,
                            sourceURL.absoluteString, nowTS])

            // 3. Active ref (generation 1).
            try db.execute(sql: """
            INSERT INTO refs (kind, owner_id, version_id, generation, updated_at)
            VALUES ('source-content', ?, ?, 1, ?);
            """, arguments: [sourceID, versionID.rawValue, nowTS])

            // Name-only FTS entry. Best-effort; inline.
            self.upsertSourceSearch(sourceID: id, body: "", on: db)

            return SourceSummary(
                id: id, filename: filename, ext: ext, mimeType: mime,
                byteSize: data.count, createdAt: now, updatedAt: now, version: 1,
                externalItemKey: nil, externalItemTitle: nil,
                displayName: displayName, role: role
            )
        }
    }


    public func hasImageSiblings(sourceID: SourceID) throws -> Bool {
        try dbWriter.read { db in
            guard let active = try self.activeContentVersion(sourceID: sourceID, on: db),
                  let activityID = active.activityID else { return false }
            let count = try Int.fetchOne(
                db,
                sql: """
                SELECT COUNT(*) FROM source_versions
                WHERE activity_id = ? AND original_path IS NOT NULL;
                """,
                arguments: [activityID]
            ) ?? 0
            return count > 0
        }
    }


    public func siblingImageResolvers() throws -> [SourceID: [String: SourceID]] {
        try dbWriter.read { db in
            // Step 1: active version's activity_id per source (ref → else MAX(id)).
            let activeRows = try Row.fetchAll(db, sql: """
            SELECT s.id, (
                SELECT sv.activity_id FROM refs r
                JOIN source_versions sv ON sv.id = r.version_id
                WHERE r.kind = 'source-content' AND r.owner_id = s.id
            ) AS ref_activity,
            COALESCE((
                SELECT sv.activity_id FROM source_versions sv
                WHERE sv.source_id = s.id ORDER BY sv.id DESC LIMIT 1
            ), '') AS max_activity
            FROM sources s;
            """)
            var sourceActivity: [(SourceID, String)] = []
            for row in activeRows {
                let sid = SourceID(rawValue: row["id"])
                let refAct: String? = row["ref_activity"]
                let maxAct: String = row["max_activity"]
                if let refAct {
                    sourceActivity.append((sid, refAct))
                } else if !maxAct.isEmpty {
                    sourceActivity.append((sid, maxAct))
                }
            }

            // Step 2: collect all [activity_id → [(original_path, sourceID)]]
            // ordered by versionID ASC for first-wins.
            let siblingRows = try Row.fetchAll(db, sql: """
            SELECT sv.activity_id, sv.original_path, sv.source_id, sv.id
            FROM source_versions sv
            WHERE sv.original_path IS NOT NULL AND sv.activity_id IS NOT NULL
            ORDER BY sv.id ASC;
            """)
            var byActivity: [String: [(String, SourceID)]] = [:]
            for row in siblingRows {
                let activity: String = row["activity_id"]
                let path: String = row["original_path"]
                let sid = SourceID(rawValue: row["source_id"])
                byActivity[activity, default: []].append((path, sid))
            }

            // Step 3: fold — for each source, its activity's path→siblingID map
            // (first-wins per path, already ordered by id ASC).
            var result: [SourceID: [String: SourceID]] = [:]
            for (sid, activity) in sourceActivity {
                var map: [String: SourceID] = [:]
                for (path, siblingID) in byActivity[activity] ?? [] {
                    if map[path] == nil { map[path] = siblingID }
                }
                if !map.isEmpty { result[sid] = map }
            }
            return result
        }
    }


    public func processedMarkdownAgentNames(sourceID: SourceID) throws -> [SourceMarkdownVersionID: String] {
        try dbWriter.read { db in
            let rows = try Row.fetchAll(db, sql: """
            SELECT smv.id, a.name
            FROM source_markdown_versions smv
            LEFT JOIN activities act ON act.id = smv.activity_id
            LEFT JOIN agents a ON a.id = act.agent_id
            WHERE smv.file_id = ?;
            """, arguments: [sourceID.rawValue])
            var out: [SourceMarkdownVersionID: String] = [:]
            for row in rows {
                let smvID: String = row["id"]
                let name: String? = row["name"]
                if let name { out[SourceMarkdownVersionID(rawValue: smvID)] = name }
            }
            return out
        }
    }


    public func processedMarkdownAlternatives(sourceID: SourceID) throws -> [ExtractionAlternative] {
        try dbWriter.read { db in
            // Resolve the active HEAD id (default-active rule).
            let headID: SourceMarkdownVersionID?
            if let vid = try String.fetchOne(
                db,
                sql: "SELECT version_id FROM refs WHERE kind = 'source-derived' AND owner_id = ?;",
                arguments: [sourceID.rawValue]
            ) {
                headID = SourceMarkdownVersionID(rawValue: vid)
            } else {
                headID = try String.fetchOne(
                    db,
                    sql: "SELECT id FROM source_markdown_versions WHERE file_id = ? ORDER BY id DESC LIMIT 1;",
                    arguments: [sourceID.rawValue]
                ).map(SourceMarkdownVersionID.init(rawValue:))
            }

            let rows = try Row.fetchAll(db, sql: """
            SELECT \(Self.smvSelectColumns), a.name, a.version, act.plan AS plan
            FROM source_markdown_versions smv
            \(Self.smvBlobJoin)
            LEFT JOIN activities act ON act.id = smv.activity_id
            LEFT JOIN agents a ON a.id = act.agent_id
            WHERE smv.file_id = ? ORDER BY smv.id DESC;
            """, arguments: [sourceID.rawValue])

            return rows.map { row in
                let version = Self.readMarkdownVersion(from: row)
                // `a.name` / `a.version` are the only columns with those names in
                // this query (smvSelectColumns has no `name`/`version` col).
                let agentName: String = (row["name"] as String?) ?? "unknown"
                let modelVersion: String? = row["version"]
                let package: ExtractionInstalledPackageProducer?
                if let activityPlan: String? = row["plan"], let activityPlan {
                    do {
                        package = try ExtractionActivityPlanCodec.decode(activityPlan).producer.flatMap {
                            if case .installedPackage(let value) = $0 { return value }
                            return nil
                        }
                    } catch {
                        DebugLog.store(
                            "GRDBWikiStore.processedMarkdownAlternatives: invalid activity plan for markdown version \(version.id.rawValue): \(error)")
                        package = nil
                    }
                } else {
                    package = nil
                }
                return ExtractionAlternative(
                    version: version,
                    backendDisplayName: ExtractionAlternative.backendDisplayName(agentName: agentName),
                    agentName: agentName,
                    modelVersion: modelVersion,
                    package: package,
                    charCount: version.content.count,
                    isActive: headID.map { $0 == version.id } ?? false
                )
            }
        }
    }


    public func appendProcessedMarkdown(
        sourceID: SourceID, content: String,
        origin: SourceMarkdownOrigin, note: String?,
        technique: String? = nil
    ) throws -> SourceMarkdownVersion {
        if origin == .extraction || origin == .transcript {
            return try appendDerivedMarkdown(
                sourceID: sourceID, content: content, origin: origin,
                producer: Self.legacyProducer(technique: technique), providerID: nil,
                modelID: nil, toolVersion: nil, sourceVersionID: nil, note: note)
        }
        let version: SourceMarkdownVersion = try mutate(event: { _ in
            self.localEvent(.source, id: sourceID.rawValue, change: .updated)
        }) { db in
            let id = SourceMarkdownVersionID(rawValue: ULID.generate())
            let previousHead = try self.processedMarkdownHead(sourceID: sourceID, on: db)
            let parentID = previousHead?.id
            let now = Date()
            // CAS the body: hash → INSERT OR IGNORE blob.
            let blobHash = try self.storeMarkdownBlob(content, on: db)

            try db.execute(sql: """
            INSERT INTO source_markdown_versions
              (id, file_id, parent_id, origin, note, created_at,
               blob_hash, mime_type, technique)
            VALUES (?, ?, ?, ?, ?, ?, ?, 'text/markdown', ?);
            """, arguments: [id.rawValue, sourceID.rawValue, parentID?.rawValue,
                            origin.rawValue, note, now.timeIntervalSince1970,
                            blobHash, technique])
            try self.upsertMarkdownDerivedRef(
                sourceID: sourceID, versionID: id, now: now.timeIntervalSince1970, on: db)

            // FTS refresh inline (pure SQL) so keyword search finds the new content.
            self.upsertSourceSearch(sourceID: sourceID, body: content, on: db)
            try Self.recordSourceMarkdownEmbeddingChange(
                sourceID, previousHash: previousHead?.blobHash, newHash: blobHash, on: db)

            return SourceMarkdownVersion(
                id: id, sourceID: sourceID, parentID: parentID,
                content: content, origin: origin, note: note, createdAt: now,
                blobHash: blobHash, mimeType: MimeType.markdown, technique: technique
            )
        }
        reembedSource(sourceID: sourceID)
        return version
    }

    /// The CAS-protected `.user` rewrite seam (CLI `source edit-markdown`).
    /// Inside ONE `mutate` transaction: read the active head with the
    /// db-taking helper, compare it with `expectedHead`, and only on a match
    /// store the blob, insert one `.user` version whose parent is that head,
    /// update the active `source-derived` ref, and refresh inline FTS. On
    /// mismatch the throw happens BEFORE any write — no version, no ref, no
    /// FTS row, no event, no embedding work, no head diagnostic. Post-commit
    /// behavior mirrors `appendProcessedMarkdown`: exactly one source-update
    /// event (via `mutate`'s event seam) and one embedding schedule.
    public func appendUserProcessedMarkdown(
        sourceID: SourceID, content: String, expectedHead: SourceMarkdownVersionID
    ) throws -> SourceMarkdownVersion {
        let version: SourceMarkdownVersion = try mutate(event: { _ in
            self.localEvent(.source, id: sourceID.rawValue, change: .updated)
        }) { db in
            // CAS read with the db-taking helper (the public
            // `processedMarkdownHead` re-enters `dbWriter.read` — deadlock).
            guard let currentHead = try self.processedMarkdownHead(sourceID: sourceID, on: db) else {
                throw WikiStoreError.noProcessedMarkdown(sourceID)
            }
            guard currentHead.id == expectedHead else {
                throw SourceMarkdownConflictError(
                    sourceID: sourceID, expectedHead: expectedHead,
                    currentHead: currentHead.id)
            }
            let id = SourceMarkdownVersionID(rawValue: ULID.generate())
            let now = Date()
            // CAS the body: hash → INSERT OR IGNORE blob.
            let blobHash = try self.storeMarkdownBlob(content, on: db)

            try db.execute(sql: """
            INSERT INTO source_markdown_versions
              (id, file_id, parent_id, origin, note, created_at,
               blob_hash, mime_type, technique)
            VALUES (?, ?, ?, 'user', NULL, ?, ?, 'text/markdown', NULL);
            """, arguments: [id.rawValue, sourceID.rawValue, currentHead.id.rawValue,
                             now.timeIntervalSince1970, blobHash])
            try self.upsertMarkdownDerivedRef(
                sourceID: sourceID, versionID: id, now: now.timeIntervalSince1970, on: db)

            // FTS refresh inline (pure SQL) so keyword search finds the new content.
            self.upsertSourceSearch(sourceID: sourceID, body: content, on: db)
            try Self.recordSourceMarkdownEmbeddingChange(
                sourceID, previousHash: currentHead.blobHash, newHash: blobHash, on: db)

            return SourceMarkdownVersion(
                id: id, sourceID: sourceID, parentID: currentHead.id,
                content: content, origin: .user, note: nil, createdAt: now,
                blobHash: blobHash, mimeType: MimeType.markdown, technique: nil
            )
        }
        reembedSource(sourceID: sourceID)
        return version
    }

    /// Canonical append-only persistence for extraction and transcript output.
    /// All rows that describe one derived artifact commit together, followed by
    /// one source update event outside the transaction.
    public func appendDerivedMarkdown(
        sourceID: SourceID, content: String, origin: SourceMarkdownOrigin,
        producer: ExtractionProducer?, providerID: ProviderID? = nil, modelID: ModelID? = nil,
        toolVersion: String? = nil, sourceVersionID: SourceVersionID? = nil, note: String? = nil
    ) throws -> SourceMarkdownVersion {
        try appendDerivedMarkdownInternal(
            sourceID: sourceID, content: content, origin: origin,
            producer: producer, providerID: providerID, modelID: modelID,
            toolVersion: toolVersion, sourceVersionID: sourceVersionID, note: note,
            fetchCompletion: nil)
    }

    /// The fetcher markdown result's single-transaction write: the derived
    /// Markdown version, the neutral external provenance, and the
    /// `complete` fetch-state advance commit together, so a crash can never
    /// leave the source `pending` beside a finished product (which would
    /// make a controlled retry append a second Markdown version).
    public func appendFetchMarkdown(
        sourceID: SourceID, content: String,
        package: ExtractionInstalledPackageProducer,
        externalItemKey: String?, externalItemTitle: String?,
        sourceVersionID: SourceVersionID
    ) throws -> SourceMarkdownVersion {
        try appendDerivedMarkdownInternal(
            sourceID: sourceID, content: content, origin: .extraction,
            producer: .installedPackage(package), providerID: nil, modelID: nil,
            toolVersion: nil, sourceVersionID: sourceVersionID, note: nil,
            fetchCompletion: (externalItemKey, externalItemTitle))
    }

    private func appendDerivedMarkdownInternal(
        sourceID: SourceID, content: String, origin: SourceMarkdownOrigin,
        producer: ExtractionProducer?, providerID: ProviderID?, modelID: ModelID?,
        toolVersion: String?, sourceVersionID: SourceVersionID?, note: String?,
        fetchCompletion: (externalItemKey: String?, externalItemTitle: String?)?
    ) throws -> SourceMarkdownVersion {
        try Self.validateDerivedMarkdownRequest(
            origin: origin, producer: producer, providerID: providerID, modelID: modelID,
            toolVersion: toolVersion)
        let plan = ExtractionActivityPlan(
            producer: producer, origin: origin, providerID: providerID, modelID: modelID,
            toolVersion: toolVersion, sourceVersionID: sourceVersionID, note: note)
        let planJSON = try producer.map { _ in try ExtractionActivityPlanCodec.encode(plan) }

        let version: SourceMarkdownVersion = try mutate(event: { _ in
            self.localEvent(.source, id: sourceID.rawValue, change: .updated)
        }) { db in
            guard (try Int.fetchOne(
                db, sql: "SELECT 1 FROM sources WHERE id = ?;", arguments: [sourceID.rawValue]
            ) ?? 0) == 1 else {
                throw AppendDerivedMarkdownError.missingSource(sourceID)
            }
            if let sourceVersionID {
                let owningSourceID = try String.fetchOne(
                    db, sql: "SELECT source_id FROM source_versions WHERE id = ?;",
                    arguments: [sourceVersionID.rawValue])
                guard owningSourceID == sourceID.rawValue else {
                    throw AppendDerivedMarkdownError.foreignSourceVersion(sourceVersionID)
                }
            }

            let id = SourceMarkdownVersionID(rawValue: ULID.generate())
            let previousHead = try self.processedMarkdownHead(sourceID: sourceID, on: db)
            let parentID = previousHead?.id
            let now = Date()
            let nowTS = now.timeIntervalSince1970
            let activityID: String?
            if let producer, let planJSON {
                let agentID = try self.ensureExtractionAgent(
                    producer: producer, providerID: providerID, modelID: modelID,
                    toolVersion: toolVersion, on: db)
                let generatedActivityID = ULID.generate()
                try db.execute(sql: """
                INSERT INTO activities (id, kind, agent_id, plan, started_at, ended_at)
                VALUES (?, 'extract', ?, ?, ?, ?);
                """, arguments: [generatedActivityID, agentID, planJSON, nowTS, nowTS])
                activityID = generatedActivityID
            } else {
                activityID = nil
            }

            // Leave later effects unset until after the checkpoint. A thrown
            // hook therefore proves the savepoint restores all initial writes.
            try db.execute(sql: """
            INSERT INTO source_markdown_versions
              (id, file_id, parent_id, origin, note, created_at, activity_id, mime_type, technique)
            VALUES (?, ?, ?, ?, ?, ?, ?, 'text/markdown', ?);
            """, arguments: [
                id.rawValue, sourceID.rawValue, parentID?.rawValue, origin.rawValue, note,
                nowTS, activityID, Self.technique(for: producer),
            ])

            try self.appendDerivedMarkdownHooks.afterInitialWrites()

            let blobHash = try self.storeMarkdownBlob(content, on: db)
            try db.execute(sql: """
            UPDATE source_markdown_versions
            SET source_version_id = ?, blob_hash = ?
            WHERE id = ?;
            """, arguments: [sourceVersionID?.rawValue, blobHash, id.rawValue])
            try self.upsertMarkdownDerivedRef(sourceID: sourceID, versionID: id, now: nowTS, on: db)
            self.upsertSourceSearch(sourceID: sourceID, body: content, on: db)

            // Fetcher markdown results (fetchCompletion non-nil): the provenance
            // columns and the `complete` fetch-state advance ride the SAME
            // transaction as the derived version, so a crash can never leave
            // the source `pending` beside a finished product (which would make
            // a controlled retry append a second Markdown version).
            if let fetchCompletion {
                let sanitizedTitle = fetchCompletion.externalItemTitle
                    .map { WikiNameRules.sanitized($0) }
                try db.execute(sql: """
                UPDATE sources SET
                    external_item_key = COALESCE(?, external_item_key),
                    external_item_title = COALESCE(?, external_item_title),
                    display_name = COALESCE(?, display_name),
                    fetch_state = ?,
                    updated_at = ?
                WHERE id = ?;
                """, arguments: [
                    fetchCompletion.externalItemKey, fetchCompletion.externalItemTitle,
                    sanitizedTitle, SourceFetchState.complete.rawValue, nowTS,
                    sourceID.rawValue,
                ])
            }

            try Self.recordSourceMarkdownEmbeddingChange(
                sourceID, previousHash: previousHead?.blobHash, newHash: blobHash, on: db)
            return SourceMarkdownVersion(
                id: id, sourceID: sourceID, parentID: parentID, content: content,
                origin: origin, note: note, createdAt: now, activityID: activityID,
                sourceVersionID: sourceVersionID, blobHash: blobHash,
                mimeType: MimeType.markdown, technique: Self.technique(for: producer))
        }
        reembedSource(sourceID: sourceID)
        return version
    }

    /// Append one package-backed result with its exact revision and registration.
    /// The tagged activity plan is authoritative. Legacy normalized columns keep
    /// the package name and digest without presenting them as a model.
    ///
    /// The origin is derived by the caller's typed result mode: `.extraction`
    /// for PDF/HTML/DOCX package results, `.transcript` for package
    /// transcripts. A package transcript REQUIRES `sourceVersionID` — the
    /// source's immutable initial version — and the write fails before any
    /// row is written when it is missing (issue #251 lineage).
    public func appendInstalledPackageMarkdown(
        sourceID: SourceID, content: String,
        package: ExtractionInstalledPackageProducer,
        origin: SourceMarkdownOrigin = .extraction,
        toolVersion: String? = nil, sourceVersionID: SourceVersionID? = nil,
        note: String? = nil
    ) throws -> SourceMarkdownVersion {
        if origin == .transcript, sourceVersionID == nil {
            throw AppendDerivedMarkdownError.missingInitialSourceVersion(sourceID)
        }
        return try appendDerivedMarkdown(
            sourceID: sourceID, content: content, origin: origin,
            producer: .installedPackage(package), providerID: nil, modelID: nil,
            toolVersion: toolVersion, sourceVersionID: sourceVersionID, note: note)
    }

    /// Read-only preflight for CLI tools enqueueing on-device speech: does
    /// this wiki contain `sourceID`, and is it a YouTube video source (the
    /// explicit speech scope)? Opens a read-only connection; throws when the
    /// store cannot be read. Implemented here so the store boundary stays
    /// inside its owning file (see the Cordis boundary contract).
    public static func youtubeSpeechPreflight(
        readOnlyURL: URL, sourceID: SourceID
    ) throws -> Bool {
        let store = try GRDBWikiStore(readOnlyURL: readOnlyURL)
        defer { store.close() }
        let summaries = try store.listSources()
        guard summaries.contains(where: { $0.id == sourceID }) else {
            return false
        }
        let origin = try store.sourceOrigin(sourceID: sourceID)
        return origin?.provider == SourceProvider.youtube
    }

    /// Append one HOST-produced on-device speech transcript. The speech floor
    /// runs in the host process, so the producer is the typed host-speech
    /// identity (engine, locale, exact acquisition fetcher) — never
    /// `.installedPackage`, never an agent-cleanup claim. The transcript
    /// REQUIRES the source's immutable initial version (the same lineage
    /// rule as a package transcript) and lands as ONE `.transcript` version
    /// in one store transaction with its derived output reference.
    public func appendHostSpeechTranscript(
        sourceID: SourceID, content: String,
        producer: ExtractionHostSpeechProducer,
        sourceVersionID: SourceVersionID
    ) throws -> SourceMarkdownVersion {
        try appendDerivedMarkdown(
            sourceID: sourceID, content: content, origin: .transcript,
            producer: .hostSpeech(producer), providerID: nil, modelID: nil,
            toolVersion: nil, sourceVersionID: sourceVersionID, note: nil)
    }

    /// `db:`-taking HEAD read for use inside `mutate` (cannot call the public
    /// `processedMarkdownHead` — it re-enters `dbWriter.read` and deadlocks).


    public func revertProcessedMarkdown(sourceID: SourceID, to versionID: SourceMarkdownVersionID) throws -> SourceMarkdownVersion {
        let result: SourceMarkdownVersion = try mutate(event: { _ in
            self.localEvent(.source, id: sourceID.rawValue, change: .updated)
        }) { db in
            // Read the target row — must exist and belong to sourceID. Resolve
            // its body from the blob so the returned version carries real content.
            guard let targetRow = try Row.fetchOne(
                db,
                sql: """
                SELECT \(Self.smvSelectColumns)
                FROM source_markdown_versions smv
                \(Self.smvBlobJoin)
                WHERE smv.id = ? AND smv.file_id = ?;
                """,
                arguments: [versionID.rawValue, sourceID.rawValue]
            ) else {
                throw WikiStoreError.sourceMarkdownVersionNotFound(versionID)
            }
            let targetVersion = Self.readMarkdownVersion(from: targetRow)
            guard let targetBlobHash = targetVersion.blobHash else {
                // A target without a blob_hash is unmigrated/legacy — fall back to
                // the append-copy path (rare; only pre-v21 rows that escaped backfill).
                // Cannot call public appendProcessedMarkdown here (reentrant), so
                // inline the append + return; the caller's post-commit embed still runs.
                let version = try self.appendProcessedMarkdownInline(
                    sourceID: sourceID, content: targetVersion.content,
                    origin: .revert, note: "revert to \(versionID.rawValue)",
                    technique: nil, parentID: try self.processedMarkdownHead(sourceID: sourceID, on: db)?.id,
                    db: db)
                try self.upsertMarkdownDerivedRef(
                    sourceID: sourceID, versionID: version.id, now: version.createdAt.timeIntervalSince1970, on: db)
                try Self.updateSourceEmbeddingHint(sourceID, on: db)
                return version
            }

            // Append a new row reusing the target's blob_hash (INSERT OR IGNORE on
            // the existing hash is a no-op — zero new blob bytes), then repoint.
            let id = SourceMarkdownVersionID(rawValue: ULID.generate())
            let parentID = try self.processedMarkdownHead(sourceID: sourceID, on: db)?.id
            let now = Date()
            let nowTS = now.timeIntervalSince1970
            let revertNote = "revert to \(versionID.rawValue)"
            try db.execute(sql: """
            INSERT INTO source_markdown_versions
              (id, file_id, parent_id, origin, note, created_at,
               activity_id, source_version_id, blob_hash, mime_type)
            VALUES (?, ?, ?, 'revert', ?, ?, ?, ?, ?, ?);
            """, arguments: [id.rawValue, sourceID.rawValue, parentID?.rawValue,
                            revertNote, nowTS,
                            targetVersion.activityID, targetVersion.sourceVersionID?.rawValue,
                            targetBlobHash, targetVersion.mimeType])
            try self.upsertMarkdownDerivedRef(sourceID: sourceID, versionID: id, now: nowTS, on: db)

            // FTS refresh inline (pure SQL).
            self.upsertSourceSearch(sourceID: sourceID, body: targetVersion.content, on: db)
            try Self.updateSourceEmbeddingHint(sourceID, on: db)

            return SourceMarkdownVersion(
                id: id, sourceID: sourceID, parentID: parentID,
                content: targetVersion.content, origin: .revert,
                note: revertNote, createdAt: now,
                activityID: targetVersion.activityID,
                sourceVersionID: targetVersion.sourceVersionID,
                blobHash: targetBlobHash, mimeType: targetVersion.mimeType
            )
        }
        reembedSource(sourceID: sourceID)
        return result
    }

    /// Inline append for the revert fallback (target had no blob_hash). `db:`-
    /// taking; emits FTS inline. The caller's post-commit re-embed runs on
    /// `result.content`.


    public func recordMarkdownExtraction(
        sourceID: SourceID, content: String, backend: ExtractionBackend,
        sourceVersionID: SourceVersionID? = nil, note: String? = nil, modelVersion: String? = nil
    ) throws -> SourceMarkdownVersion {
        let producer = Self.producer(for: backend)
        let modelID: ModelID?
        let toolVersion: String?
        switch producer {
        case .backend:
            modelID = modelVersion.map(ModelID.init(rawValue:))
            toolVersion = nil
        case .tool, .legacy, .installedPackage, .hostSpeech:
            modelID = nil
            toolVersion = modelVersion
        }
        let providerID = Self.defaultProviderID(for: backend)
        let resolvedSourceVersionID: SourceVersionID?
        if let sourceVersionID {
            resolvedSourceVersionID = sourceVersionID
        } else {
            resolvedSourceVersionID = try activeContentVersion(sourceID: sourceID)?.id
        }
        return try appendDerivedMarkdown(
            sourceID: sourceID, content: content, origin: .extraction, producer: producer,
            providerID: providerID, modelID: modelID, toolVersion: toolVersion,
            sourceVersionID: resolvedSourceVersionID, note: note)
    }


    public func setActiveMarkdown(sourceID: SourceID, to versionID: SourceMarkdownVersionID) throws {
        try mutate(event: { _ in
            self.localEvent(.source, id: sourceID.rawValue, change: .updated)
        }) { db in
            // Validate the target belongs to this source.
            let exists = try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM source_markdown_versions WHERE id = ? AND file_id = ?;",
                arguments: [versionID.rawValue, sourceID.rawValue]
            ) ?? 0
            guard exists == 1 else {
                throw WikiStoreError.sourceMarkdownVersionNotFound(versionID)
            }
            try self.upsertMarkdownDerivedRef(
                sourceID: sourceID, versionID: versionID,
                now: Date().timeIntervalSince1970, on: db)
            try Self.updateSourceEmbeddingHint(sourceID, on: db)
        }
        // Post-commit: refresh the search indexes for the newly-active body.
        if let head = DebugLog.trying("setActiveMarkdown", operation: { try processedMarkdownHead(sourceID: sourceID) }) {
            upsertSourceSearchPostCommit(sourceID: sourceID, body: head.content)
        }
        reembedSource(sourceID: sourceID)
    }


    // MARK: - WikiStore protocol: Page versions + workspaces

    public func appendPageVersion(
        pageID: PageID, title: String, body: String,
        expectedHeadVersionID: PageVersionID?,
        lastEditedBy: String? = nil,
        provenance: [PageVersionSourceInput] = []
    ) throws -> PageVersionID {
        let result = try mutate(event: { result in
            result.didWrite ? self.localEvent(.page, id: pageID.rawValue, change: .updated) : nil
        }) { db in
            try self.appendPageVersionLocked(
                pageID: pageID, title: title, body: body,
                expectedHeadVersionID: expectedHeadVersionID,
                lastEditedBy: lastEditedBy, provenance: provenance, on: db)
        }
        return result.versionID
    }

    /// The db-handle core of `appendPageVersion` — CAS check, amend
    /// (autosave-coalescing) check, and the six-step version append.
    /// NOT a `mutate(event:)` wrapper — no transaction of its own, no event.
    /// `appendPageVersion` (public CAS append) and the composed
    /// `upsertPage(id:title:rawBody:expectation:author:provenance:)` wrap
    /// their own `mutate` around this so each emits exactly one event
    /// (Approach-A composition — see the `mutate()` seam doc above).
    private func appendPageVersionLocked(
        pageID: PageID, title: String, body: String,
        expectedHeadVersionID: PageVersionID?,
        lastEditedBy: String?, provenance: [PageVersionSourceInput],
        on db: Database
    ) throws -> PageVersionProvenanceResult {
        let title = WikiNameRules.sanitized(title)
        let slug = try self.uniqueSlug(from: title, id: pageID, on: db)
        let bodyData = Data(body.utf8)
        let hash = portableSHA256( bodyData)
            .map { String(format: "%02x", $0) }.joined()
        let now = Date()
        let nowTS = now.timeIntervalSince1970
        let normalizedProvenance = try self.normalizedPageVersionProvenance(provenance, on: db)

        // 1. CAS check: resolve current head (ref → version_id, or MAX(id)).
        let head = try Self.pageHeadVersionIDLocked(pageID: pageID, on: db)
        if let expected = expectedHeadVersionID, expected != head {
            throw PageConflictError(
                pageID: pageID, expectedVersionID: expected, actualVersionID: head)
        }

        // An identical same-author write must not enter autosave amendment:
        // that path updates the mirror and ref even when the content is unchanged.
        if let head,
           let row = try Row.fetchOne(db, sql: """
               SELECT pv.blob_hash, pv.title, p.last_edited_by, p.body_markdown
               FROM page_versions pv JOIN pages p ON p.id = pv.page_id
               WHERE pv.id = ?;
               """, arguments: [head.rawValue]) {
            let headHash: String = row["blob_hash"]
            let headTitle: String = row["title"]
            let actor: String? = row["last_edited_by"]
            let mirrorBody: String = row["body_markdown"]
            if headHash == hash, headTitle == title, actor == lastEditedBy,
               mirrorBody == body,
               try self.pageVersionSourceInputs(versionID: head, on: db) == normalizedProvenance {
                return PageVersionProvenanceResult(versionID: head, didWrite: false)
            }
        }

        // 1b. Amend check (autosave coalescing). Same-actor saves within a
        //     short coalescing window amend the head version in place.
        if let amendVersionID = try self.tryAmendPageVersion(
            db: db, pageID: pageID, head: head, title: title, slug: slug,
            body: body, bodyData: bodyData, hash: hash,
            lastEditedBy: lastEditedBy, provenance: normalizedProvenance, now: now, nowTS: nowTS)
        {
            return PageVersionProvenanceResult(versionID: amendVersionID, didWrite: true)
        }

        // 2–6. Append the new version row (blob + activity + version +
        //      mirror + ref) via the shared non-emitting helper.
        return try self.createPageVersionWithProvenance(on: db, request: .init(
            pageID: pageID, head: head, mergeParentID: nil, title: title, body: body,
            bodyData: bodyData, hash: hash, activityAgent: .pageAuthor(lastEditedBy),
            activityKind: "edit", now: now, nowTS: nowTS,
            provenance: normalizedProvenance,
            publication: .main(slug: slug, mirrorMutation: .append)))
    }

    /// Shared version-append logic for `appendPageVersion` (CAS path) and
    /// `updatePage` (CAS-off path). Performs the six-step write:
    /// (1) skip the no-op case when the new body's hash matches the head blob
    ///     (avoids bloat from `wikictl` re-writes that touched nothing), but
    ///     ONLY when both titles also match — a pure title rename still
    ///     appends (the mirror needs the new slug);
    /// (2) `INSERT OR IGNORE` the new blob (CAS — identical bodies dedup);
    /// (3) get-or-create the activity's `agents` row via `ensurePageAuthorAgent`
    ///     so the author chain points at the REAL `chat:<id>` / `agent:<kind>`
    ///     / `user` / model-id (the structured #page-provenance upgrade —
    ///     previously the shared `legacy-import` agent for every page edit);
    /// (4) insert an `activities` row of kind `'edit'`;
    /// (5) insert a `page_versions` row (parent = `head`);
    /// (6) update the `pages` denormalized mirror + UPSERT the `page-content`
    ///     ref's `version_id` (bumping `generation`).
    ///
    /// NOT a `mutate(event:)` wrapper — does NOT emit. Each public caller
    /// (`appendPageVersion`, `updatePage`) wraps its own `mutate` body around
    /// this and emits `.page .updated` ONCE there (the Approach-A composition
    /// pattern — `mutate`'s doc at the top of this file warns `dbWriter.write`
    /// is NOT reentrant; a public mutator that re-calls `mutate` deadlocks).
    /// `updatePage` MUST NOT call public `appendPageVersion` (would double-emit
    /// AND re-enter); both call THIS instead.
    private enum PageVersionMirrorMutation {
        /// The page row was inserted with its initial mirror generation. Creating
        /// the root immutable version must not make that initial state look like
        /// an additional edit.
        case seed
        /// A pre-existing page receives a new immutable version.
        case append
    }

    /// Selects the ref/mirror publication owned by a page-version write.
    /// Workspace history is deliberately separate from the main page mirror.
    private enum PageVersionPublication {
        case main(slug: String, mirrorMutation: PageVersionMirrorMutation)
        case workspaceWrite(workspaceID: WorkspaceID, initialBaseVersionID: PageVersionID?)
        case workspaceRefresh(workspaceID: WorkspaceID, mainHead: PageVersionID?)
        case workspaceResolve(workspaceID: WorkspaceID, mainHead: PageVersionID?)
    }

    private enum PageVersionActivityAgent {
        case pageAuthor(String?)
        /// The activity already has a durable agent identity. Main-mirror
        /// publication also receives the existing page author to preserve the
        /// visible author field without reinterpreting an agent ID as one.
        case existingAgentID(String, mirrorAuthor: String? = nil)
    }

    private struct PageVersionProvenanceRequest {
        let pageID: PageID
        let head: PageVersionID?
        let mergeParentID: PageVersionID?
        let title: String
        let body: String
        let bodyData: Data
        let hash: String
        let activityAgent: PageVersionActivityAgent
        let activityKind: String
        let now: Date
        let nowTS: Double
        let provenance: [PageVersionSourceInput]
        let publication: PageVersionPublication
    }

    private struct PageVersionProvenanceResult {
        let versionID: PageVersionID
        let didWrite: Bool
    }

    /// Writes one complete page version inside the caller's transaction.
    /// It never opens a transaction or emits an event.
    private func createPageVersionWithProvenance(
        on db: Database, request: PageVersionProvenanceRequest
    ) throws -> PageVersionProvenanceResult {
        let pageID = request.pageID
        let head = request.head
        let title = request.title
        let body = request.body
        let bodyData = request.bodyData
        let hash = request.hash
        let nowTS = request.nowTS
        let provenance = try self.normalizedPageVersionProvenance(request.provenance, on: db)
        // No-op guard: identical body AND title = no real change. Skip the
        // version-append and the `pages` UPDATE (the ref's generation is
        // unchanged too). The mirror already reflects the head. `wikictl`'s
        // idempotent re-writes are the common case here — saves a row + a
        // `pages` UPDATE per no-op save. Returns the existing head's id so the
        // public caller's return value stays consistent with "the active
        // version after this save".
        if case .main = request.publication,
           let head,
           let headRow = try Row.fetchOne(db, sql: """
                SELECT pv.blob_hash, pv.title, p.last_edited_by
                FROM page_versions pv
                JOIN pages p ON p.id = pv.page_id
                WHERE pv.id = ?;
                """, arguments: [head.rawValue])
        {
            let headHash: String? = headRow["blob_hash"]
            let headTitle: String? = headRow["title"]
            let existingActor: String? = headRow["last_edited_by"]
            if headHash == hash && headTitle == title {
                let existingProvenance = try self.pageVersionSourceInputs(versionID: head, on: db)
                if existingProvenance == provenance {
                    // #763: If the author changed (e.g. a pre-v39 page with
                    // `legacy-import` being re-ingested by `agent:ingest`), DON'T
                    // short-circuit — fall through to create a new version +
                    // activity so the provenance reflects the new author. Same
                    // author → the no-op path is genuinely a no-op (bump
                    // `updated_at` only, no version chain pollution).
                    let lastEditedBy: String?
                    switch request.activityAgent {
                    case .pageAuthor(let author): lastEditedBy = author
                    case .existingAgentID(_, let mirrorAuthor): lastEditedBy = mirrorAuthor ?? existingActor
                    }
                    if existingActor == lastEditedBy || (existingActor == nil && lastEditedBy == nil) {
                        try db.execute(sql: """
                        UPDATE pages SET updated_at = ?, last_edited_by = ? WHERE id = ?;
                        """, arguments: [nowTS, lastEditedBy, pageID.rawValue])
                        return PageVersionProvenanceResult(versionID: head, didWrite: false)
                    }
                }
                // Author changed — fall through to append a new version with
                // the new author's activity. This is the fix for #763: a re-
                // ingestion of identical content by a different agent no
                // longer preserves the old `legacy-import` activity on the
                // page-content ref.
            }
        }

        // 2. Blob (identical body = one row, ever).
        try db.execute(sql: """
        INSERT OR IGNORE INTO blobs (hash, byte_size, content) VALUES (?, ?, ?);
        """, arguments: [hash, Int64(bodyData.count), bodyData])

        // 3. Real named agent (page provenance #page-provenance) + an
        //    'edit' activity. Degrades to legacy-import for nil/empty authors.
        let agentID: String
        let lastEditedBy: String?
        switch request.activityAgent {
        case .pageAuthor(let author):
            agentID = try self.ensurePageAuthorAgent(author, on: db)
            lastEditedBy = author
        case .existingAgentID(let existingAgentID, let mirrorAuthor):
            agentID = existingAgentID
            lastEditedBy = mirrorAuthor
        }
        let activityID = ULID.generate()
        try db.execute(sql: """
        INSERT INTO activities (id, kind, agent_id, started_at, ended_at)
        VALUES (?, ?, ?, ?, ?);
        """, arguments: [activityID, request.activityKind, agentID, nowTS, nowTS])

        // 4. New version (parent = current head, or NULL for a brand-new page
        //    with no prior versions — `head == nil` should not happen after v34
        //    migration but is defensive).
        let versionID = ULID.generate()
        try db.execute(sql: """
        INSERT INTO page_versions (id, page_id, parent_id, merge_parent_id, blob_hash, title, activity_id, saved_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?);
        """, arguments: [versionID, pageID.rawValue, head?.rawValue,
                            request.mergeParentID?.rawValue, hash, title, activityID, nowTS])

        for input in provenance {
            try db.execute(sql: """
            INSERT INTO page_version_sources (page_version_id, source_id, role)
            VALUES (?, ?, ?);
            """, arguments: [versionID, input.sourceID.rawValue, input.role.rawValue])
        }

        // 5. Publish the new immutable node to its owning ref/mirror.
        switch request.publication {
        case .main(let slug, let mirrorMutation):
            switch mirrorMutation {
            case .seed:
                try db.execute(sql: """
                UPDATE pages
                SET title = ?, slug = ?, body_markdown = ?,
                    updated_at = ?, last_edited_by = ?
                WHERE id = ?;
                """, arguments: [title, slug, body, nowTS, lastEditedBy, pageID.rawValue])
            case .append:
                try db.execute(sql: """
                UPDATE pages
                SET title = ?, slug = ?, body_markdown = ?,
                    updated_at = ?, version = version + 1, last_edited_by = ?
                WHERE id = ?;
                """, arguments: [title, slug, body, nowTS, lastEditedBy, pageID.rawValue])
            }
            guard db.changesCount > 0 else { throw WikiStoreError.notFound(pageID) }
            try db.execute(sql: """
            INSERT INTO refs (kind, owner_id, version_id, generation, updated_at)
            VALUES ('page-content', ?, ?, 1, ?)
            ON CONFLICT(kind, owner_id) DO UPDATE SET
                version_id = excluded.version_id,
                generation = generation + 1,
                updated_at = excluded.updated_at;
            """, arguments: [pageID.rawValue, versionID, nowTS])
        case .workspaceWrite(let workspaceID, let initialBaseVersionID):
            try db.execute(sql: """
            INSERT INTO workspace_refs (workspace_id, kind, owner_id, base_version_id, version_id, blob_hash, title, updated_at)
            VALUES (?, 'page-content', ?, ?, ?, NULL, NULL, ?)
            ON CONFLICT(workspace_id, kind, owner_id) DO UPDATE SET
                version_id = excluded.version_id,
                blob_hash = NULL,
                title = NULL,
                updated_at = excluded.updated_at;
            """, arguments: [workspaceID.rawValue, pageID.rawValue,
                                initialBaseVersionID?.rawValue, versionID, nowTS])
            try db.execute(sql: "UPDATE workspaces SET updated_at = ? WHERE id = ?;",
                           arguments: [nowTS, workspaceID.rawValue])
        case .workspaceRefresh(let workspaceID, let mainHead):
            try db.execute(sql: """
            UPDATE workspace_refs
            SET base_version_id = ?, version_id = ?, updated_at = ?
            WHERE workspace_id = ? AND kind = 'page-content' AND owner_id = ?;
            """, arguments: [mainHead?.rawValue, versionID, nowTS,
                                workspaceID.rawValue, pageID.rawValue])
        case .workspaceResolve(let workspaceID, let mainHead):
            try db.execute(sql: """
            UPDATE workspace_refs
            SET version_id = ?, base_version_id = ?, blob_hash = NULL, title = NULL, updated_at = ?
            WHERE workspace_id = ? AND kind = 'page-content' AND owner_id = ?;
            """, arguments: [versionID, mainHead?.rawValue, nowTS,
                                workspaceID.rawValue, pageID.rawValue])
        }

        return PageVersionProvenanceResult(
            versionID: PageVersionID(rawValue: versionID), didWrite: true)
    }

    /// The persistence boundary validates source existence and canonicalizes
    /// write order before any blob, activity, version, mirror, or ref mutation.
    private func normalizedPageVersionProvenance(
        _ inputs: [PageVersionSourceInput], on db: Database
    ) throws -> [PageVersionSourceInput] {
        var seen = Set<PageVersionSourceInput>()
        for input in inputs {
            guard seen.insert(input).inserted else {
                throw PageVersionProvenanceWriteError.duplicateInput(
                    sourceID: input.sourceID, role: input.role)
            }
        }

        let ordered = inputs.sorted {
            if $0.role.rawValue != $1.role.rawValue {
                return $0.role.rawValue < $1.role.rawValue
            }
            return $0.sourceID.rawValue < $1.sourceID.rawValue
        }
        for input in ordered {
            let exists = try Int.fetchOne(
                db, sql: "SELECT 1 FROM sources WHERE id = ?;",
                arguments: [input.sourceID.rawValue]) ?? 0
            guard exists == 1 else {
                throw PageVersionProvenanceWriteError.missingSource(input.sourceID)
            }
        }
        return ordered
    }

    private func pageVersionSourceInputs(
        versionID: PageVersionID, on db: Database
    ) throws -> [PageVersionSourceInput] {
        guard try Self.tableExists("page_version_sources", in: db) else { return [] }
        return try Row.fetchAll(
            db,
            sql: "SELECT source_id, role FROM page_version_sources WHERE page_version_id = ? ORDER BY role, source_id;",
            arguments: [versionID.rawValue]
        ).map { row in
            let rawRole: String = row["role"]
            guard let role = PageVersionSourceRole(rawValue: rawRole) else {
                throw MetadataStoreError.unknownPageVersionSourceRole(rawRole)
            }
            return PageVersionSourceInput(sourceID: SourceID(rawValue: row["source_id"]), role: role)
        }
    }

    private func replaceWorkspaceRefSources(
        workspaceID: WorkspaceID, pageID: PageID,
        provenance: [PageVersionSourceInput], on db: Database
    ) throws {
        try db.execute(
            sql: "DELETE FROM workspace_ref_sources WHERE workspace_id = ? AND kind = 'page-content' AND owner_id = ?;",
            arguments: [workspaceID.rawValue, pageID.rawValue]
        )
        for input in provenance {
            try db.execute(sql: """
            INSERT INTO workspace_ref_sources (workspace_id, kind, owner_id, source_id, role)
            VALUES (?, 'page-content', ?, ?, ?);
            """, arguments: [workspaceID.rawValue, pageID.rawValue, input.sourceID.rawValue, input.role.rawValue])
        }
    }

    private func workspaceRefSourceInputs(
        workspaceID: WorkspaceID, pageID: PageID, on db: Database
    ) throws -> [PageVersionSourceInput] {
        guard try Self.tableExists("workspace_ref_sources", in: db) else { return [] }
        return try Row.fetchAll(
            db,
            sql: """
            SELECT source_id, role FROM workspace_ref_sources
            WHERE workspace_id = ? AND kind = 'page-content' AND owner_id = ?
            ORDER BY role, source_id;
            """,
            arguments: [workspaceID.rawValue, pageID.rawValue]
        ).map { row in
            let rawRole: String = row["role"]
            guard let role = PageVersionSourceRole(rawValue: rawRole) else {
                throw MetadataStoreError.unknownPageVersionSourceRole(rawRole)
            }
            return PageVersionSourceInput(sourceID: SourceID(rawValue: row["source_id"]), role: role)
        }
    }

    private func unionPageVersionSourceInputs(
        _ versionIDs: [PageVersionID], on db: Database
    ) throws -> [PageVersionSourceInput] {
        var inputs = Set<PageVersionSourceInput>()
        for versionID in versionIDs {
            inputs.formUnion(try pageVersionSourceInputs(versionID: versionID, on: db))
        }
        return inputs.sorted {
            $0.role.rawValue == $1.role.rawValue
                ? $0.sourceID.rawValue < $1.sourceID.rawValue
                : $0.role.rawValue < $1.role.rawValue
        }
    }

    public func pageHeadVersionID(pageID: PageID) throws -> PageVersionID? {
        try dbWriter.read { db in
            try Self.quietPageHeadVersionID(pageID: pageID, on: db)
        }
    }

    /// The head resolution `pageHeadVersionID` and `pageWithHeadVersion`
    /// apply — explicit `page-content` ref, else MAX(id) — WITHOUT the
    /// anomalous-fallback warning `pageHeadVersionIDLocked` carries. Quiet
    /// on purpose: these are ordinary read paths (GetPage resolves a head
    /// on every read), and a page whose head falls back to MAX(id) is
    /// answered with data (the latest version), not logged as a store
    /// anomaly on every read. The CAS and head-sources callers keep the
    /// loud `pageHeadVersionIDLocked`.
    private static func quietPageHeadVersionID(pageID: PageID, on db: Database) throws -> PageVersionID? {
        // ref → version_id, or MAX(id) if no ref (default-active rule).
        if let vid = try String.fetchOne(
            db,
            sql: "SELECT version_id FROM refs WHERE kind = 'page-content' AND owner_id = ?;",
            arguments: [pageID.rawValue]
        ) {
            return PageVersionID(rawValue: vid)
        }
        return try String.fetchOne(
            db,
            sql: "SELECT MAX(id) FROM page_versions WHERE page_id = ?;",
            arguments: [pageID.rawValue]
        ).map(PageVersionID.init(rawValue:))
    }

    public func pageVersionSources(versionID: PageVersionID) throws -> [PageVersionSource] {
        try dbWriter.read { db in
            guard try Self.tableExists("page_version_sources", in: db) else { return [] }
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT pvs.page_version_id, pvs.source_id, pvs.role
                FROM page_version_sources pvs
                JOIN sources s ON s.id = pvs.source_id
                WHERE pvs.page_version_id = ?
                ORDER BY CASE pvs.role
                    WHEN 'primary' THEN 0
                    WHEN 'supporting' THEN 1
                    WHEN 'quoted' THEN 2
                    ELSE 3
                END,
                lower(COALESCE(NULLIF(s.display_name, ''), s.filename)),
                pvs.source_id;
                """,
                arguments: [versionID.rawValue]
            )
            return try rows.map { row in
                let rawRole: String = row["role"]
                guard let role = PageVersionSourceRole(rawValue: rawRole) else {
                    DebugLog.store("page_version_sources has unknown role: \(rawRole)")
                    throw MetadataStoreError.unknownPageVersionSourceRole(rawRole)
                }
                return PageVersionSource(
                    pageVersionID: PageVersionID(rawValue: row["page_version_id"]),
                    sourceID: SourceID(rawValue: row["source_id"]),
                    role: role
                )
            }
        }
    }

    public func pageHeadSources(pageID: PageID) throws -> [PageVersionSource] {
        try dbWriter.read { db in
            guard try Self.tableExists("page_version_sources", in: db) else { return [] }
            guard let versionID = try Self.pageHeadVersionIDLocked(pageID: pageID, on: db) else { return [] }
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT pvs.page_version_id, pvs.source_id, pvs.role
                FROM page_version_sources pvs
                JOIN sources s ON s.id = pvs.source_id
                WHERE pvs.page_version_id = ?
                ORDER BY CASE pvs.role
                    WHEN 'primary' THEN 0
                    WHEN 'supporting' THEN 1
                    WHEN 'quoted' THEN 2
                    ELSE 3
                END,
                lower(COALESCE(NULLIF(s.display_name, ''), s.filename)),
                pvs.source_id;
                """,
                arguments: [versionID.rawValue]
            )
            return try rows.map { row in
                let rawRole: String = row["role"]
                guard let role = PageVersionSourceRole(rawValue: rawRole) else {
                    DebugLog.store("page_version_sources has unknown role: \(rawRole)")
                    throw MetadataStoreError.unknownPageVersionSourceRole(rawRole)
                }
                return PageVersionSource(
                    pageVersionID: PageVersionID(rawValue: row["page_version_id"]),
                    sourceID: SourceID(rawValue: row["source_id"]),
                    role: role
                )
            }
        }
    }

    public func sourceReferencingPageVersions(sourceID: SourceID) throws -> [PageVersionID] {
        try dbWriter.read { db in
            guard try Self.tableExists("page_version_sources", in: db) else { return [] }
            return try String.fetchAll(
                db,
                sql: """
                SELECT page_version_id FROM page_version_sources
                WHERE source_id = ? ORDER BY page_version_id ASC;
                """,
                arguments: [sourceID.rawValue]
            ).map(PageVersionID.init(rawValue:))
        }
    }

    /// The distinct pages whose recorded page-version provenance cites any of
    /// `sourceIDs` (protocol docs above). The inverse walk of the same edges
    /// `provenanceDeletionBlockers` uses, projected onto pages: distinct
    /// `page_id`s joined to their live `pages` title (LEFT JOIN — a citation
    /// edge that outlived its page row degrades to `title: nil` instead of
    /// dropping the evidence). Ordering per protocol: live pages first
    /// (case-insensitive title, then page id), `nil`-title rows last — the
    /// honest degradation never outranks real pages. `tableExists` guard
    /// keeps pre-v48 stores (and in-memory fixtures created before the
    /// provenance tables) returning `[]` rather than throwing. Read-only →
    /// emits no `ResourceChangeEvent`.
    public func pagesCitingSources(sourceIDs: [SourceID], limit: Int) throws -> [CitedPage] {
        guard limit > 0 else { return [] }
        // Dedupe: payload inventories can carry duplicate IDs; the citation
        // edges are a set, and a duplicated argument must not distort LIMIT.
        let ids = Set(sourceIDs.map(\.rawValue)).sorted()
        guard !ids.isEmpty else { return [] }
        return try dbWriter.read { db in
            guard try Self.tableExists("page_version_sources", in: db) else { return [] }
            let placeholders = ids.map { _ in "?" }.joined(separator: ", ")
            var arguments = StatementArguments(ids)
            arguments += [limit]
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT DISTINCT pv.page_id AS page_id, p.title AS title
                FROM page_version_sources pvs
                JOIN page_versions pv ON pv.id = pvs.page_version_id
                LEFT JOIN pages p ON p.id = pv.page_id
                WHERE pvs.source_id IN (\(placeholders))
                ORDER BY (p.title IS NULL), p.title COLLATE NOCASE, pv.page_id ASC
                LIMIT ?;
                """,
                arguments: arguments)
            return rows.map { row in
                CitedPage(
                    pageID: PageID(rawValue: row["page_id"]),
                    title: row["title"] as String?)
            }
        }
    }

    public func pageVersionHistory(pageID: PageID) throws -> [PageVersionSummary] {
        try dbWriter.read { db in
            let rows = try Row.fetchAll(db, sql: """
            SELECT id, page_id, parent_id, merge_parent_id, blob_hash, title, activity_id, saved_at
            FROM page_versions
            WHERE page_id = ?
            ORDER BY id ASC;
            """, arguments: [pageID.rawValue])
            return rows.map { row in
                PageVersionSummary(
                    id: PageVersionID(rawValue: row["id"]),
                    pageID: PageID(rawValue: row["page_id"]),
                    parentID: (row["parent_id"] as String?).map(PageVersionID.init(rawValue:)),
                    mergeParentID: (row["merge_parent_id"] as String?).map(PageVersionID.init(rawValue:)),
                    blobHash: row["blob_hash"],
                    title: row["title"],
                    activityID: row["activity_id"],
                    savedAt: Date(timeIntervalSince1970: row["saved_at"])
                )
            }
        }
    }

    /// The origin provenance of a page's active (HEAD) version: joins
    /// `refs → page_versions → activities → agents` (the read mirror of the
    /// page-PROV graph substrate sources already use). Falls back to the
    /// default-active rule (`MAX(id)` version) when no `page-content` ref
    /// exists (should not happen after v34 migration, but defensive). Returns
    /// `nil` when the page has no version rows (unknown id).
    ///
    /// NULL activity/agent columns degrade gracefully:
    /// - no activity → `activityKind` falls back to `"import"`, `plan`/`externalRef` to `nil`;
    /// - no agent → `agentName` falls back to `"unknown"`, `agentKind` to `"software"`
    ///   (the kind of the shared `legacy-import` agent that pre-v39 rows point at).
    ///
    /// Read-only: routes through `dbWriter.read` for `WikiReadService` use.
    /// Its private stores use `GRDBWikiStore(readOnlyURL:)` without migrations.
    /// READ-ONLY → emits no `ResourceChangeEvent`.
    public func pageOrigin(pageID: PageID) throws -> PageOrigin? {
        try dbWriter.read { db in
            // The `runTitle` column (#745): for `chat:<id>` agents, LEFT JOIN the
            // `chats` table on the stripped chat ID to resolve the chat's display
            // title. `substr(a.name, 6)` strips the `chat:` prefix (5 chars + 1).
            // Non-chat agents (agent:*, user, legacy-import) produce NULL →
            // `runTitle` degrades to nil.
            //
            // Raw 'chat:' prefix stripping — format owned by
            // `PageAuthor.chat(_:).rawValue`. The prefix is sourced from
            // `ResourceKind.chat.linkPrefix`. Do not change the SQL prefix
            // without updating PageAuthor too (#797).
            let cols = """
            pv.id, pv.title, pv.blob_hash,
            a.name, a.kind,
            act.kind, act.plan, act.external_ref,
            (SELECT c.title FROM chats c WHERE c.id = substr(a.name, 6) AND a.name LIKE 'chat:%'),
            pv.saved_at
            """
            // 1. Prefer the active ref (matches pageHeadVersionIDLocked).
            if let row = try Row.fetchOne(
                db,
                sql: """
                SELECT \(cols)
                FROM refs r
                JOIN page_versions pv ON pv.id = r.version_id
                LEFT JOIN activities act ON act.id = pv.activity_id
                LEFT JOIN agents a ON a.id = act.agent_id
                WHERE r.kind = 'page-content' AND r.owner_id = ?;
                """,
                arguments: [pageID.rawValue]
            ) {
                return Self.pageOriginFrom(row: row)
            }
            // 2. Fall back to the default-active rule: MAX(id) version.
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT \(cols)
                FROM page_versions pv
                LEFT JOIN activities act ON act.id = pv.activity_id
                LEFT JOIN agents a ON a.id = act.agent_id
                WHERE pv.page_id = ? ORDER BY pv.id DESC LIMIT 1;
                """,
                arguments: [pageID.rawValue]
            ) else { return nil }
            return Self.pageOriginFrom(row: row)
        }
    }

    /// The full edit history for a page — every `page_versions` row joined to
    /// its `activities` → `agents` (extends `pageVersionHistory` with the
    /// PROV join). Ordered OLDEST-FIRST (matches `pageVersionHistory` so
    /// `entry.last` is the HEAD). An empty page (`createPage`'s empty root)
    /// is included as one entry (kind 'import'); a fresh-then-edited page
    /// therefore returns exactly 2 entries (the empty root + the first real
    /// edit) — unless the same author edited within the 5s amend-coalescing
    /// window, in which case the second save amends the root in place and no
    /// new version row is appended (autosave semantics — see
    /// `tryAmendPageVersion`). Read-only: emits nothing.
    public func pageEditHistory(pageID: PageID) throws -> [PageOrigin] {
        try dbWriter.read { db in
            // Same `runTitle` subquery as `pageOrigin` (#745) — resolves the chat
            // title for `chat:<id>` agents; NULL for other agent kinds.
            //
            // Raw 'chat:' prefix stripping — format owned by
            // `PageAuthor.chat(_:).rawValue`. Do not change the SQL prefix
            // without updating PageAuthor too (#797).
            let cols = """
            pv.id, pv.title, pv.blob_hash,
            a.name, a.kind,
            act.kind, act.plan, act.external_ref,
            (SELECT c.title FROM chats c WHERE c.id = substr(a.name, 6) AND a.name LIKE 'chat:%'),
            pv.saved_at
            """
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT \(cols)
                FROM page_versions pv
                LEFT JOIN activities act ON act.id = pv.activity_id
                LEFT JOIN agents a ON a.id = act.agent_id
                WHERE pv.page_id = ?
                ORDER BY pv.id DESC;
                """,
                arguments: [pageID.rawValue]
            )
            return rows.map { Self.pageOriginFrom(row: $0) }
        }
    }

    /// Decode a `PageOrigin` from a joined row. NULL activity/agent columns
    /// degrade gracefully (matches `originFrom(row:)` for sources).
    private static func pageOriginFrom(row: Row) -> PageOrigin {
        // Position 0..9 mirrors the SELECT column order in `pageOrigin`/
        // `pageEditHistory`. `pv.id`/`pv.title`/`pv.blob_hash`/`pv.saved_at`
        // are NOT NULL per the `page_versions` schema; the LEFT-joined
        // `agents` + `activities` columns can be NULL (a pre-v39 page whose
        // activity's agent was deleted, or a root version whose activity_id is
        // somehow null). `String?` decodes both cases; `?? default` degrades.
        // Position 8 is the `runTitle` subquery (#745) — NULL for non-chat
        // agents or when the chat has been deleted.
        let versionID = PageVersionID(rawValue: (row[0] as String?) ?? "")
        let title: String = (row[1] as String?) ?? ""
        let blobHash: String? = row[2]
        let agentName: String? = row[3]
        let agentKind: String? = row[4]
        let activityKind: String? = row[5]
        let plan: String? = row[6]
        let externalRef: String? = row[7]
        let runTitle: String? = row[8]
        let savedAt: Double = (row[9] as Double?) ?? 0
        return PageOrigin(
            versionID: versionID,
            title: title,
            blobHash: blobHash,
            agentName: PageAuthor(rawValue: agentName ?? "unknown"),
            agentKind: AgentKind(rawValue: agentKind),
            activityKind: ActivityKind(rawValue: activityKind),
            plan: plan,
            externalRef: externalRef,
            runTitle: runTitle,
            savedAt: Date(timeIntervalSince1970: savedAt)
        )
    }


    /// Read the full blob-decoded body of an arbitrary page version by its id.
    /// The read-side counterpart of `revertPage`'s internal join: the same
    /// `page_versions → blobs` query, but as a pure read with no mutation.
    /// Returns `nil` when no `page_versions` row matches `versionID`. The body
    /// is decoded as UTF-8 (page bodies are always written as UTF-8 by
    /// `appendPageVersion`); a decode failure degrades to an empty string
    /// rather than throwing (mirrors `revertPage`'s `?? ""` fallback).
    ///
    /// READ-ONLY: routes through `dbWriter.read` for `WikiReadService` use and
    /// emits no `ResourceChangeEvent`. Used by the Versions
    /// window to view/diff a historical version without restoring it.
    public func pageVersionBody(versionID: PageVersionID) throws -> String? {
        try dbWriter.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT b.content
                FROM page_versions pv
                JOIN blobs b ON b.hash = pv.blob_hash
                WHERE pv.id = ?;
                """,
                arguments: [versionID.rawValue]
            ) else { return nil }
            let bodyData: Data = row["content"]
            return String(data: bodyData, encoding: .utf8) ?? ""
        }
    }

    // MARK: - Exact-version OKF trust, lifecycle, and freshness (v52)

    private enum OKFTarget {
        case page(PageVersionID)
        case sourceMarkdown(SourceMarkdownVersionID)

        var versionID: String {
            switch self {
            case .page(let id): return id.rawValue
            case .sourceMarkdown(let id): return id.rawValue
            }
        }

        var metadataTable: String {
            switch self {
            case .page: return "page_okf_metadata"
            case .sourceMarkdown: return "source_markdown_okf_metadata"
            }
        }

        var metadataVersionColumn: String {
            switch self {
            case .page: return "page_version_id"
            case .sourceMarkdown: return "source_markdown_version_id"
            }
        }

        var verificationTable: String {
            switch self {
            case .page: return "page_okf_verifications"
            case .sourceMarkdown: return "source_markdown_okf_verifications"
            }
        }

        var verificationVersionColumn: String { metadataVersionColumn }
    }

    private struct OKFTargetContext {
        let ownerID: String
        let generatedAt: Date
    }

    public func pageOKFMetadata(
        versionID: PageVersionID, includeCorrected: Bool = false
    ) throws -> PageOKFTrustMetadata? {
        try dbWriter.read { db in
            let target = OKFTarget.page(versionID)
            guard let context = try self.okfTargetContext(target, on: db) else { return nil }
            return PageOKFTrustMetadata(
                pageID: PageID(rawValue: context.ownerID), versionID: versionID,
                metadata: try self.readOKFMetadata(target, includeCorrected: includeCorrected, on: db))
        }
    }

    public func sourceMarkdownOKFMetadata(
        versionID: SourceMarkdownVersionID, includeCorrected: Bool = false
    ) throws -> SourceMarkdownOKFTrustMetadata? {
        try dbWriter.read { db in
            let target = OKFTarget.sourceMarkdown(versionID)
            guard let context = try self.okfTargetContext(target, on: db) else { return nil }
            return SourceMarkdownOKFTrustMetadata(
                sourceID: SourceID(rawValue: context.ownerID), versionID: versionID,
                metadata: try self.readOKFMetadata(target, includeCorrected: includeCorrected, on: db))
        }
    }

    public func setPageOKFStatus(versionID: PageVersionID, status: OKFConceptStatus?) throws {
        let ownerID = try mutate(event: { self.localEvent(.page, id: $0, change: .updated) }) { db in
            try self.setOKFStatus(.page(versionID), status: status, on: db)
        }
        _ = ownerID
    }

    public func setSourceMarkdownOKFStatus(
        versionID: SourceMarkdownVersionID, status: OKFConceptStatus?
    ) throws {
        let ownerID = try mutate(event: { self.localEvent(.source, id: $0, change: .updated) }) { db in
            try self.setOKFStatus(.sourceMarkdown(versionID), status: status, on: db)
        }
        _ = ownerID
    }

    public func setPageOKFFreshness(
        versionID: PageVersionID, policy: OKFFreshnessPolicy?
    ) throws {
        _ = try mutate(event: { self.localEvent(.page, id: $0, change: .updated) }) { db in
            try self.setOKFFreshness(.page(versionID), policy: policy, on: db)
        }
    }

    public func setSourceMarkdownOKFFreshness(
        versionID: SourceMarkdownVersionID, policy: OKFFreshnessPolicy?
    ) throws {
        _ = try mutate(event: { self.localEvent(.source, id: $0, change: .updated) }) { db in
            try self.setOKFFreshness(.sourceMarkdown(versionID), policy: policy, on: db)
        }
    }

    @discardableResult
    public func recordPageOKFVerification(
        versionID: PageVersionID, verifier: OKFVerifierIdentity,
        verifiedAt: Date, basis: OKFVerificationBasis,
        freshnessPolicy: OKFFreshnessPolicy? = nil
    ) throws -> OKFVerificationID {
        try recordOKFVerification(
            .page(versionID), resourceKind: .page, verifier: verifier,
            verifiedAt: verifiedAt, basis: basis, freshnessPolicy: freshnessPolicy)
    }

    @discardableResult
    public func recordSourceMarkdownOKFVerification(
        versionID: SourceMarkdownVersionID, verifier: OKFVerifierIdentity,
        verifiedAt: Date, basis: OKFVerificationBasis,
        freshnessPolicy: OKFFreshnessPolicy? = nil
    ) throws -> OKFVerificationID {
        try recordOKFVerification(
            .sourceMarkdown(versionID), resourceKind: .source, verifier: verifier,
            verifiedAt: verifiedAt, basis: basis, freshnessPolicy: freshnessPolicy)
    }

    public func correctPageOKFVerification(
        versionID: PageVersionID, verificationID: OKFVerificationID,
        correctingVerifier: OKFVerifierIdentity, correctedAt: Date,
        reason: OKFVerificationCorrectionReason?
    ) throws {
        try correctOKFVerification(
            .page(versionID), resourceKind: .page, verificationID: verificationID,
            correctingVerifier: correctingVerifier, correctedAt: correctedAt, reason: reason)
    }

    public func correctSourceMarkdownOKFVerification(
        versionID: SourceMarkdownVersionID, verificationID: OKFVerificationID,
        correctingVerifier: OKFVerifierIdentity, correctedAt: Date,
        reason: OKFVerificationCorrectionReason?
    ) throws {
        try correctOKFVerification(
            .sourceMarkdown(versionID), resourceKind: .source, verificationID: verificationID,
            correctingVerifier: correctingVerifier, correctedAt: correctedAt, reason: reason)
    }

    private func okfTargetContext(_ target: OKFTarget, on db: Database) throws -> OKFTargetContext? {
        let row: Row?
        switch target {
        case .page:
            row = try Row.fetchOne(db, sql: "SELECT page_id AS owner_id, saved_at AS generated_at FROM page_versions WHERE id = ?;", arguments: [target.versionID])
        case .sourceMarkdown:
            row = try Row.fetchOne(db, sql: "SELECT file_id AS owner_id, created_at AS generated_at FROM source_markdown_versions WHERE id = ?;", arguments: [target.versionID])
        }
        guard let row else { return nil }
        return OKFTargetContext(
            ownerID: row["owner_id"],
            generatedAt: Date(timeIntervalSince1970: row["generated_at"]))
    }

    private static func okfJSON<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private static func decodeOKFJSON<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(type, from: Data(json.utf8))
        } catch let error as OKFMetadataError {
            throw error
        } catch {
            throw OKFMetadataError.corruptPersistedMetadata(error.localizedDescription)
        }
    }

    private func setOKFStatus(
        _ target: OKFTarget, status: OKFConceptStatus?, on db: Database
    ) throws -> String {
        guard let context = try okfTargetContext(target, on: db) else { throw OKFMetadataError.targetNotFound }
        let sql = """
        INSERT INTO \(target.metadataTable) (\(target.metadataVersionColumn), status, projection_revision, updated_at)
        VALUES (?, ?, 1, ?)
        ON CONFLICT(\(target.metadataVersionColumn)) DO UPDATE SET
            status = excluded.status,
            projection_revision = \(target.metadataTable).projection_revision + 1,
            updated_at = excluded.updated_at;
        """
        try db.execute(sql: sql, arguments: [target.versionID, status?.rawValue, Date().timeIntervalSince1970])
        return context.ownerID
    }

    private func resolveOKFFreshness(
        _ policy: OKFFreshnessPolicy, target: OKFTarget,
        newVerification: (id: OKFVerificationID, at: Date)? = nil,
        on db: Database
    ) throws -> Date {
        switch policy {
        case .fixed(let date): return date
        case .ttl(let seconds, let anchor):
            guard seconds > 0 else { throw OKFMetadataError.invalidFreshnessDuration }
            let base: Date
            switch anchor {
            case .generated:
                guard let context = try okfTargetContext(target, on: db) else { throw OKFMetadataError.targetNotFound }
                base = context.generatedAt
            case .verification(let verificationID):
                guard let timestamp = try Double.fetchOne(
                    db,
                    sql: "SELECT verified_at FROM \(target.verificationTable) WHERE id = ? AND \(target.verificationVersionColumn) = ? AND removed_at IS NULL;",
                    arguments: [verificationID.rawValue, target.versionID]
                ) else { throw OKFMetadataError.verificationTargetMismatch }
                base = Date(timeIntervalSince1970: timestamp)
            case .recordedVerification:
                guard let newVerification else {
                    throw OKFMetadataError.verificationNotFound
                }
                base = newVerification.at
            }
            return base.addingTimeInterval(TimeInterval(seconds))
        }
    }

    private func setOKFFreshness(
        _ target: OKFTarget, policy: OKFFreshnessPolicy?, on db: Database
    ) throws -> String {
        guard let context = try okfTargetContext(target, on: db) else { throw OKFMetadataError.targetNotFound }
        let deadline = try policy.map { try resolveOKFFreshness($0, target: target, on: db) }
        let policyJSON = try policy.map(Self.okfJSON)
        let sql = """
        INSERT INTO \(target.metadataTable) (\(target.metadataVersionColumn), stale_after, freshness_policy_json, projection_revision, updated_at)
        VALUES (?, ?, ?, 1, ?)
        ON CONFLICT(\(target.metadataVersionColumn)) DO UPDATE SET
            stale_after = excluded.stale_after,
            freshness_policy_json = excluded.freshness_policy_json,
            projection_revision = \(target.metadataTable).projection_revision + 1,
            updated_at = excluded.updated_at;
        """
        try db.execute(sql: sql, arguments: [target.versionID, deadline?.timeIntervalSince1970, policyJSON, Date().timeIntervalSince1970])
        return context.ownerID
    }

    private func readOKFMetadata(
        _ target: OKFTarget, includeCorrected: Bool, on db: Database
    ) throws -> OKFConceptMetadata {
        let metadataRow = try Row.fetchOne(
            db,
            sql: "SELECT status, stale_after, freshness_policy_json, projection_revision FROM \(target.metadataTable) WHERE \(target.metadataVersionColumn) = ?;",
            arguments: [target.versionID])
        let statusRaw: String? = metadataRow?["status"]
        let status: OKFConceptStatus?
        if let statusRaw {
            guard let decoded = OKFConceptStatus(rawValue: statusRaw) else {
                throw OKFMetadataError.corruptPersistedMetadata("invalid status \(statusRaw)")
            }
            status = decoded
        } else { status = nil }
        let staleAfterTimestamp: Double? = metadataRow?["stale_after"]
        let policyJSON: String? = metadataRow?["freshness_policy_json"]
        let policy = try policyJSON.map { try Self.decodeOKFJSON(OKFFreshnessPolicy.self, $0) }
        if (staleAfterTimestamp == nil) != (policy == nil) {
            throw OKFMetadataError.corruptPersistedMetadata("freshness policy and deadline must be stored together")
        }

        let correctedClause = includeCorrected ? "" : " AND v.removed_at IS NULL"
        let rows = try Row.fetchAll(db, sql: """
        SELECT v.id, v.basis_json, v.verified_at, v.removed_at, v.correction_reason_json,
               a.agent_id, g.name AS agent_name,
               v.removed_by_activity_id, correction_agent.name AS correction_agent_name
        FROM \(target.verificationTable) v
        JOIN activities a ON a.id = v.activity_id AND a.kind = 'verify'
        JOIN agents g ON g.id = a.agent_id
        LEFT JOIN activities correction_activity
          ON correction_activity.id = v.removed_by_activity_id
         AND correction_activity.kind = 'correct-verification'
        LEFT JOIN agents correction_agent ON correction_agent.id = correction_activity.agent_id
        WHERE v.\(target.verificationVersionColumn) = ?\(correctedClause)
        ORDER BY v.verified_at, v.id;
        """, arguments: [target.versionID])
        let events = try rows.map { row -> OKFVerificationEvent in
            let basis: OKFVerificationBasis = try Self.decodeOKFJSON(OKFVerificationBasis.self, row["basis_json"])
            try basis.validateVersion()
            let correctionJSON: String? = row["correction_reason_json"]
            let correction = try correctionJSON.map { try Self.decodeOKFJSON(OKFVerificationCorrectionReason.self, $0) }
            try correction?.validateVersion()
            let removedAt = (row["removed_at"] as Double?).map(Date.init(timeIntervalSince1970:))
            let correctionActivityRaw: String? = row["removed_by_activity_id"]
            let correctionAgentName: String? = row["correction_agent_name"]
            if removedAt != nil && (correctionActivityRaw == nil || correctionAgentName == nil) {
                throw OKFMetadataError.corruptPersistedMetadata(
                    "corrected verification is missing a valid correct-verification activity and agent")
            }
            do {
                return OKFVerificationEvent(
                    id: OKFVerificationID(rawValue: row["id"]),
                    by: try OKFVerifierIdentity(row["agent_name"]),
                    verifiedAt: Date(timeIntervalSince1970: row["verified_at"]),
                    basis: basis,
                    removedAt: removedAt,
                    correctionActivityID: correctionActivityRaw.map(OKFActivityID.init(rawValue:)),
                    correctedBy: try correctionAgentName.map(OKFVerifierIdentity.init),
                    correctionReason: correction)
            } catch let error as OKFMetadataError { throw error }
            catch { throw OKFMetadataError.corruptPersistedMetadata(error.localizedDescription) }
        }
        return OKFConceptMetadata(
            status: status,
            staleAfter: staleAfterTimestamp.map(Date.init(timeIntervalSince1970:)),
            freshnessPolicy: policy,
            verifications: events,
            projectionRevision: metadataRow?["projection_revision"] ?? 0)
    }

    private func validateOKFVerificationBasis(
        _ basis: OKFVerificationBasis, on db: Database
    ) throws {
        try basis.validateVersion()
        for evidence in basis.evidence {
            switch evidence {
            case .source(let sourceID):
                let exists = try Int.fetchOne(
                    db, sql: "SELECT 1 FROM sources WHERE id = ?;",
                    arguments: [sourceID.rawValue]) ?? 0
                guard exists == 1 else {
                    throw OKFMetadataError.invalidEvidence(
                        "source \(sourceID.rawValue) does not exist")
                }
            case .external(let url):
                guard let scheme = url.scheme?.lowercased(),
                      scheme == "http" || scheme == "https",
                      url.host?.isEmpty == false else {
                    throw OKFMetadataError.invalidEvidence(
                        "external evidence must be an absolute HTTP or HTTPS URL")
                }
            }
        }
    }

    private func recordOKFVerification(
        _ target: OKFTarget, resourceKind: ResourceKind,
        verifier: OKFVerifierIdentity, verifiedAt: Date,
        basis: OKFVerificationBasis, freshnessPolicy: OKFFreshnessPolicy?
    ) throws -> OKFVerificationID {
        let result: (OKFVerificationID, String) = try mutate(event: {
            self.localEvent(resourceKind, id: $0.1, change: .updated)
        }) { db in
            guard let context = try self.okfTargetContext(target, on: db) else { throw OKFMetadataError.targetNotFound }
            try self.validateOKFVerificationBasis(basis, on: db)
            let verificationID = OKFVerificationID(rawValue: ULID.generate())
            let agentID = try self.ensureAgent(
                name: verifier.rawValue, kind: verifier.agentKind,
                version: verifier.version, on: db)
            let activityID = ULID.generate()
            let timestamp = verifiedAt.timeIntervalSince1970
            try db.execute(sql: "INSERT INTO activities (id, kind, agent_id, started_at, ended_at) VALUES (?, 'verify', ?, ?, ?);", arguments: [activityID, agentID, timestamp, timestamp])
            try db.execute(
                sql: "INSERT INTO \(target.verificationTable) (id, \(target.verificationVersionColumn), activity_id, basis_json, verified_at) VALUES (?, ?, ?, ?, ?);",
                arguments: [verificationID.rawValue, target.versionID, activityID, try Self.okfJSON(basis), timestamp])
            var staleAfter: Date?
            var policyJSON: String?
            if let freshnessPolicy {
                staleAfter = try self.resolveOKFFreshness(
                    freshnessPolicy, target: target,
                    newVerification: (verificationID, verifiedAt), on: db)
                let persistedPolicy: OKFFreshnessPolicy
                if case .ttl(let seconds, .recordedVerification) = freshnessPolicy {
                    persistedPolicy = .ttl(seconds: seconds, anchor: .verification(verificationID))
                } else {
                    persistedPolicy = freshnessPolicy
                }
                policyJSON = try Self.okfJSON(persistedPolicy)
            }
            let sql = """
            INSERT INTO \(target.metadataTable) (\(target.metadataVersionColumn), stale_after, freshness_policy_json, projection_revision, updated_at)
            VALUES (?, ?, ?, 1, ?)
            ON CONFLICT(\(target.metadataVersionColumn)) DO UPDATE SET
                stale_after = CASE WHEN ? IS NULL THEN \(target.metadataTable).stale_after ELSE excluded.stale_after END,
                freshness_policy_json = CASE WHEN ? IS NULL THEN \(target.metadataTable).freshness_policy_json ELSE excluded.freshness_policy_json END,
                projection_revision = \(target.metadataTable).projection_revision + 1,
                updated_at = excluded.updated_at;
            """
            try db.execute(sql: sql, arguments: [
                target.versionID, staleAfter?.timeIntervalSince1970, policyJSON, timestamp,
                policyJSON, policyJSON])
            return (verificationID, context.ownerID)
        }
        return result.0
    }

    private func correctOKFVerification(
        _ target: OKFTarget, resourceKind: ResourceKind,
        verificationID: OKFVerificationID, correctingVerifier: OKFVerifierIdentity,
        correctedAt: Date, reason: OKFVerificationCorrectionReason?
    ) throws {
        try reason?.validateVersion()
        _ = try mutate(event: { self.localEvent(resourceKind, id: $0, change: .updated) }) { db in
            guard let context = try self.okfTargetContext(target, on: db) else { throw OKFMetadataError.targetNotFound }
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT \(target.verificationVersionColumn) AS target_id, removed_at FROM \(target.verificationTable) WHERE id = ?;",
                arguments: [verificationID.rawValue])
            else { throw OKFMetadataError.verificationNotFound }
            let rowTarget: String = row["target_id"]
            guard rowTarget == target.versionID else { throw OKFMetadataError.verificationTargetMismatch }
            let removedAt: Double? = row["removed_at"]
            guard removedAt == nil else { throw OKFMetadataError.verificationAlreadyCorrected }
            let agentID = try self.ensureAgent(
                name: correctingVerifier.rawValue, kind: correctingVerifier.agentKind,
                version: correctingVerifier.version, on: db)
            let activityID = ULID.generate()
            let timestamp = correctedAt.timeIntervalSince1970
            try db.execute(sql: "INSERT INTO activities (id, kind, agent_id, started_at, ended_at) VALUES (?, 'correct-verification', ?, ?, ?);", arguments: [activityID, agentID, timestamp, timestamp])
            try db.execute(
                sql: "UPDATE \(target.verificationTable) SET removed_at = ?, removed_by_activity_id = ?, correction_reason_json = ? WHERE id = ? AND removed_at IS NULL;",
                arguments: [timestamp, activityID, try reason.map(Self.okfJSON), verificationID.rawValue])

            let metadataRow = try Row.fetchOne(
                db,
                sql: "SELECT freshness_policy_json FROM \(target.metadataTable) WHERE \(target.metadataVersionColumn) = ?;",
                arguments: [target.versionID])
            var clearFreshness = false
            if let json = metadataRow?["freshness_policy_json"] as String? {
                let policy: OKFFreshnessPolicy = try Self.decodeOKFJSON(OKFFreshnessPolicy.self, json)
                if case .ttl(_, .verification(let anchorID)) = policy, anchorID == verificationID {
                    clearFreshness = true
                }
            }
            let sql = """
            INSERT INTO \(target.metadataTable) (\(target.metadataVersionColumn), projection_revision, updated_at)
            VALUES (?, 1, ?)
            ON CONFLICT(\(target.metadataVersionColumn)) DO UPDATE SET
                stale_after = CASE WHEN ? THEN NULL ELSE \(target.metadataTable).stale_after END,
                freshness_policy_json = CASE WHEN ? THEN NULL ELSE \(target.metadataTable).freshness_policy_json END,
                projection_revision = \(target.metadataTable).projection_revision + 1,
                updated_at = excluded.updated_at;
            """
            try db.execute(sql: sql, arguments: [target.versionID, timestamp, clearFreshness, clearFreshness])
            return context.ownerID
        }
    }

    public func revertPage(pageID: PageID, to versionID: PageVersionID) throws {
        try mutate(event: { _ in
            self.localEvent(.page, id: pageID.rawValue, change: .updated)
        }) { db in
            // Fetch the target version's blob + title.
            guard let row = try Row.fetchOne(db, sql: """
            SELECT pv.blob_hash, pv.title, b.content
            FROM page_versions pv
            JOIN blobs b ON b.hash = pv.blob_hash
            WHERE pv.id = ? AND pv.page_id = ?;
            """, arguments: [versionID.rawValue, pageID.rawValue]) else {
                throw WikiStoreError.unexpected("version \(versionID.rawValue) not found for page \(pageID.rawValue)")
            }
            let title: String = row["title"]
            let bodyData: Data = row["content"]
            let body = String(data: bodyData, encoding: .utf8) ?? ""

            // Update the denormalized pages mirror.
            let sanitizedTitle = WikiNameRules.sanitized(title)
            let slug = try self.uniqueSlug(from: sanitizedTitle, id: pageID, on: db)
            let now = Date().timeIntervalSince1970
            try db.execute(sql: """
            UPDATE pages
            SET title = ?, slug = ?, body_markdown = ?,
                updated_at = ?, version = version + 1
            WHERE id = ?;
            """, arguments: [sanitizedTitle, slug, body, now, pageID.rawValue])
            guard db.changesCount > 0 else { throw WikiStoreError.notFound(pageID) }

            // Repoint the page-content ref to the target version.
            try db.execute(sql: """
            INSERT INTO refs (kind, owner_id, version_id, generation, updated_at)
            VALUES ('page-content', ?, ?, 1, ?)
            ON CONFLICT(kind, owner_id) DO UPDATE SET
                version_id = excluded.version_id,
                generation = generation + 1,
                updated_at = excluded.updated_at;
            """, arguments: [pageID.rawValue, versionID.rawValue, now])
        }
    }


    /// Restore a page to a previous version by appending a NEW version node
    /// (the append-only counterpart of `revertPage`; mirrors
    /// `revertProcessedMarkdown` for sources). The new row reuses the target's
    /// `blob_hash` (CAS dedup — identical bytes already dedup to one blob), so a
    /// restore adds zero blob bytes; what's new is the auditable `page_versions`
    /// node + its `'restore'` PROV activity. The new node becomes HEAD (the
    /// `page-content` ref is repointed to it); history is never mutated. Emits a
    /// `.page .updated` `ResourceChangeEvent` via `mutate()`.
    @discardableResult
    public func restorePage(pageID: PageID, to versionID: PageVersionID) throws -> PageVersionID {
        try mutate(event: { _ in
            self.localEvent(.page, id: pageID.rawValue, change: .updated)
        }) { db in
            // 1. Read the target version's blob_hash + title + content.
            guard let row = try Row.fetchOne(db, sql: """
            SELECT pv.blob_hash, pv.title, b.content
            FROM page_versions pv
            JOIN blobs b ON b.hash = pv.blob_hash
            WHERE pv.id = ? AND pv.page_id = ?;
            """, arguments: [versionID.rawValue, pageID.rawValue]) else {
                throw WikiStoreError.unexpected("restore target \(versionID.rawValue) not found for page \(pageID.rawValue)")
            }
            let targetBlobHash: String = row["blob_hash"]
            let targetTitle: String = row["title"]
            let bodyData: Data = row["content"]
            let body = String(data: bodyData, encoding: .utf8) ?? ""

            // 2. Current HEAD is the parent of the new restore node.
            let head = try Self.pageHeadVersionIDLocked(pageID: pageID, on: db)

            let now = Date()
            let nowTS = now.timeIntervalSince1970
            let sanitizedTitle = WikiNameRules.sanitized(targetTitle)
            let slug = try self.uniqueSlug(from: sanitizedTitle, id: pageID, on: db)
            let sources = try self.pageVersionSourceInputs(versionID: versionID, on: db)
            return try self.createPageVersionWithProvenance(on: db, request: .init(
                pageID: pageID, head: head, mergeParentID: nil, title: sanitizedTitle,
                body: body, bodyData: bodyData, hash: targetBlobHash,
                activityAgent: .pageAuthor(PageAuthor.user.rawValue), activityKind: "restore",
                now: now, nowTS: nowTS, provenance: sources,
                publication: .main(slug: slug, mirrorMutation: .append))).versionID
        }
    }


    private static func createWorkspaceIndexConflicts(in db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS workspace_index_conflicts (
                workspace_id TEXT PRIMARY KEY NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
                main_index_version INTEGER
            );
            """)
    }

    private static func workspaceMainIndex(on db: Database) throws -> (body: String, version: Int64?) {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT COALESCE(body_markdown, '') AS body, version FROM wiki_index WHERE id = 1;
            """) else { return (WikiIndex.defaultBody, nil) }
        return (row["body"], row["version"])
    }

    public func ingestionItemID(for workspaceID: WorkspaceID) throws -> QueueItem.ID? {
        try dbWriter.read { db in
            try String.fetchOne(db, sql: "SELECT item_id FROM ingestion_workspaces WHERE workspace_id = ?;",
                                arguments: [workspaceID.rawValue]).map(QueueItem.ID.init(rawValue:))
        }
    }

    private static func createIngestionWorkspaces(in db: Database) throws {
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS ingestion_workspaces (
            item_id TEXT PRIMARY KEY NOT NULL,
            attempt INTEGER NOT NULL,
            workspace_id TEXT NOT NULL UNIQUE REFERENCES workspaces(id),
            staged_sources BLOB NOT NULL
        );
        """)
    }

    public struct IngestionSource: Codable, Sendable {
        public let id: SourceID
        public let version: Int
        public let name: String

        public init(_ source: SourceSummary) {
            id = source.id
            version = source.version
            name = source.effectiveName
        }
    }

    public struct IngestionWorkspace: Sendable {
        public let id: WorkspaceID
        public let attempt: Int
        public let status: WorkspaceStatus
        public let sources: [IngestionSource]
    }

    public func ingestionWorkspace(for item: QueueItem.ID) throws -> IngestionWorkspace? {
        try dbWriter.read { db in try Self.ingestionWorkspace(for: item, on: db) }
    }

    private static func ingestionWorkspace(for item: QueueItem.ID, on db: Database) throws -> IngestionWorkspace? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT i.workspace_id, i.attempt, i.staged_sources, w.status
            FROM ingestion_workspaces i LEFT JOIN workspaces w ON w.id = i.workspace_id
            WHERE i.item_id = ?;
            """, arguments: [item.rawValue]) else { return nil }
        guard let raw: String = row["status"], let status = WorkspaceStatus(rawValue: raw) else {
            throw WikiStoreError.unexpected("Cannot verify the ingestion workspace. Check the wiki before you retry.")
        }
        return IngestionWorkspace(
            id: WorkspaceID(rawValue: row["workspace_id"]), attempt: row["attempt"], status: status,
            sources: try JSONDecoder().decode([IngestionSource].self, from: row["staged_sources"]))
    }

    /// Replace only the unpublished workspace that the worker inspected before staging.
    /// The workspace and its queue association commit together. Neither changes main.
    public func beginIngestionWorkspace(
        for attempt: QueueAttemptID, sources: [IngestionSource], replacing expected: WorkspaceID?
    ) throws -> WorkspaceID {
        let data = try JSONEncoder().encode(sources)
        return try mutate(event: { _ in nil }) { db in
            let prior = try Self.ingestionWorkspace(for: attempt.itemID, on: db)
            guard prior?.id == expected, !sources.isEmpty else {
                throw WikiStoreError.unexpected("The ingestion workspace changed before launch.")
            }
            if let prior {
                switch prior.status {
                case .open where prior.attempt <= attempt.attempt:
                    try self.abandonWorkspace(id: prior.id)
                case .abandoned where prior.attempt < attempt.attempt:
                    break // Explicit retry.
                default:
                    throw WikiStoreError.unexpected("Cannot replace ingestion workspace \(prior.id.rawValue) (\(prior.status.rawValue)).")
                }
            }
            let id = try self.createWorkspace(name: "Ingestion \(attempt.itemID)", activityID: nil)
            try db.execute(sql: """
                INSERT INTO ingestion_workspaces (item_id, attempt, workspace_id, staged_sources)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(item_id) DO UPDATE SET attempt = excluded.attempt,
                    workspace_id = excluded.workspace_id, staged_sources = excluded.staged_sources;
                """, arguments: [attempt.itemID.rawValue, attempt.attempt, id.rawValue, data])
            return id
        }
    }

    /// Halt and shutdown cancel the worker but can requeue the same attempt.
    /// Remove only its open workspace link. A user cancellation stays terminal in the queue.
    public func discardCancelledIngestion(workspaceID: WorkspaceID) throws {
        try mutate(event: { _ in nil }) { db in
            try self.transitionWorkspace(on: db, id: workspaceID, to: .abandoned, allowedFrom: [.open])
            try db.execute(sql: "DELETE FROM workspace_refs WHERE workspace_id = ?;", arguments: [workspaceID.rawValue])
            try db.execute(sql: "DELETE FROM ingestion_workspaces WHERE workspace_id = ?;", arguments: [workspaceID.rawValue])
        }
    }

    public func markIngestionSource(_ source: IngestionSource) throws {
        _ = try mutate(event: { (changed: Bool) in
            changed ? self.localEvent(.source, id: source.id.rawValue, change: .updated) : nil
        }) { db in
            let now = Date().timeIntervalSince1970
            try db.execute(sql: """
                UPDATE sources SET ingested_at = ?, updated_at = ?
                WHERE id = ? AND version = ? AND ingested_at IS NULL;
                """, arguments: [now, now, source.id.rawValue, source.version])
            return db.changesCount > 0
        }
    }

    public func createWorkspace(name: String?, activityID: String?) throws -> WorkspaceID {
        let id = WorkspaceID(rawValue: ULID.generate())
        let now = Date().timeIntervalSince1970
        try mutate(event: { _ in nil }) { db in
            try db.execute(sql: """
            INSERT INTO workspaces (id, name, status, activity_id, created_at, updated_at)
            VALUES (?, ?, 'open', ?, ?, ?);
            """, arguments: [id.rawValue, name, activityID, now, now])
        }
        return id
    }

    /// Validate and execute a `workspaces.status` transition on `db`.
    ///
    /// This is the **single write seam** for the `status` column: every UPDATE
    /// to it routes through here (the initial `INSERT … 'open'` in
    /// `createWorkspace` is the lone exception — it sets the starting state,
    /// not a transition). Reads the current status inside the caller's
    /// savepoint, asserts it is in `allowedFrom`, and writes the new status —
    /// read-validate-write in one transaction, so there is no TOCTOU window
    /// between the guard and the write. Mirrors `QueueStore.validateTransition`
    /// but operates inline on the caller's `Database` (it does NOT open its own
    /// write, so it preserves the `mutate(event:_:)` emission invariant — every
    /// public mutator still owns its `mutate` call and event emission).
    ///
    /// The per-call `allowedFrom` reflects the status that is **actually
    /// reachable at that call site** (e.g. the merge catch block runs from
    /// `.open`, because `mutate()` rolls the step-1 `'merging'` write back when
    /// the closure throws on conflict). See `plans/workspace-status-fsm.md`.
    private func transitionWorkspace(
        on db: Database, id: WorkspaceID,
        to: WorkspaceStatus, allowedFrom: Set<WorkspaceStatus>
    ) throws {
        let currentRaw = try String.fetchOne(
            db, sql: "SELECT status FROM workspaces WHERE id = ?;",
            arguments: [id.rawValue]
        )
        guard let currentRaw else { throw WorkspaceError.notFound(id.rawValue) }
        guard let current = WorkspaceStatus(rawValue: currentRaw) else {
            throw WorkspaceError.invalidStateTransition(from: nil, to: to)
        }
        guard allowedFrom.contains(current) else {
            throw WorkspaceError.invalidStateTransition(from: current, to: to)
        }
        try db.execute(
            sql: "UPDATE workspaces SET status = ?, updated_at = ? WHERE id = ?;",
            arguments: [to.rawValue, Date().timeIntervalSince1970, id.rawValue]
        )
    }

    public func workspaceSummary(id: WorkspaceID) throws -> WorkspaceSummary? {
        try dbWriter.read { db in
            guard let row = try Row.fetchOne(db, sql: """
            SELECT id, name, status, activity_id, created_at, updated_at
            FROM workspaces WHERE id = ?;
            """, arguments: [id.rawValue]) else { return nil }
            let name: String? = row["name"]
            let statusRaw: String = row["status"]
            let activityID: String? = row["activity_id"]
            return WorkspaceSummary(
                id: WorkspaceID(rawValue: row["id"]),
                name: name,
                status: WorkspaceStatus(rawValue: statusRaw) ?? .open,
                activityID: activityID,
                createdAt: Date(timeIntervalSince1970: row["created_at"]),
                updatedAt: Date(timeIntervalSince1970: row["updated_at"]))
        }
    }


    public func workspaceRefs(workspaceID: WorkspaceID) throws -> [WorkspaceRef] {
        try dbWriter.read { db in
            let rows = try Row.fetchAll(db, sql: """
            SELECT workspace_id, owner_id, base_version_id, version_id, blob_hash, title, updated_at
            FROM workspace_refs WHERE workspace_id = ?;
            """, arguments: [workspaceID.rawValue])
            return rows.map { row in
                // blob_hash and title are nullable (INSERTs use NULL for refs
                // without a blob/title). Decode as String? explicitly so GRDB
                // doesn't try to force-decode NULL → String.
                let blobHash: String? = row["blob_hash"]
                let title: String? = row["title"]
                return WorkspaceRef(
                    workspaceID: WorkspaceID(rawValue: row["workspace_id"]),
                    ownerID: PageID(rawValue: row["owner_id"]),
                    baseVersionID: (row["base_version_id"] as String?).map(PageVersionID.init(rawValue:)),
                    versionID: (row["version_id"] as String?).map(PageVersionID.init(rawValue:)),
                    blobHash: blobHash,
                    title: title,
                    updatedAt: Date(timeIntervalSince1970: row["updated_at"]))
            }
        }
    }


    public func workspaceWritePage(
        workspaceID: WorkspaceID, pageID: PageID, title: String, body: String,
        author: String? = nil, provenance: [PageVersionSourceInput] = []
    ) throws -> PageVersionID? {
        try stageWorkspacePage(workspaceID: workspaceID, pageID: pageID, title: title, body: body,
                               author: author, provenance: provenance, expectation: .unrestricted)
    }

    /// Check the agent's observed version in the same write as the new workspace ref.
    public func stageWorkspacePage(
        workspaceID: WorkspaceID, pageID: PageID, title: String, body: String,
        author: String?, provenance: [PageVersionSourceInput], expectation: PageWriteExpectation
    ) throws -> PageVersionID? {
        try mutate(event: { _ in nil }) { db -> PageVersionID? in
            let title = WikiNameRules.sanitized(title)
            switch expectation {
            case .unrestricted: break
            case .expectedAbsence:
                let staged = try String.fetchOne(db, sql: "SELECT owner_id FROM workspace_refs WHERE workspace_id = ? AND title = ?", arguments: [workspaceID.rawValue, title])
                if let existing = try staged.map(PageID.init(rawValue:)) ?? self.resolveTitleToIDLocked(title, in: db) {
                    throw PageCreateConflictError(pageID: existing, title: title,
                        actualVersionID: try Self.pageHeadVersionIDLocked(pageID: existing, on: db))
                }
            case .expectedHead(let expected):
                let actual = try Self.workspacePageVersionLocked(workspaceID: workspaceID, pageID: pageID, on: db)
                    ?? Self.pageHeadVersionIDLocked(pageID: pageID, on: db)
                guard actual == expected else {
                    throw PageConflictError(pageID: pageID, expectedVersionID: expected, actualVersionID: actual)
                }
            }
            let bodyData = Data(body.utf8)
            let hash = portableSHA256( bodyData)
                .map { String(format: "%02x", $0) }.joined()
            let now = Date()
            let nowTS = now.timeIntervalSince1970
            let normalizedProvenance = try self.normalizedPageVersionProvenance(provenance, on: db)

            // Guard: workspace must be 'open'.
            guard let statusRaw = try String.fetchOne(
                db, sql: "SELECT status FROM workspaces WHERE id = ?;",
                arguments: [workspaceID.rawValue]
            ), WorkspaceStatus(rawValue: statusRaw) == .open else {
                throw WikiStoreError.unexpected("workspace \(workspaceID) is not open")
            }

            // 0. Determine whether the page exists on main.
            let existsOnMain = try Int.fetchOne(
                db, sql: "SELECT 1 FROM pages WHERE id = ?;",
                arguments: [pageID.rawValue]
            ) != nil

            if !existsOnMain {
                // Created page: stage entirely in workspace_refs.
                try db.execute(sql: """
                INSERT OR IGNORE INTO blobs (hash, byte_size, content) VALUES (?, ?, ?);
                """, arguments: [hash, Int64(bodyData.count), bodyData])

                // UPSERT workspace_refs: blob_hash + title set, version_id NULL.
                try db.execute(sql: """
                INSERT INTO workspace_refs (workspace_id, kind, owner_id, base_version_id, version_id, blob_hash, title, updated_at)
                VALUES (?, 'page-content', ?, NULL, NULL, ?, ?, ?)
                ON CONFLICT(workspace_id, kind, owner_id) DO UPDATE SET
                    version_id = NULL,
                    blob_hash = excluded.blob_hash,
                    title = excluded.title,
                    updated_at = excluded.updated_at;
                """, arguments: [workspaceID.rawValue, pageID.rawValue, hash, title, nowTS])

                try db.execute(sql: """
                UPDATE workspaces SET updated_at = ? WHERE id = ?;
                """, arguments: [nowTS, workspaceID.rawValue])

                try self.replaceWorkspaceRefSources(
                    workspaceID: workspaceID, pageID: pageID,
                    provenance: normalizedProvenance, on: db)

                // Created pages have no page-version row until merge.
                return nil
            }

            // Existing page: publish an immutable workspace version. The helper
            // owns blob/activity/version/edge/ref writes, but never touches the
            // main page mirror for a workspace destination.
            let wsHead = try Self.workspacePageVersionLocked(
                workspaceID: workspaceID, pageID: pageID, on: db)
            let mainHead = try Self.pageHeadVersionIDLocked(pageID: pageID, on: db)
            let parent = wsHead ?? mainHead
            let hasWsRef = wsHead != nil
            let baseToRecord: PageVersionID? = hasWsRef ? nil : mainHead
            let versionID = try self.createPageVersionWithProvenance(on: db, request: .init(
                pageID: pageID, head: parent, mergeParentID: nil, title: title,
                body: body, bodyData: bodyData, hash: hash,
                activityAgent: .pageAuthor(author), activityKind: "edit",
                now: now, nowTS: nowTS, provenance: normalizedProvenance,
                publication: .workspaceWrite(
                    workspaceID: workspaceID, initialBaseVersionID: baseToRecord)
            )).versionID

            try self.replaceWorkspaceRefSources(
                workspaceID: workspaceID, pageID: pageID,
                provenance: normalizedProvenance, on: db)

            return versionID

        }
    }


    public func workspacePageVersion(workspaceID: WorkspaceID, pageID: PageID) throws -> PageVersionID? {
        try dbWriter.read { db in
            try Self.workspacePageVersionLocked(workspaceID: workspaceID, pageID: pageID, on: db)
        }
    }


    public func workspacePageBody(workspaceID: WorkspaceID, pageID: PageID) throws -> String? {
        try dbWriter.read { db in
            guard let row = try Row.fetchOne(db, sql: """
            SELECT version_id, blob_hash FROM workspace_refs
            WHERE workspace_id = ? AND kind = 'page-content' AND owner_id = ?;
            """, arguments: [workspaceID.rawValue, pageID.rawValue]) else { return nil }

            let versionID = (row["version_id"] as String?).map(PageVersionID.init(rawValue:))
            let blobHash: String? = row["blob_hash"]

            if let versionID {
                // Existing page: read the version's blob.
                if let blobRow = try Row.fetchOne(db, sql: """
                SELECT pv.blob_hash, b.content FROM page_versions pv
                JOIN blobs b ON b.hash = pv.blob_hash WHERE pv.id = ?;
                """, arguments: [versionID.rawValue]) {
                    let data: Data = blobRow["content"]
                    return String(data: data, encoding: .utf8)
                }
                return nil
            }

            guard let blobHash else { return nil }
            // Created page: read the staged blob directly.
            if let blobRow = try Row.fetchOne(db, sql: """
            SELECT content FROM blobs WHERE hash = ?;
            """, arguments: [blobHash]) {
                let data: Data = blobRow["content"]
                return String(data: data, encoding: .utf8)
            }
            return nil
        }
    }


    public func setWorkspaceIndexBody(
        workspaceID: WorkspaceID, indexBody: String, indexBaseVersion: String
    ) throws {
        try mutate(event: { _ in nil }) { db in
            try db.execute(sql: """
            UPDATE workspaces SET index_body = ?, index_base_version = COALESCE(index_base_version, ?), updated_at = ?
            WHERE id = ? AND status = 'open';
            """, arguments: [indexBody, indexBaseVersion,
                             Date().timeIntervalSince1970, workspaceID.rawValue])
            guard db.changesCount == 1 else {
                throw WikiStoreError.unexpected("Workspace \(workspaceID) is not open")
            }
        }
    }


    public func workspaceMerge(workspaceID: WorkspaceID) throws -> [String] {
        try mergeWorkspace(workspaceID: workspaceID, from: .open).pageIDs
    }

    /// Merge a workspace into main AND return the publication's own commit
    /// record — the same merge as ``workspaceMerge(workspaceID:)`` with the
    /// committed page versions and the committed index version (§
    /// Publication). The job ledger's publication rows take their versions
    /// from here.
    public func workspaceMergeRecordingVersions(workspaceID: WorkspaceID) throws
        -> WorkspaceMergeOutcome {
        try mergeWorkspace(workspaceID: workspaceID, from: .open)
    }

    /// Re-merge a conflicted workspace after its resolutions AND return the
    /// publication's own commit record — the same merge as
    /// ``workspaceRetryMergeReturningIDs(workspaceID:)`` with committed
    /// versions.
    public func workspaceRetryMergeRecordingVersions(workspaceID: WorkspaceID) throws
        -> WorkspaceMergeOutcome {
        try mergeWorkspace(workspaceID: workspaceID, from: .conflicted)
    }

    private func mergeWorkspace(workspaceID: WorkspaceID, from status: WorkspaceStatus) throws -> WorkspaceMergeOutcome {
        var conflicts: [(pageID: String, base: PageVersionID?, workspaceTarget: WorkspaceConflict.Target, mainVersion: PageVersionID?)] = []
        var hasWikiIndexConflict = false
        var mergedPageIDs: [String] = []
        // The publication's own commit record, captured inside the merge
        // transaction: one entry per merged page, in merge order.
        var mergedCommits: [WorkspaceMergePageCommit] = []
        var createdPageIDs: Set<String> = []
        var didMergeIndex = false
        var mergedIndexVersion: Int64?
        try mutateBatch(events: { _ in
            var events = mergedPageIDs.map {
                self.localEvent(.page, id: $0, change: createdPageIDs.contains($0) ? .created : .updated)
            }
            if didMergeIndex {
                events.append(self.localEvent(.wikiIndex, id: "wiki-index", change: .updated))
            }
            return events
        }) { db in
            if status == .conflicted {
                let unresolved = try Int.fetchOne(db, sql: """
                    SELECT 1 FROM workspace_conflicts WHERE workspace_id = ?
                    UNION ALL
                    SELECT 1 FROM workspace_index_conflicts WHERE workspace_id = ? LIMIT 1;
                    """, arguments: [workspaceID.rawValue, workspaceID.rawValue]) != nil
                guard !unresolved else {
                    throw WikiStoreError.unexpected("Resolve all workspace conflicts before retrying the merge")
                }
            }
            // Roll back tentative publication without releasing the write transaction.
            try db.inSavepoint {
                if status == .conflicted {
                    try self.transitionWorkspace(
                        on: db, id: workspaceID, to: .open, allowedFrom: [.conflicted]
                    )
                }
                try self.transitionWorkspace(
                    on: db, id: workspaceID, to: .merging, allowedFrom: [.open]
                )

                // 2. For each workspace_ref, attempt fast-forward or mint.
                let refs = try Row.fetchAll(db, sql: """
                SELECT owner_id, base_version_id, version_id, blob_hash, title
                FROM workspace_refs WHERE workspace_id = ?;
                """, arguments: [workspaceID.rawValue])

                for ref in refs {
                    let pageIDStr: String = ref["owner_id"]
                    let base = (ref["base_version_id"] as String?).map(PageVersionID.init(rawValue:))
                    let wsVersion = (ref["version_id"] as String?).map(PageVersionID.init(rawValue:))
                    let blobHash: String? = ref["blob_hash"]
                    // title is nullable (staging INSERTs use NULL).
                    let title: String? = ref["title"]
                    let pageID = PageID(rawValue: pageIDStr)

                    // Resolve main head.
                    let mainHead = try Self.pageHeadVersionIDLocked(pageID: pageID, on: db)

                    if wsVersion == nil {
                        // Created page (v35 staging): mint the pages row + root version + ref.
                        guard let stagedHash = blobHash else {
                            throw WikiStoreError.unexpected("workspaceMerge: created page \(pageIDStr) has nil blob_hash")
                        }
                        let mainPageExists = try Int.fetchOne(
                            db, sql: "SELECT 1 FROM pages WHERE id = ?;",
                            arguments: [pageIDStr]) != nil
                        if mainPageExists {
                            conflicts.append((pageIDStr, nil, .stagedBlob(stagedHash), mainHead))
                            continue
                        }
                        let minted = try self.mintCreatedPage(
                            db: db, workspaceID: workspaceID, pageID: pageID,
                            blobHash: stagedHash, title: title ?? "")
                        mergedCommits.append(
                            WorkspaceMergePageCommit(pageID: pageID, versionID: minted))
                        createdPageIDs.insert(pageIDStr)
                        mergedPageIDs.append(pageIDStr)
                    } else if base == nil {
                        // Old-style created page (pre-v35: version_id set, base nil).
                        guard let wsVersion else {
                            throw WikiStoreError.unexpected("workspaceMerge: missing workspace version for \(pageIDStr)")
                        }
                        let mainRefExists = try Int.fetchOne(
                            db, sql: "SELECT 1 FROM refs WHERE kind = 'page-content' AND owner_id = ?;",
                            arguments: [pageIDStr]) != nil
                        if mainRefExists {
                            conflicts.append((pageIDStr, base, .pageVersion(wsVersion), mainHead))
                            continue
                        }
                        let committed = try self.fastForwardPage(
                            db: db, pageID: pageID, versionID: wsVersion)
                        mergedCommits.append(
                            WorkspaceMergePageCommit(pageID: pageID, versionID: committed))
                        mergedPageIDs.append(pageIDStr)
                    } else if mainHead == base {
                        guard let wsVersion else {
                            throw WikiStoreError.unexpected("workspaceMerge: missing workspace version for \(pageIDStr)")
                        }
                        let committed = try self.fastForwardPage(
                            db: db, pageID: pageID, versionID: wsVersion)
                        mergedCommits.append(
                            WorkspaceMergePageCommit(pageID: pageID, versionID: committed))
                        mergedPageIDs.append(pageIDStr)
                    } else {
                        // Divergence — attempt diff3 merge (W2).
                        guard let base, let mainHead, let wsVersion else {
                            throw WikiStoreError.unexpected("workspaceMerge: incomplete version chain for \(pageIDStr)")
                        }
                        let mergeResult = try self.diff3MergePage(
                            db: db, pageID: pageID, baseVersionID: base,
                            mainVersionID: mainHead, wsVersionID: wsVersion)
                        switch mergeResult {
                        case .merged(let minted):
                            mergedCommits.append(
                                WorkspaceMergePageCommit(pageID: pageID, versionID: minted))
                            mergedPageIDs.append(pageIDStr)
                        case .conflict:
                            conflicts.append((pageIDStr, base, .pageVersion(wsVersion), mainHead))
                        }
                    }
                }

                // 2b. Wiki-index line-set three-way merge (Phase 6).
                if let idxRow = try Row.fetchOne(db, sql: """
                SELECT index_body, index_base_version FROM workspaces WHERE id = ?;
                """, arguments: [workspaceID.rawValue]) {
                    if let theirs: String = idxRow["index_body"] {
                        let baseIdx: String = idxRow["index_base_version"] ?? ""
                        let ours = try Self.workspaceMainIndex(on: db).body
                        // A fast-forward preserves the staged Markdown byte for byte,
                        // including the final newline that a line merge can strip.
                        let merge: Diff3.Result
                        if ours.utf8.elementsEqual(baseIdx.utf8) {
                            merge = .clean(merged: theirs)
                        } else if theirs.utf8.elementsEqual(baseIdx.utf8) || ours.utf8.elementsEqual(theirs.utf8) {
                            merge = .clean(merged: ours)
                        } else {
                            merge = Diff3.merge(base: baseIdx, ours: ours, theirs: theirs)
                        }
                        switch merge {
                        case .clean(let mergedText):
                            try db.execute(sql: """
                            INSERT INTO wiki_index (id, body_markdown, updated_at, version)
                            VALUES (1, ?, ?, 1)
                            ON CONFLICT(id) DO UPDATE SET
                                body_markdown = excluded.body_markdown,
                                updated_at = excluded.updated_at,
                                version = wiki_index.version + 1;
                            """, arguments: [mergedText, Date().timeIntervalSince1970])
                            didMergeIndex = true
                            // The index version the publication committed —
                            // read INSIDE the merge transaction, not from a
                            // later head read (§ Publication: the change row
                            // names the version this publication wrote).
                            mergedIndexVersion = try Int64.fetchOne(
                                db, sql: "SELECT version FROM wiki_index WHERE id = 1;")
                        case .conflict:
                            hasWikiIndexConflict = true
                        }
                    }
                }

                // 3. If any conflicts, abort the transaction.
                if !conflicts.isEmpty || hasWikiIndexConflict {
                    return .rollback
                }

                // Resolve links after every target exists, including pages created
                // later in this same workspace. A link error rolls back publication.
                for rawID in mergedPageIDs {
                    guard let body = try String.fetchOne(
                        db, sql: "SELECT body_markdown FROM pages WHERE id = ?", arguments: [rawID]
                    ) else {
                        throw WikiStoreError.unexpected("Missing merged page \(rawID)")
                    }
                    _ = try self.replaceLinksLocked(
                        from: PageID(rawValue: rawID), parsedLinks: WikiLinkParser.parse(body), on: db)
                }

                // 4. All fast-forwarded → mark 'merged' (.merging → .merged).
                try self.transitionWorkspace(
                    on: db, id: workspaceID, to: .merged, allowedFrom: [.merging]
                )
                return .commit
            }
            if !conflicts.isEmpty || hasWikiIndexConflict {
                mergedPageIDs.removeAll()
                mergedCommits.removeAll()
                didMergeIndex = false
                mergedIndexVersion = nil
                if status == .open {
                    try self.transitionWorkspace(on: db, id: workspaceID, to: .conflicted, allowedFrom: [.open])
                }
                let nowTS = Date().timeIntervalSince1970
                for conflict in conflicts {
                    try db.execute(sql: """
                        INSERT INTO workspace_conflicts (workspace_id, page_id, base_version_id, main_version_id, ws_version_id, created_at)
                        VALUES (?, ?, ?, ?, ?, ?);
                        """, arguments: [workspaceID.rawValue, conflict.pageID, conflict.base?.rawValue,
                                          conflict.mainVersion?.rawValue, conflict.workspaceTarget.rawValue, nowTS])
                }
                if hasWikiIndexConflict {
                    // Record main's index version at park time: the
                    // resolution precheck compares it with main's CURRENT
                    // index version, so an edit on main between the review
                    // and the commit is drift (fail closed). NULL when main
                    // has no index row; only NULL equals NULL.
                    let recordedIndexVersion = try Self.workspaceMainIndex(on: db).version
                    try db.execute(
                        sql: """
                        INSERT INTO workspace_index_conflicts (workspace_id, main_index_version)
                        VALUES (?, ?);
                        """,
                        arguments: [workspaceID.rawValue, recordedIndexVersion])
                }
            }
        }

        // Post-merge: re-embed merged pages + append log entry (best-effort).
        if !mergedPageIDs.isEmpty {
            for pageIDStr in mergedPageIDs {
                let pid = PageID(rawValue: pageIDStr)
                if let page = DebugLog.trying("mergeWorkspace", operation: { try getPage(id: pid) }) {
                    let text = page.bodyMarkdown.isEmpty
                        ? page.title
                        : "\(page.title)\n\n\(page.bodyMarkdown)"
                    let chunks = EmbeddingService.chunkedEmbeddings(for: text)
                    if !chunks.isEmpty {
                        DebugLog.trying("mergeWorkspace store chunks", operation: { try storePageChunks(id: pid, chunks: chunks) })
                    }
                }
            }
            let note = "\(mergedPageIDs.count) page(s) merged"
            DebugLog.trying("mergeWorkspace log", operation: { try appendLog(kind: .ingest, title: "Workspace merge completed", note: note) })
        }

        // A merge that parked conflicts reports them as the outcome's
        // re-conflicts (the reviews are read AFTER the conflict rows
        // committed), so a republish caller can record the fresh generation
        // on the job ledger.
        var reConflicts: [WorkspaceConflictReview] = []
        if try workspaceSummary(id: workspaceID)?.status == .conflicted {
            reConflicts = try workspaceConflictReviews(workspaceID: workspaceID)
        }

        // The canonical ledger order: pages by page id ascending (the index
        // rides alongside as its own field).
        return WorkspaceMergeOutcome(
            pageCommits: mergedCommits.sorted { $0.pageID.rawValue < $1.pageID.rawValue },
            indexVersion: mergedIndexVersion,
            reConflicts: reConflicts)
    }


    public func abandonWorkspace(id: WorkspaceID) throws {
        try mutate(event: { _ in nil }) { db in
            try self.transitionWorkspace(
                on: db, id: id, to: .abandoned,
                allowedFrom: [.open, .merging, .conflicted]
            )
            try db.execute(sql: "DELETE FROM workspace_refs WHERE workspace_id = ?;",
                           arguments: [id.rawValue])
        }
    }

    public func workspaceRefresh(workspaceID: WorkspaceID) throws {
        var conflicts: [(pageID: String, base: PageVersionID?, wsVersion: PageVersionID, mainVersion: PageVersionID?)] = []
        try mutate(event: { _ in nil }) { db in
            try db.inSavepoint {
                // Guard: must be open.
                guard let statusRaw = try String.fetchOne(
                    db, sql: "SELECT status FROM workspaces WHERE id = ?;",
                    arguments: [workspaceID.rawValue]
                ), WorkspaceStatus(rawValue: statusRaw) == .open else {
                    throw WikiStoreError.unexpected("workspace \(workspaceID) is not open")
                }

                let refs = try Row.fetchAll(db, sql: """
                SELECT owner_id, base_version_id, version_id
                FROM workspace_refs WHERE workspace_id = ?;
                """, arguments: [workspaceID.rawValue])

                for ref in refs {
                    let pageIDStr: String = ref["owner_id"]
                    let base = (ref["base_version_id"] as String?).map(PageVersionID.init(rawValue:))
                    let wsVersion = (ref["version_id"] as String?).map(PageVersionID.init(rawValue:))
                    let pageID = PageID(rawValue: pageIDStr)

                    let mainHead = try Self.pageHeadVersionIDLocked(pageID: pageID, on: db)

                    // Created pages (version_id NULL) have no version to diff3;
                    // pages where base is already current have no divergence.
                    guard let wsVersion, let base, mainHead != base else { continue }
                    guard let mainHead else {
                        conflicts.append((pageIDStr, base, wsVersion, nil))
                        continue
                    }

                    // Attempt diff3: base vs main (ours) vs workspace (theirs).
                    let baseText = try self.fetchVersionBody(db: db, versionID: base)
                    let oursText = try self.fetchVersionBody(db: db, versionID: mainHead)
                    let theirText = try self.fetchVersionBody(db: db, versionID: wsVersion)

                    let result = Diff3.merge(base: baseText, ours: oursText, theirs: theirText)
                    guard case .clean(let mergedText) = result else {
                        conflicts.append((pageIDStr, base, wsVersion, mainHead))
                        continue
                    }

                    // Write the merged version as a new workspace version.
                    let mergedData = Data(mergedText.utf8)
                    let hash = portableSHA256( mergedData)
                        .map { String(format: "%02x", $0) }.joined()
                    let now = Date()
                    let nowTS = now.timeIntervalSince1970

                    // Fetch the title from the workspace version.
                    guard let title: String = try String.fetchOne(
                        db, sql: "SELECT title FROM page_versions WHERE id = ?;",
                        arguments: [wsVersion.rawValue]
                    ) else { continue }

                    let sources = try self.unionPageVersionSourceInputs([mainHead, wsVersion], on: db)
                    let agentID = try self.workspaceVersionAgentID(db: db, pageID: pageID)
                    _ = try self.createPageVersionWithProvenance(on: db, request: .init(
                        pageID: pageID, head: mainHead, mergeParentID: wsVersion, title: title,
                        body: mergedText, bodyData: mergedData, hash: hash,
                        activityAgent: .existingAgentID(agentID), activityKind: "refresh",
                        now: now, nowTS: nowTS, provenance: sources,
                        publication: .workspaceRefresh(workspaceID: workspaceID, mainHead: mainHead)
                    ))
                }

                return conflicts.isEmpty ? .commit : .rollback
            }
            if !conflicts.isEmpty {
                let nowTS = Date().timeIntervalSince1970
                try self.transitionWorkspace(on: db, id: workspaceID, to: .conflicted, allowedFrom: [.open])
                for conflict in conflicts {
                    try db.execute(sql: """
                        INSERT INTO workspace_conflicts (workspace_id, page_id, base_version_id, main_version_id, ws_version_id, created_at)
                        VALUES (?, ?, ?, ?, ?, ?);
                        """, arguments: [workspaceID.rawValue, conflict.pageID, conflict.base?.rawValue,
                                          conflict.mainVersion?.rawValue, conflict.wsVersion.rawValue, nowTS])
                }
            }
        }
    }


    public func workspaceConflicts(workspaceID: WorkspaceID) throws -> [WorkspaceConflict] {
        try dbWriter.read { db in
            let rows = try Row.fetchAll(db, sql: """
            SELECT wc.workspace_id, wc.page_id, wc.base_version_id,
                   wc.main_version_id, wc.ws_version_id, wc.created_at,
                   wr.version_id AS current_workspace_version_id
            FROM workspace_conflicts wc
            LEFT JOIN workspace_refs wr
              ON wr.workspace_id = wc.workspace_id
             AND wr.kind = 'page-content'
             AND wr.owner_id = wc.page_id
            WHERE wc.workspace_id = ?;
            """, arguments: [workspaceID.rawValue])
            return rows.map { row in
                let rawTarget: String = row["ws_version_id"]
                let currentWorkspaceVersionID: String? = row["current_workspace_version_id"]
                let target: WorkspaceConflict.Target = currentWorkspaceVersionID == nil
                    ? .stagedBlob(rawTarget)
                    : .pageVersion(PageVersionID(rawValue: rawTarget))
                return WorkspaceConflict(
                    workspaceID: WorkspaceID(rawValue: row["workspace_id"]),
                    pageID: PageID(rawValue: row["page_id"]),
                    baseVersionID: (row["base_version_id"] as String?).map(PageVersionID.init(rawValue:)),
                    mainVersionID: (row["main_version_id"] as String?).map(PageVersionID.init(rawValue:)),
                    workspaceTarget: target,
                    createdAt: Date(timeIntervalSince1970: row["created_at"]))
            }
        }
    }


    /// The body of one version, or nil when the version is gone. A page
    /// deleted on main cascades its versions away (the page_versions FK), so
    /// a parked conflict's base and staged proposal can be unrecoverable;
    /// the review surfaces them as absent/empty instead of failing the whole
    /// review — the KeepCurrent arm never reads the texts.
    private func optionalVersionBody(db: Database, versionID: PageVersionID) -> String? {
        do {
            return try self.fetchVersionBody(db: db, versionID: versionID)
        } catch {
            DebugLog.store(
                "conflict review: version \(versionID.rawValue) unreadable (deleted on main?): \(error)")
            return nil
        }
    }

    /// Whether one page conflict's recorded main version is still main's
    /// current head — the wire's stale-review precheck (contract § Outcomes:
    /// a token mismatch "caused by an edit on main" between the client's
    /// review and the commit is `REASON_CONFLICT_CHANGED`). False when main
    /// moved, appeared, or was deleted after the conflict was recorded; true
    /// when the target has no unresolved conflict (the caller surfaces its
    /// own review-missing failure). The KeepCurrent arm deliberately skips
    /// this check: dropping the proposal is safe however main moved, and
    /// keep_current holds when current is absent (§ Resolving).
    public func workspacePageConflictMatchesRecordedMain(
        workspaceID: WorkspaceID, pageID: PageID
    ) throws -> Bool {
        try dbWriter.read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT c.main_version_id FROM workspace_conflicts c
                JOIN workspaces w ON w.id = c.workspace_id AND w.status = 'conflicted'
                WHERE c.workspace_id = ? AND c.page_id = ?;
                """, arguments: [workspaceID.rawValue, pageID.rawValue])
            guard let row else {
                // No parked conflict for the target: let the caller surface
                // its own review-missing failure.
                return true
            }
            let recorded: String? = row["main_version_id"]
            let current = try Self.pageHeadVersionIDLocked(pageID: pageID, on: db)?.rawValue
            return recorded == current
        }
    }

    /// Whether the index conflict's recorded main index version is still
    /// main's current `wiki_index.version` — the wire's stale-review precheck
    /// for the index target (contract § Outcomes: a mismatch "caused by an
    /// edit on main" between the client's review and the commit is
    /// `REASON_CONFLICT_CHANGED`). Fail closed: only NULL equals NULL, so a
    /// pre-v62 row (recorded NULL) against a main that has an index — or any
    /// other inequality — is drift. True when the target has no parked index
    /// conflict (the caller surfaces its own review-missing failure). The
    /// KeepCurrent arm deliberately skips this check.
    public func workspaceIndexConflictMatchesRecordedMain(
        workspaceID: WorkspaceID
    ) throws -> Bool {
        try dbWriter.read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT c.main_index_version FROM workspace_index_conflicts c
                JOIN workspaces w ON w.id = c.workspace_id AND w.status = 'conflicted'
                WHERE c.workspace_id = ?;
                """, arguments: [workspaceID.rawValue])
            guard let row else {
                // No parked index conflict for the target: let the caller
                // surface its own review-missing failure.
                return true
            }
            let recorded: Int64? = row["main_index_version"]
            let current = try Self.workspaceMainIndex(on: db).version
            switch (recorded, current) {
            case (nil, nil):
                return true
            case (let recordedVersion?, let currentVersion?):
                return recordedVersion == currentVersion
            default:
                return false
            }
        }
    }

    public func workspaceConflictReviews(workspaceID: WorkspaceID) throws -> [WorkspaceConflictReview] {
        try dbWriter.read { db in
            var reviews = try String.fetchAll(db, sql: """
                SELECT page_id FROM workspace_conflicts WHERE workspace_id = ? ORDER BY page_id;
                """, arguments: [workspaceID.rawValue]).compactMap { rawID in
                try self.workspaceConflictReview(on: db, workspaceID: workspaceID, pageID: PageID(rawValue: rawID))
            }
            if let index = try self.workspaceConflictReview(on: db, workspaceID: workspaceID, pageID: nil) {
                reviews.append(index)
            }
            return reviews
        }
    }

    private func workspaceConflictReview(
        on db: Database, workspaceID: WorkspaceID, pageID: PageID?
    ) throws -> WorkspaceConflictReview? {
        let base: String?
        let main: String?
        let proposed: String
        var identity: [String?] = [workspaceID.rawValue, pageID?.rawValue]
        if let pageID {
            guard let row = try Row.fetchOne(db, sql: """
                SELECT c.base_version_id, c.ws_version_id, c.created_at,
                       r.version_id, r.blob_hash, p.version AS main_revision, p.body_markdown
                FROM workspace_conflicts c
                JOIN workspaces w ON w.id = c.workspace_id AND w.status = 'conflicted'
                LEFT JOIN workspace_refs r ON r.workspace_id = c.workspace_id
                    AND r.kind = 'page-content' AND r.owner_id = c.page_id
                LEFT JOIN pages p ON p.id = c.page_id
                WHERE c.workspace_id = ? AND c.page_id = ?;
                """, arguments: [workspaceID.rawValue, pageID.rawValue]) else { return nil }
            let baseID: String? = row["base_version_id"]
            let target: String = row["ws_version_id"]
            let workspaceVersion: String? = row["version_id"]
            let stagedBlob: String? = row["blob_hash"]
            guard (workspaceVersion ?? stagedBlob) == target else {
                throw WikiStoreError.unexpected("Workspace page proposal changed; cannot review the conflict")
            }
            base = baseID.flatMap {
                self.optionalVersionBody(db: db, versionID: PageVersionID(rawValue: $0))
            }
            main = row["body_markdown"]
            if let workspaceVersion {
                // A page deleted on main cascades its versions away (the
                // page_versions FK), so the staged proposal can be gone; the
                // review surfaces it as an empty text instead of failing the
                // whole review — the KeepCurrent arm never reads the texts.
                proposed = self.optionalVersionBody(
                    db: db, versionID: PageVersionID(rawValue: workspaceVersion)) ?? ""
            } else {
                guard let data = try Data.fetchOne(db, sql: "SELECT content FROM blobs WHERE hash = ?;",
                                                  arguments: [target]) else {
                    throw WikiStoreError.unexpected("Missing staged body for workspace page \(pageID)")
                }
                proposed = String(decoding: data, as: UTF8.self)
            }
            let currentHead = try Self.pageHeadVersionIDLocked(pageID: pageID, on: db)
            let mainRevision: Int64? = row["main_revision"]
            let createdAt: Double = row["created_at"]
            identity += [baseID, target, currentHead?.rawValue, mainRevision.map { String($0) }, String(createdAt)]
        } else {
            guard let row = try Row.fetchOne(db, sql: """
                SELECT w.index_body, w.index_base_version
                FROM workspace_index_conflicts c JOIN workspaces w ON w.id = c.workspace_id
                WHERE w.id = ? AND w.status = 'conflicted';
                """, arguments: [workspaceID.rawValue]) else { return nil }
            let currentIndex = try Self.workspaceMainIndex(on: db)
            base = row["index_base_version"]
            main = currentIndex.body
            proposed = row["index_body"]
            identity.append(currentIndex.version.map { String($0) })
        }
        identity += [base, main, proposed]
        let revision = portableSHA256(try JSONEncoder().encode(identity))
            .map { String(format: "%02x", $0) }.joined()
        return WorkspaceConflictReview(pageID: pageID, base: base, main: main, proposed: proposed, revision: revision)
    }

    public func resolveWorkspaceConflict(
        workspaceID: WorkspaceID, pageID: PageID?, body: String, revision: String
    ) throws {
        try resolveWorkspaceConflictLocked(workspaceID: workspaceID, pageID: pageID, body: body, revision: revision)
    }

    public func workspaceResolveConflict(
        workspaceID: WorkspaceID, pageID: PageID, body: String
    ) throws {
        try resolveWorkspaceConflictLocked(workspaceID: workspaceID, pageID: pageID, body: body, revision: nil)
    }

    // No event: resolutions only update the workspace; main changes at merge.
    private func resolveWorkspaceConflictLocked(
        workspaceID: WorkspaceID, pageID: PageID?, body: String, revision: String?
    ) throws {
        try mutate(event: { _ in nil }) { db in
            guard let review = try self.workspaceConflictReview(on: db, workspaceID: workspaceID, pageID: pageID) else {
                throw WikiStoreError.unexpected("Workspace conflict no longer exists")
            }
            if let revision, review.revision != revision {
                throw WikiStoreError.unexpected("Workspace conflict changed; review it again before resolving")
            }
            guard let pageID else {
                try db.execute(sql: """
                    UPDATE workspaces SET index_body = ?, index_base_version = ?, updated_at = ? WHERE id = ?;
                    """, arguments: [body, review.main, Date().timeIntervalSince1970, workspaceID.rawValue])
                try db.execute(sql: "DELETE FROM workspace_index_conflicts WHERE workspace_id = ?;",
                               arguments: [workspaceID.rawValue])
                return
            }
            let mainHead = try Self.pageHeadVersionIDLocked(pageID: pageID, on: db)
            if revision == nil {
                let unchanged = try Int.fetchOne(db, sql: """
                    SELECT 1 FROM workspace_conflicts c
                    JOIN pages p ON p.id = c.page_id
                    JOIN page_versions v ON v.id = c.main_version_id
                    WHERE c.workspace_id = ? AND c.page_id = ? AND c.main_version_id = ?
                      AND p.updated_at <= c.created_at AND v.saved_at <= c.created_at;
                    """, arguments: [workspaceID.rawValue, pageID.rawValue, mainHead?.rawValue]) != nil
                guard unchanged else {
                    throw WikiStoreError.unexpected("Main changed; use a fresh workspace conflict review to resolve")
                }
            }
            let bodyData = Data(body.utf8)
            let hash = portableSHA256( bodyData)
                .map { String(format: "%02x", $0) }.joined()
            let now = Date()
            let nowTS = now.timeIntervalSince1970

            // New workspace version (parent = workspace's current head).
            let wsHead = try Self.workspacePageVersionLocked(
                workspaceID: workspaceID, pageID: pageID, on: db)
            guard let mainHead, let title = try String.fetchOne(
                db, sql: "SELECT title FROM pages WHERE id = ?;", arguments: [pageID.rawValue]
            ) else {
                throw WikiStoreError.unexpected("Cannot resolve a page conflict without a main page and version")
            }
            let resolvedSources: [PageVersionSourceInput]
            if let wsHead {
                resolvedSources = try self.unionPageVersionSourceInputs([mainHead, wsHead], on: db)
            } else {
                let staged = try self.workspaceRefSourceInputs(workspaceID: workspaceID, pageID: pageID, on: db)
                let main = try self.pageVersionSourceInputs(versionID: mainHead, on: db)
                resolvedSources = Array(Set(staged + main))
            }
            let agentID = try self.workspaceVersionAgentID(db: db, pageID: pageID)
            _ = try self.createPageVersionWithProvenance(on: db, request: .init(
                pageID: pageID, head: wsHead, mergeParentID: nil, title: title,
                body: body, bodyData: bodyData, hash: hash,
                activityAgent: .existingAgentID(agentID), activityKind: "resolve",
                now: now, nowTS: nowTS, provenance: resolvedSources,
                publication: .workspaceResolve(workspaceID: workspaceID, mainHead: mainHead)
            ))

            // 5. Delete the conflict row for this page.
            try db.execute(sql: """
            DELETE FROM workspace_conflicts WHERE workspace_id = ? AND page_id = ?;
            """, arguments: [workspaceID.rawValue, pageID.rawValue])
        }
    }


    public func workspaceRetryMerge(workspaceID: WorkspaceID) throws {
        _ = try mergeWorkspace(workspaceID: workspaceID, from: .conflicted)
    }

    /// Withdraw one conflict target from a workspace — the contract's
    /// KeepCurrent resolution (§ Publication: "A target resolved with
    /// `KeepCurrent` commits no version and is absent"). The PROPOSAL is
    /// dropped: the staged page ref (and for the index, the staged body) is
    /// removed, so the merge never touches that target — it commits no
    /// version and is absent from the merged set. Same revalidation as the
    /// resolve write: the review token must still match, so an edit on main
    /// between review and withdraw fails instead of withdrawing.
    ///
    /// No event: withdrawals only update the workspace; main changes (never,
    /// for a withdrawn target) at merge — the same convention as the resolve
    /// write.
    public func workspaceWithdrawConflict(
        workspaceID: WorkspaceID, pageID: PageID?, revision: String
    ) throws {
        try mutate(event: { _ in nil }) { db in
            guard let review = try self.workspaceConflictReview(
                on: db, workspaceID: workspaceID, pageID: pageID) else {
                throw WikiStoreError.unexpected("Workspace conflict no longer exists")
            }
            guard review.revision == revision else {
                throw WikiStoreError.unexpected(
                    "Workspace conflict changed; review it again before withdrawing")
            }
            if let pageID {
                try db.execute(
                    sql: "DELETE FROM workspace_conflicts WHERE workspace_id = ? AND page_id = ?;",
                    arguments: [workspaceID.rawValue, pageID.rawValue])
                try db.execute(
                    sql: "DELETE FROM workspace_refs WHERE workspace_id = ? AND owner_id = ?;",
                    arguments: [workspaceID.rawValue, pageID.rawValue])
            } else {
                try db.execute(
                    sql: """
                    UPDATE workspaces SET index_body = NULL, index_base_version = NULL, updated_at = ?
                    WHERE id = ?;
                    """,
                    arguments: [Date().timeIntervalSince1970, workspaceID.rawValue])
                try db.execute(
                    sql: "DELETE FROM workspace_index_conflicts WHERE workspace_id = ?;",
                    arguments: [workspaceID.rawValue])
            }
        }
    }

    /// Re-merge a conflicted workspace after its resolutions (the
    /// `wiki.api.v1` ResolveJobConflict republish — no new agent run) and
    /// return the ids of the pages the merge committed. The SAME merge path
    /// as ``workspaceRetryMerge``; the returned set is what the job's
    /// publication record lists.
    public func workspaceRetryMergeReturningIDs(workspaceID: WorkspaceID) throws -> [String] {
        try mergeWorkspace(workspaceID: workspaceID, from: .conflicted).pageIDs
    }


    public func reapStaleWorkspaces(ttl: TimeInterval) throws -> Int {
        try mutate(event: { count in
            count > 0 ? self.localEvent(.page, id: "workspace-reap", change: .updated) : nil
        }) { db in
            let cutoff = Date().timeIntervalSince1970 - ttl
            // Select stale open workspace IDs.
            let staleIDs = try String.fetchAll(
                db,
                sql: """
                    SELECT id FROM workspaces WHERE status = 'open' AND updated_at < ?
                    AND NOT EXISTS (SELECT 1 FROM ingestion_workspaces WHERE workspace_id = workspaces.id);
                    """,
                arguments: [cutoff]
            )
            // Delete refs + conflicts, then mark abandoned (mirrors
            // SQLiteWikiStore.reapStaleWorkspaces — the refs are the staging
            // rows, which must not survive a reap).
            for rawID in staleIDs {
                let id = WorkspaceID(rawValue: rawID)
                try db.execute(sql: "DELETE FROM workspace_refs WHERE workspace_id = ?;",
                               arguments: [id.rawValue])
                try db.execute(sql: "DELETE FROM workspace_conflicts WHERE workspace_id = ?;",
                               arguments: [id.rawValue])
                // staleIDs are all '.open' (the SELECT filters on status='open'),
                // so the transition is .open → .abandoned.
                try self.transitionWorkspace(
                    on: db, id: id, to: .abandoned, allowedFrom: [.open]
                )
            }
            return staleIDs.count
        }
    }

    // MARK: - WikiStore protocol: System prompt + log + wiki index

    public func getSystemPrompt() throws -> SystemPrompt {
        // The system_prompt table was removed in v42. Always return the compiled
        // default. The version is a stable hash of the body so the changeToken
        // advances when the compiled prompt changes.
        let version = Int64(SystemPrompt.defaultBody.hashValue & 0x7FFFFFFF)
        return SystemPrompt(body: SystemPrompt.defaultBody,
                            updatedAt: Date(timeIntervalSince1970: 0), version: Int(version))
    }

    public func updateSystemPrompt(body: String) throws {
        // The system_prompt table was removed in v42. This method is a no-op.
        // The system prompt is now read-only, always sourced from the compiled
        // SystemPrompt.defaultBody.
    }

    public func appendLog(kind: LogEntry.Kind, title: String, note: String?) throws -> LogEntry {
        try mutate(event: { entry in
            self.localEvent(.log, id: entry.id.rawValue, change: .created)
        }) { db in
            let id = PageID(rawValue: ULID.generate())
            let now = Date()
            try db.execute(sql: """
            INSERT INTO log (id, ts, kind, title, note)
            VALUES (?, ?, ?, ?, ?);
            """, arguments: [id.rawValue, now.timeIntervalSince1970,
                            kind.rawValue, title, note])
            return LogEntry(id: id, timestamp: now, kind: kind, title: title, note: note)
        }
    }

    public func recentLogEntries(limit: Int) throws -> [LogEntry] {
        guard limit > 0 else { return [] }
        return try dbWriter.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT id, ts, kind, title, note FROM log ORDER BY ts DESC, rowid DESC LIMIT ?;",
                arguments: [limit]
            )
            // newest-first query → reverse to chronological for the tail.
            return rows.reversed().map { row in
                let note: String? = row["note"]
                let kindRaw: String = row["kind"]
                return LogEntry(
                    id: PageID(rawValue: row["id"]),
                    timestamp: Date(timeIntervalSince1970: row["ts"]),
                    kind: LogEntry.Kind(rawValue: kindRaw) ?? .ingest,
                    title: row["title"],
                    note: note
                )
            }
        }
    }

    public func getWikiIndex() throws -> WikiIndex {
        try dbWriter.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT body_markdown, updated_at, version FROM wiki_index WHERE id = 1;"
            ) else {
                return WikiIndex(body: WikiIndex.defaultBody,
                                 updatedAt: Date(timeIntervalSince1970: 0), version: 0)
            }
            return WikiIndex(
                body: row["body_markdown"],
                updatedAt: Date(timeIntervalSince1970: row["updated_at"]),
                version: row["version"]
            )
        }
    }

    public func updateWikiIndex(body: String) throws {
        try mutate(event: { _ in
            self.localEvent(.wikiIndex, id: "wiki-index", change: .updated)
        }) { db in
            try db.execute(sql: """
            INSERT INTO wiki_index (id, body_markdown, updated_at, version)
            VALUES (1, ?, ?, 1)
            ON CONFLICT(id) DO UPDATE SET
                body_markdown = excluded.body_markdown,
                updated_at = excluded.updated_at,
                version = wiki_index.version + 1;
            """, arguments: [body, Date().timeIntervalSince1970])
        }
    }

    // MARK: - WikiStore protocol: Semantic search

    public func storePageChunks(id: PageID, chunks: [Data]) throws {
        try mutate(event: { _ in nil }) { db in
            try db.execute(sql: "DELETE FROM page_chunks WHERE page_id = ?;",
                           arguments: [id.rawValue])
            for (idx, embedding) in chunks.enumerated() {
                try db.execute(sql: """
                INSERT INTO page_chunks (page_id, chunk_idx, embedding)
                VALUES (?, ?, ?);
                """, arguments: [id.rawValue, idx, embedding])
            }
        }
    }

    public func missingPageEmbeddingWork() -> [(id: PageID, text: String)] {
        // Non-throwing — return empty safely when the query fails (e.g.
        // read-only connection on a not-yet-migrated DB).
        do {
            return try dbWriter.read { db in
                let rows = try Row.fetchAll(db, sql: """
                SELECT p.id, p.title || '\n' || p.body_markdown AS text
                FROM pages p
                WHERE NOT EXISTS (
                    SELECT 1 FROM page_chunks WHERE page_id = p.id
                )
                ORDER BY p.id;
                """)
                return rows.map { row in
                    (id: PageID(rawValue: row["id"]), text: row["text"])
                }
            }
        } catch {
            DebugLog.store("GRDBWikiStore.missingPageEmbeddingWork failed: \(error)")
            return []
        }
    }

    public func searchSimilar(query: String, limit: Int, bm25Leg: [WikiPageSummary]?) throws -> [WikiPageSummary] {
        // MiniLM's shared lock held for about 170 ms per chunk in the append
        // incident. A query can still wait on that lock outside the database.
        let embedderAvailable = EmbeddingService.isAvailable
        let queryBlob = embedderAvailable ? EmbeddingService.embeddingBlob(for: query) : nil
        return try dbWriter.read { db in
            let pool = max(limit * 2, limit)
            // --- BM25 leg (Tantivy) ---
            // `bm25Leg` is the sole lexical path after #634 (FTS5 dropped). A
            // nil/empty leg means the caller has no Tantivy index → no BM25
            // results (only the semantic cosine leg below contributes). The
            // rank-fusion contract is unchanged: two legs (BM25 + cosine),
            // one of which may be empty.
            let ftsRows = bm25Leg ?? []

            // --- Semantic (cosine) pass + RRF ---
            // Replaced the prior `MIN(<cosine distance>(embedding, ?)) GROUP BY
            // page_id` SQL scalar with Swift-side dot-product ranking over
            // L2-normalized vectors (issue #628 — vendored C scalar retired).
            // Stored vectors are unit-norm (`Embedder` contract), so dot == cosine.
            // Gated on the embedder being loaded (else there's no query vector).
            if let queryBlob, let queryVec = VectorCosine.decode(queryBlob) {
                DebugLog.store("search[pages]: query=\(query) \(ftsRows.isEmpty ? "no-BM25" : "Tantivy-BM25"), cosine=true")
                // Single query: carry the summary columns + chunk embedding per row.
                // Group by page keeping the best (max-sim) row in Swift — one
                // round-trip, no `IN (...)` re-fetch. `page_chunks` is WITHOUT
                // ROWID; a sequential clustered-index scan is fine at current
                // scale (see `VectorCosine` scale-scope note).
                let rows = try Row.fetchAll(db, sql: """
                    SELECT p.id, p.title, p.updated_at, p.created_at, pc.embedding
                    FROM page_chunks pc
                    JOIN pages p ON p.id = pc.page_id;
                    """)
                var best: [String: (sim: Float, row: Row)] = [:]
                best.reserveCapacity(rows.count)
                for row in rows {
                    let id: String = row["id"]
                    let embedding: Data = row["embedding"]
                    guard let v = VectorCosine.decode(embedding), v.count == queryVec.count else {
                        DebugLog.store("search[pages]: skipped undecodable chunk for \(id)")
                        continue
                    }
                    let sim = VectorCosine.dot(queryVec, v)
                    if sim > (best[id]?.sim ?? -.infinity) { best[id] = (sim, row) }
                }
                let semRows = best
                    .sorted { $0.value.sim > $1.value.sim }
                    .prefix(pool)
                    .map { _, entry in
                        WikiPageSummary(
                            id: PageID(rawValue: entry.row["id"]),
                            title: entry.row["title"],
                            updatedAt: Date(timeIntervalSince1970: entry.row["updated_at"]),
                            createdAt: Date(timeIntervalSince1970: entry.row["created_at"])
                        )
                    }
                return Array(RankFusion.rrf([semRows, ftsRows], id: \.id).prefix(limit))
            }
            let reason = !embedderAvailable ? "embedder-unavailable" : (queryBlob == nil ? "query-vector-unavailable" : "query-vector-invalid")
            DebugLog.store("search[pages]: query=\(query) \(ftsRows.isEmpty ? "no-BM25" : "Tantivy-BM25"), cosine=false reason=\(reason)")
            return Array(ftsRows.prefix(limit))
        }
    }


    public func storeSourceChunks(id: SourceID, chunks: [Data]) throws {
        try mutate(event: { _ in nil }) { db in
            try Self.replaceSourceChunks(id: id, chunks: chunks, on: db)
            // The legacy wire operation carries no input identity.
            try db.execute(sql: """
                UPDATE source_embedding_state
                SET chunk_count = NULL, pending = 1
                WHERE source_id = ?;
                """, arguments: [id.rawValue])
        }
    }

    private static func replaceSourceChunks(id: SourceID, chunks: [Data], on db: Database) throws {
        try db.execute(sql: "DELETE FROM source_chunks WHERE source_id = ?;", arguments: [id.rawValue])
        for (index, embedding) in chunks.enumerated() {
            try db.execute(sql: """
                INSERT INTO source_chunks (source_id, chunk_idx, embedding)
                VALUES (?, ?, ?);
                """, arguments: [id.rawValue, index, embedding])
        }
    }

    public func missingSourceEmbeddingWork() -> [(id: SourceID, text: String)] {
        do {
            return try dbWriter.read { db in
                // Mirrors SQLiteWikiStore: text is the source's title + its
                // processed-markdown HEAD body (title-only when un-extracted).
                // The body is the CAS-resolved HEAD version (`smvHeadBodySQL`),
                // NOT the filename — guards the regression where the embed text
                // silently emptied to just the filename (AC.9a).
                let rows = try Row.fetchAll(db, sql: """
                SELECT s.id, COALESCE(s.display_name, s.filename) AS title,
                       \(Self.smvHeadBodySQL) AS body
                FROM sources s
                \(Self.sourceEmbeddingHeadJoin)
                LEFT JOIN source_chunks sc ON sc.source_id = s.id
                LEFT JOIN source_embedding_state se ON se.source_id = s.id
                WHERE sc.source_id IS NULL AND NOT (
                    se.chunk_count IS 0 AND \(Self.sourceEmbeddingMatchesSQL(model: Self.storedEmbeddingModelSQL))
                )
                ORDER BY s.id;
                """)
                return rows.map { row in
                    let id = SourceID(rawValue: row["id"])
                    let title: String = row["title"]
                    let body: String = row["body"]
                    return (id, body.isEmpty ? title : "\(title)\n\n\(body)")
                }
            }
        } catch {
            DebugLog.store("GRDBWikiStore.missingSourceEmbeddingWork failed: \(error)")
            return []
        }
    }

    public func searchSimilarSources(query: String, limit: Int, bm25Leg: [SourceSummary]?) throws -> [SourceSummary] {
        let embedderAvailable = EmbeddingService.isAvailable
        let queryBlob = embedderAvailable ? EmbeddingService.embeddingBlob(for: query) : nil
        return try searchSimilarSources(
            query: query, queryBlob: queryBlob, limit: limit, bm25Leg: bm25Leg,
            embedderAvailable: embedderAvailable)
    }

    func searchSimilarSources(
        query: String, queryBlob: Data?, limit: Int, bm25Leg: [SourceSummary]?, embedderAvailable: Bool = true
    ) throws -> [SourceSummary] {
        try dbWriter.read { db in
            let pool = max(limit * 2, limit)
            // --- BM25 leg (Tantivy) ---
            // Sole lexical leg post-#634. nil/empty → no BM25 results, only the
            // cosine semantic leg contributes. See `searchSimilar(query:limit:bm25Leg:)`
            // for the full rationale.
            let ftsRows = bm25Leg ?? []

            // --- Semantic (cosine) pass + RRF ---
            // Swift-side dot product (issue #628) over L2-normalized chunk
            // embeddings. Same shape as `searchSimilar` (pages).
            if let queryBlob, let queryVec = VectorCosine.decode(queryBlob) {
                DebugLog.store("search[sources]: query=\(query) \(ftsRows.isEmpty ? "no-BM25" : "Tantivy-BM25"), cosine=true")
                // Single query: carry the 12 summary columns + chunk embedding per
                // row. The explicit column list (NEVER `SELECT s.*`) is the
                // `readSourceSummary(from:)` contract — a regression guard kept
                // from `searchSimilarSourcesNeverSelectsStar`.
                let rows = try Row.fetchAll(db, sql: """
                    SELECT s.id, s.filename, s.ext, s.mime_type, s.byte_size, s.created_at, s.updated_at,
                           s.version, s.external_item_key, s.external_item_title, s.display_name, s.role,
                           sc.embedding
                    FROM source_chunks sc
                    JOIN sources s ON s.id = sc.source_id
                    \(Self.sourceEmbeddingHeadJoin)
                    LEFT JOIN source_embedding_state se ON se.source_id = s.id
                    WHERE se.source_id IS NULL OR \(Self.sourceEmbeddingMatchesSQL(model: Self.storedEmbeddingModelSQL));
                    """)
                var best: [String: (sim: Float, row: Row)] = [:]
                best.reserveCapacity(rows.count)
                for row in rows {
                    let id: String = row["id"]
                    let embedding: Data = row["embedding"]
                    guard let v = VectorCosine.decode(embedding), v.count == queryVec.count else {
                        DebugLog.store("search[sources]: skipped undecodable chunk for \(id)")
                        continue
                    }
                    let sim = VectorCosine.dot(queryVec, v)
                    if sim > (best[id]?.sim ?? -.infinity) { best[id] = (sim, row) }
                }
                let semRows: [SourceSummary] = try best
                    .sorted { $0.value.sim > $1.value.sim }
                    .prefix(pool)
                    .map { _, entry in try Self.readSourceSummary(from: entry.row) }
                return Array(RankFusion.rrf([semRows, ftsRows], id: \.id).prefix(limit))
            }
            let reason = !embedderAvailable ? "embedder-unavailable" : (queryBlob == nil ? "query-vector-unavailable" : "query-vector-invalid")
            DebugLog.store("search[sources]: query=\(query) \(ftsRows.isEmpty ? "no-BM25" : "Tantivy-BM25"), cosine=false reason=\(reason)")
            return Array(ftsRows.prefix(limit))
        }
    }


    // MARK: - WikiStore protocol: Bookmark nodes

    public func listBookmarkNodes() throws -> [BookmarkNode] {
        try dbWriter.read { db in
            let rows = try Row.fetchAll(db, sql: """
            SELECT id, parent_id, position, kind, label, target_id, created_at, updated_at
            FROM bookmark_nodes
            ORDER BY parent_id IS NULL DESC, parent_id, position;
            """)
            return try rows.map { row in
                let id: String = row["id"]
                let kind: String = row["kind"]
                let label: String? = row["label"]
                let targetRawValue: String? = row["target_id"]
                let parentIDRaw: String? = row["parent_id"]
                return BookmarkNode(
                    id: BookmarkID(rawValue: id),
                    parentID: parentIDRaw.map(BookmarkID.init(rawValue:)),
                    position: row["position"],
                    content: try BookmarkNode.content(
                        bookmarkID: BookmarkID(rawValue: id),
                        kindRawValue: kind,
                        label: label,
                        targetRawValue: targetRawValue
                    ),
                    createdAt: Date(timeIntervalSince1970: row["created_at"]),
                    updatedAt: Date(timeIntervalSince1970: row["updated_at"])
                )
            }
        }
    }


    public func createBookmarkNode(
        parentID: BookmarkID?, position: Int,
        content: BookmarkNode.Content
    ) throws -> BookmarkNode {
        try mutate(event: { node in
            self.localEvent(.bookmark, id: node.id.rawValue, change: .created)
        }) { db in
            _ = try BookmarkNode.content(
                bookmarkID: BookmarkID(rawValue: "<new bookmark>"),
                kindRawValue: content.kind.rawValue,
                label: content.label,
                targetRawValue: content.targetRawValue
            )
            let id = BookmarkID(rawValue: ULID.generate())
            let now = Date().timeIntervalSince1970

            // Shift siblings at >= position up by 1 within the same parent.
            // `IS` matches NULL=NULL (unlike `=`), correctly grouping root siblings.
            try db.execute(sql: """
            UPDATE bookmark_nodes SET position = position + 1
            WHERE parent_id IS ? AND position >= ?;
            """, arguments: [parentID?.rawValue as String?, position])

            try db.execute(sql: """
            INSERT INTO bookmark_nodes (id, parent_id, position, kind, label, target_id, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?);
            """, arguments: [
                id.rawValue, parentID?.rawValue as String?, position, content.kind.rawValue,
                content.label as String?, content.targetRawValue as String?, now, now
            ])

            // Defense-in-depth: renumber siblings so positions stay contiguous.
            let parentColumn: String
            let parentArg: String?
            if let parentID {
                parentColumn = "parent_id = ?"
                parentArg = parentID.rawValue
            } else {
                parentColumn = "parent_id IS NULL"
                parentArg = nil
            }
            let sibRows = try Row.fetchAll(
                db,
                sql: "SELECT id FROM bookmark_nodes WHERE \(parentColumn) ORDER BY position ASC;",
                arguments: parentArg.map { [$0] } ?? []
            )
            for (i, row) in sibRows.enumerated() {
                let childID: String = row["id"]
                try db.execute(
                    sql: "UPDATE bookmark_nodes SET position = ? WHERE id = ?;",
                    arguments: [i, childID]
                )
            }

            let stamp = Date(timeIntervalSince1970: now)
            return BookmarkNode(
                id: id, parentID: parentID, position: position, content: content,
                createdAt: stamp, updatedAt: stamp
            )
        }
    }


    public func renameBookmarkFolder(id: BookmarkID, to label: String) throws {
        try mutate(event: { _ in
            self.localEvent(.bookmark, id: id.rawValue, change: .updated)
        }) { db in
            guard !label.isEmpty else {
                throw WikiStoreError.invalidBookmarkRow(id: id.rawValue, reason: "folder requires a non-empty label")
            }
            let now = Date().timeIntervalSince1970
            try db.execute(sql: """
            UPDATE bookmark_nodes SET label = ?, updated_at = ? WHERE id = ? AND kind = ?;
            """, arguments: [label, now, id.rawValue, BookmarkNodeKind.folder.rawValue])
            guard db.changesCount == 1 else {
                throw WikiStoreError.invalidBookmarkRow(id: id.rawValue, reason: "only folders can be renamed")
            }
        }
    }

    public func retargetBookmarkNode(id: BookmarkID, to content: BookmarkNode.Content) throws {
        try mutate(event: { _ in
            self.localEvent(.bookmark, id: id.rawValue, change: .updated)
        }) { db in
            guard content.kind != .folder else {
                throw WikiStoreError.invalidBookmarkRow(id: id.rawValue, reason: "folders cannot be retargeted")
            }
            let existingKindRawValue = try String.fetchOne(
                db,
                sql: "SELECT kind FROM bookmark_nodes WHERE id = ?;",
                arguments: [id.rawValue]
            )
            guard let existingKindRawValue else {
                throw WikiStoreError.invalidBookmarkRow(id: id.rawValue, reason: "bookmark node does not exist")
            }
            guard let existingKind = BookmarkNodeKind(rawValue: existingKindRawValue) else {
                throw WikiStoreError.invalidBookmarkRow(id: id.rawValue, reason: "unknown kind '\(existingKindRawValue)'")
            }
            guard existingKind != .folder else {
                throw WikiStoreError.invalidBookmarkRow(id: id.rawValue, reason: "folders cannot be retargeted")
            }
            let targetRawValue = try validatedReferenceTarget(
                db: db,
                bookmarkID: id,
                content: content
            )
            let now = Date().timeIntervalSince1970
            try db.execute(sql: """
            UPDATE bookmark_nodes
            SET kind = ?, label = NULL, target_id = ?, updated_at = ?
            WHERE id = ?;
            """, arguments: [
                content.kind.rawValue,
                targetRawValue,
                now,
                id.rawValue,
            ])
            guard db.changesCount == 1 else {
                throw WikiStoreError.unexpected("retargetBookmarkNode updated \(db.changesCount) rows for \(id.rawValue)")
            }
        }
    }

    private func validatedReferenceTarget(
        db: Database,
        bookmarkID: BookmarkID,
        content: BookmarkNode.Content
    ) throws -> String {
        switch content {
        case .folder:
            throw WikiStoreError.invalidBookmarkRow(id: bookmarkID.rawValue, reason: "folders cannot be retargeted")
        case .page(let id):
            return try validatedTargetRawValue(
                db: db,
                bookmarkID: bookmarkID,
                rawValue: id.rawValue,
                referenceName: "page reference",
                existenceQuery: "SELECT 1 FROM pages WHERE id = ?;",
                missingReason: "page target does not exist"
            )
        case .source(let id):
            return try validatedTargetRawValue(
                db: db,
                bookmarkID: bookmarkID,
                rawValue: id.rawValue,
                referenceName: "source reference",
                existenceQuery: "SELECT 1 FROM sources WHERE id = ?;",
                missingReason: "source target does not exist"
            )
        case .chat(let id):
            return try validatedTargetRawValue(
                db: db,
                bookmarkID: bookmarkID,
                rawValue: id.rawValue,
                referenceName: "chat reference",
                existenceQuery: "SELECT 1 FROM chats WHERE id = ?;",
                missingReason: "chat target does not exist"
            )
        }
    }

    private func validatedTargetRawValue(
        db: Database,
        bookmarkID: BookmarkID,
        rawValue: String,
        referenceName: String,
        existenceQuery: String,
        missingReason: String
    ) throws -> String {
        guard rawValue.isEmpty == false else {
            throw WikiStoreError.invalidBookmarkRow(
                id: bookmarkID.rawValue,
                reason: "\(referenceName) requires a non-empty target_id"
            )
        }
        let exists = try Int.fetchOne(db, sql: existenceQuery, arguments: [rawValue]) != nil
        guard exists else {
            throw WikiStoreError.invalidBookmarkRow(
                id: bookmarkID.rawValue,
                reason: missingReason
            )
        }
        return rawValue
    }


    public func deleteBookmarkNode(id: BookmarkID) throws {
        try mutate(event: { _ in
            self.localEvent(.bookmark, id: id.rawValue, change: .deleted)
        }) { db in
            // Capture the parent for sibling renumbering after the delete.
            let oldParent: String? = try String.fetchOne(
                db,
                sql: "SELECT parent_id FROM bookmark_nodes WHERE id = ?;",
                arguments: [id.rawValue]
            )
            try db.execute(
                sql: "DELETE FROM bookmark_nodes WHERE id = ?;",
                arguments: [id.rawValue]
            )
            // Renumber old siblings to be contiguous (shared with the
            // protected deletion's batch cleanup).
            try Self.renumberBookmarkSiblings(parentID: oldParent, on: db)
        }
    }


    public func moveBookmarkNode(id: BookmarkID, toParentID: BookmarkID?, position: Int) throws {
        try mutate(event: { _ in
            self.localEvent(.bookmark, id: id.rawValue, change: .updated)
        }) { db in
            // Read the node's current parent.
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT parent_id, position FROM bookmark_nodes WHERE id = ?;",
                arguments: [id.rawValue]
            ) else {
                throw WikiStoreError.unexpected("moveBookmarkNode: node \(id.rawValue) not found")
            }
            let oldParent: String? = row["parent_id"]

            // Cycle prevention: reject moving a node into itself or any of its
            // descendants. Walk up the parent chain from toParentID — if we
            // encounter `id`, it's a descendant (or the node itself).
            if let toParentID {
                var ancestor: String? = toParentID.rawValue
                while let current = ancestor {
                    if current == id.rawValue {
                        throw WikiStoreError.unexpected(
                            "moveBookmarkNode: cannot move \(id.rawValue) into its own descendant \(toParentID.rawValue)"
                        )
                    }
                    ancestor = try String.fetchOne(
                        db,
                        sql: "SELECT parent_id FROM bookmark_nodes WHERE id = ?;",
                        arguments: [current]
                    )
                }
            }

            let sameParent: Bool
            if let oldParent, let toParentID {
                sameParent = oldParent == toParentID.rawValue
            } else {
                sameParent = oldParent == nil && toParentID == nil
            }

            // Step 1: Shift siblings at >= position up by 1 in the NEW parent
            // (excluding the moving node itself, to avoid ambiguous ties).
            try db.execute(sql: """
            UPDATE bookmark_nodes SET position = position + 1
            WHERE parent_id IS ? AND position >= ? AND id != ?;
            """, arguments: [toParentID?.rawValue as String?, position, id.rawValue])

            // Step 2: Update the node's parent + position.
            try db.execute(sql: """
            UPDATE bookmark_nodes SET parent_id = ?, position = ? WHERE id = ?;
            """, arguments: [toParentID?.rawValue as String?, position, id.rawValue])

            // Step 2b: A move to a NEW parent bumps updated_at; a pure same-parent
            // reorder does NOT (organizing siblings shouldn't reshuffle the recency view).
            if !sameParent {
                try db.execute(sql: """
                UPDATE bookmark_nodes SET updated_at = ? WHERE id = ?;
                """, arguments: [Date().timeIntervalSince1970, id.rawValue])
            }

            // Step 3: Renumber siblings on both old and new parent (or root).
            for parent in [toParentID?.rawValue, sameParent ? nil : oldParent].compactMap({ $0 }) {
                let sibRows = try Row.fetchAll(
                    db,
                    sql: "SELECT id FROM bookmark_nodes WHERE parent_id = ? ORDER BY position ASC;",
                    arguments: [parent]
                )
                for (i, sibRow) in sibRows.enumerated() {
                    let childID: String = sibRow["id"]
                    try db.execute(
                        sql: "UPDATE bookmark_nodes SET position = ? WHERE id = ?;",
                        arguments: [i, childID]
                    )
                }
            }
            // Renumber root siblings if either old or new parent is root.
            for renumberRoot in [toParentID == nil, !sameParent && oldParent == nil] {
                guard renumberRoot else { continue }
                let sibRows = try Row.fetchAll(
                    db,
                    sql: "SELECT id FROM bookmark_nodes WHERE parent_id IS NULL ORDER BY position ASC;"
                )
                for (i, sibRow) in sibRows.enumerated() {
                    let childID: String = sibRow["id"]
                    try db.execute(
                        sql: "UPDATE bookmark_nodes SET position = ? WHERE id = ?;",
                        arguments: [i, childID]
                    )
                }
            }
        }
    }


    // MARK: - WikiStore protocol: Persisted chats

    public func createChat(kind: ChatKind, title: String) throws -> ChatSummary {
        try createChat(
            kind: kind, title: title,
            modelProviderId: nil, modelId: nil,
            configuredThinkingOptionID: nil, effectiveThinkingOptionID: nil)
    }

    public func createChat(
        kind: ChatKind, title: String,
        modelProviderId: ProviderID?, modelId: ModelID?,
        configuredThinkingOptionID: ChatConfigurationValueID? = nil,
        effectiveThinkingOptionID: ChatConfigurationValueID? = nil
    ) throws -> ChatSummary {
        try mutate(event: { chat in
            self.localEvent(.chat, id: chat.id.rawValue, change: .created)
        }) { db in
            try self.insertChatLocked(
                kind: kind, title: title,
                modelProviderId: modelProviderId, modelId: modelId,
                configuredThinkingOptionID: configuredThinkingOptionID,
                effectiveThinkingOptionID: effectiveThinkingOptionID,
                in: db)
        }
    }

    /// Composed create: persists the chats row AND the ordered attachment
    /// targets in ONE `mutate` savepoint, so the persist-first contract is
    /// atomic — an attachment-insert failure rolls the chat back too. Per the
    /// composition guard (:484-496) the body uses only the non-emitting
    /// `*Locked` helpers; this method is the single emit site.
    public func createChat(
        kind: ChatKind, title: String, attachments: [ChatAttachmentTarget]
    ) throws -> ChatSummary {
        try mutate(event: { chat in
            self.localEvent(.chat, id: chat.id.rawValue, change: .created)
        }) { db in
            let chat = try self.insertChatLocked(
                kind: kind, title: title,
                modelProviderId: nil, modelId: nil,
                configuredThinkingOptionID: nil,
                effectiveThinkingOptionID: nil,
                in: db)
            try Self.insertChatAttachmentsLocked(
                chatID: chat.id, targets: attachments, in: db)
            return chat
        }
    }

    /// Replaces a chat's whole attachment-target set, ordered. The chat must
    /// exist. One savepoint; one `.chat`/`.updated` event post-commit.
    public func setChatAttachments(
        chatID: ChatID, targets: [ChatAttachmentTarget]
    ) throws {
        try mutate(event: { _ in
            self.localEvent(.chat, id: chatID.rawValue, change: .updated)
        }) { db in
            let exists = try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM chats WHERE id = ?;",
                arguments: [chatID.rawValue]
            ) ?? 0
            guard exists != 0 else {
                throw WikiStoreError.chatNotFound(chatID)
            }
            try Self.insertChatAttachmentsLocked(
                chatID: chatID, targets: targets, in: db)
        }
    }

    /// Non-emitting helper (never wraps `mutate`): the DELETE + ordered INSERT
    /// for one chat's attachment set. Runs inside the caller's savepoint.
    private static func insertChatAttachmentsLocked(
        chatID: ChatID, targets: [ChatAttachmentTarget], in db: Database
    ) throws {
        try db.execute(
            sql: "DELETE FROM chat_attachments WHERE chat_id = ?;",
            arguments: [chatID.rawValue])
        for (position, target) in targets.enumerated() {
            try db.execute(sql: """
            INSERT INTO chat_attachments (chat_id, kind, raw_id, position)
            VALUES (?, ?, ?, ?);
            """, arguments: [
                chatID.rawValue, target.kindTag, target.rawID, position
            ])
        }
    }

    /// The ordered attachment targets for one chat. Empty for a chat with no
    /// persisted chips.
    public func chatAttachments(chatID: ChatID) throws -> [ChatAttachmentTarget] {
        try dbWriter.read { db in
            guard chatsSchemaIsReady(in: db),
                  try db.tableExists("chat_attachments") else { return [] }
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT kind, raw_id FROM chat_attachments
                WHERE chat_id = ? ORDER BY position;
                """,
                arguments: [chatID.rawValue])
            return try rows.map { row in
                let tag: String = row["kind"]
                let rawID: String = row["raw_id"]
                return try ChatAttachmentTarget.decode(
                    kindTag: tag, rawID: rawID)
            }
        }
    }

    /// Non-emitting helper (never wraps `mutate`): inserts the chats row.
    /// Runs inside the caller's savepoint; the caller owns the event.
    private func insertChatLocked(
        kind: ChatKind, title: String,
        modelProviderId: ProviderID?, modelId: ModelID?,
        configuredThinkingOptionID: ChatConfigurationValueID?,
        effectiveThinkingOptionID: ChatConfigurationValueID?,
        in db: Database
    ) throws -> ChatSummary {
        let id = ChatID(rawValue: ULID.generate())
        let now = Date()
        try db.execute(sql: """
        INSERT INTO chats (
            id, kind, title, created_at, updated_at,
            model_provider_id, model_id,
            configured_thinking_option_id, effective_thinking_option_id
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
        """, arguments: [
            id.rawValue, kind.rawValue, title,
            now.timeIntervalSince1970, now.timeIntervalSince1970,
            modelProviderId?.rawValue, modelProviderId == nil ? nil : modelId?.rawValue,
            configuredThinkingOptionID?.rawValue, effectiveThinkingOptionID?.rawValue
        ])
        return ChatSummary(
            id: id, kind: kind, title: title,
            createdAt: now, updatedAt: now, messageCount: 0,
            modelProviderId: modelProviderId,
            modelId: modelProviderId == nil ? nil : modelId,
            configuredThinkingOptionID: configuredThinkingOptionID,
            effectiveThinkingOptionID: effectiveThinkingOptionID
        )
    }


    public func appendChatMessages(chatID: ChatID, events: [AgentEvent]) throws -> [ChatMessage] {
        guard !events.isEmpty else { return [] }
        return try mutate(event: { _ in
            self.localEvent(.chat, id: chatID.rawValue, change: .updated)
        }) { db in
            // Existence check.
            let exists = try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM chats WHERE id = ?;",
                arguments: [chatID.rawValue]
            ) ?? 0
            guard exists != 0 else {
                throw WikiStoreError.chatNotFound(chatID)
            }

            // Dense per-chat seq, continuing from the current max (-1 when empty
            // so the first row lands at 0).
            let maxSeq = try Int.fetchOne(
                db,
                sql: "SELECT COALESCE(MAX(seq), -1) FROM chat_messages WHERE chat_id = ?;",
                arguments: [chatID.rawValue]
            ) ?? -1
            var nextSeq = maxSeq + 1

            let now = Date()
            let encoder = JSONEncoder()
            var inserted: [ChatMessage] = []
            for event in events {
                let json = String(data: try encoder.encode(event), encoding: .utf8) ?? "{}"
                let messageID = PageID(rawValue: ULID.generate())
                try db.execute(sql: """
                INSERT INTO chat_messages (id, chat_id, seq, role, event_json, text, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?);
                """, arguments: [
                    messageID.rawValue, chatID.rawValue, nextSeq,
                    event.chatRole, json, event.plainText, now.timeIntervalSince1970
                ])
                inserted.append(ChatMessage(
                    id: messageID, chatID: chatID, seq: nextSeq, event: event, createdAt: now
                ))
                nextSeq += 1
            }

            try db.execute(sql: """
            UPDATE chats SET updated_at = ? WHERE id = ?;
            """, arguments: [now.timeIntervalSince1970, chatID.rawValue])

            // Keep the chat FTS sidecar fresh (title + concatenated message body).
            // Best-effort, inside the same transaction so the FTS index never lags.
            do {
                if let titleRow = try Row.fetchOne(
                    db,
                    sql: "SELECT title FROM chats WHERE id = ?;",
                    arguments: [chatID.rawValue]
                ) {
                    let title: String = titleRow["title"]
                    let body: String = (try String.fetchOne(
                        db,
                        sql: "SELECT COALESCE(GROUP_CONCAT(text, '\n'), '') FROM chat_messages WHERE chat_id = ?;",
                        arguments: [chatID.rawValue]
                    )) ?? ""
                    try db.execute(sql: """
                    INSERT OR REPLACE INTO chat_search (chat_id, title, body) VALUES (?, ?, ?);
                    """, arguments: [chatID.rawValue, title, body])
                }
            } catch {
                DebugLog.store("upsertChatSearch[\(chatID.rawValue)] failed — \(error)")
            }

            // NOTE: eager re-embed omitted — GRDB store uses lazy embedding via
            // missingChatEmbeddingWork + storeChatChunks (matching the source
            // embedding design). New messages are picked up by the next backfill.
            return inserted
        }
    }


    /// Upsert a streaming assistant row under a stable draft handle (#826).
    /// First call INSERTs (assigns the next seq, is_draft=1); subsequent calls
    /// UPDATE the same row's `event_json`/`text` in place (is_draft unchanged).
    /// `isDraft=false` finalizes (turn complete): sets `is_draft=0` AND bumps
    /// `chats.updated_at` + refreshes the chat_search FTS sidecar. Per C6,
    /// draft checkpoints (isDraft=true) do NOT bump `updated_at` so the chat
    /// list doesn't re-sort every ~2s during generation.
    ///
    /// Manual SELECT/INSERT/UPDATE inside `mutate()` (C5 — matches existing
    /// `appendChatMessages` style). Idempotent: re-checkpointing the same
    /// content is a no-op UPDATE. Throws `.notFound` if `chatID` has no row.
    public func checkpointStreamingMessage(
        chatID: ChatID, handle: String, event: AgentEvent, isDraft: Bool
    ) throws {
        try mutate(event: { _ in
            self.localEvent(.chat, id: chatID.rawValue, change: .updated)
        }) { db in
            // Existence check (mirrors appendChatMessages).
            let exists = try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM chats WHERE id = ?;",
                arguments: [chatID.rawValue]
            ) ?? 0
            guard exists != 0 else {
                throw WikiStoreError.chatNotFound(chatID)
            }

            let now = Date()
            let json = String(data: try JSONEncoder().encode(event), encoding: .utf8) ?? "{}"

            // Does a row with this draft_handle already exist?
            let existingSeq = try Int.fetchOne(
                db,
                sql: "SELECT seq FROM chat_messages WHERE chat_id = ? AND draft_handle = ?;",
                arguments: [chatID.rawValue, handle]
            )

            if let _ = existingSeq {
                // UPDATE in place — keep the original created_at + id + seq.
                try db.execute(sql: """
                UPDATE chat_messages
                SET event_json = ?, text = ?, is_draft = ?
                WHERE chat_id = ? AND draft_handle = ?;
                """, arguments: [
                    json, event.plainText, isDraft ? 1 : 0,
                    chatID.rawValue, handle
                ])
            } else {
                // INSERT — assign the next dense seq (continuing from max).
                let maxSeq = try Int.fetchOne(
                    db,
                    sql: "SELECT COALESCE(MAX(seq), -1) FROM chat_messages WHERE chat_id = ?;",
                    arguments: [chatID.rawValue]
                ) ?? -1
                let nextSeq = maxSeq + 1
                let messageID = PageID(rawValue: ULID.generate())
                try db.execute(sql: """
                INSERT INTO chat_messages (id, chat_id, seq, role, event_json, text, created_at, is_draft, draft_handle)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
                """, arguments: [
                    messageID.rawValue, chatID.rawValue, nextSeq,
                    event.chatRole, json, event.plainText,
                    now.timeIntervalSince1970, isDraft ? 1 : 0, handle
                ])
            }

            // C6: only bump updated_at + refresh chat_search on finalize (not
            // on draft checkpoints) so the chat list doesn't re-sort every ~2s
            // during generation and the FTS sidecar only refreshes on the
            // authoritative final text.
            if !isDraft {
                try db.execute(sql: """
                UPDATE chats SET updated_at = ? WHERE id = ?;
                """, arguments: [now.timeIntervalSince1970, chatID.rawValue])

                do {
                    if let titleRow = try Row.fetchOne(
                        db,
                        sql: "SELECT title FROM chats WHERE id = ?;",
                        arguments: [chatID.rawValue]
                    ) {
                        let title: String = titleRow["title"]
                        let body: String = (try String.fetchOne(
                            db,
                            sql: "SELECT COALESCE(GROUP_CONCAT(text, '\n'), '') FROM chat_messages WHERE chat_id = ?;",
                            arguments: [chatID.rawValue]
                        )) ?? ""
                        try db.execute(sql: """
                        INSERT OR REPLACE INTO chat_search (chat_id, title, body) VALUES (?, ?, ?);
                        """, arguments: [chatID.rawValue, title, body])
                    }
                } catch {
                    DebugLog.store("checkpointStreamingMessage chat_search refresh failed — \(error)")
                }
            }
        }
    }

    /// Finalize any stale draft rows for a chat (C8). Called when a chat is
    /// opened: a draft row left over from an interrupted turn (hard kill)
    /// should no longer be marked as in-progress. Sets `is_draft=0` for all
    /// draft rows belonging to `chatID`. Cheap single UPDATE. Bumps
    /// `chats.updated_at` so the chat list reflects the finalized state.
    public func finalizeStaleDrafts(forChat chatID: ChatID) throws {
        try mutate(event: { _ in
            self.localEvent(.chat, id: chatID.rawValue, change: .updated)
        }) { db in
            try db.execute(sql: """
            UPDATE chat_messages SET is_draft = 0
            WHERE chat_id = ? AND is_draft = 1;
            """, arguments: [chatID.rawValue])
            try db.execute(sql: """
            UPDATE chats SET updated_at = ? WHERE id = ?;
            """, arguments: [Date().timeIntervalSince1970, chatID.rawValue])
        }
    }

    @discardableResult
    public func enqueuePersistedChatTurn(chatID: ChatID, submission: ChatTurnSubmission) throws -> PersistedChatTurn {
        try mutate(event: { _ in
            self.localEvent(.chat, id: chatID.rawValue, change: .updated)
        }) { db in
            let existing = try Row.fetchOne(
                db,
                sql: """
                SELECT chat_id, turn_id, command_id, ordinal, state, user_text, context_refs_json,
                       submitted_at, edited_at, claim_id, claimed_at, provider_submitted_at,
                       provider_session_id, terminal_message, provider_id, model_id, finished_at,
                       input_tokens, output_tokens, thought_tokens, cache_read_tokens,
                       cache_write_tokens, cost_decimal, currency
                FROM chat_turns
                WHERE chat_id = ? AND command_id = ?;
                """,
                arguments: [chatID.rawValue, submission.commandID.rawValue]
            )
            if let existing {
                return try Self.readPersistedChatTurn(from: existing)
            }

            let exists = try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM chats WHERE id = ?;",
                arguments: [chatID.rawValue]
            ) ?? 0
            guard exists != 0 else { throw WikiStoreError.chatNotFound(chatID) }

            let nextOrdinal = (try Int.fetchOne(
                db,
                sql: "SELECT COALESCE(MAX(ordinal), -1) FROM chat_turns WHERE chat_id = ?;",
                arguments: [chatID.rawValue]
            ) ?? -1) + 1
            let refsJSON = String(data: try JSONEncoder().encode(submission.contextReferences), encoding: .utf8) ?? "[]"
            try db.execute(sql: """
            INSERT INTO chat_turns (
                chat_id, turn_id, command_id, ordinal, state, user_text, context_refs_json, submitted_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?);
            """, arguments: [
                chatID.rawValue, submission.turnID.rawValue, submission.commandID.rawValue,
                nextOrdinal, ChatTurnPersistenceState.queued.rawValue, submission.userText,
                refsJSON, submission.submittedAt.timeIntervalSince1970,
            ])
            return PersistedChatTurn(
                chatID: chatID,
                ordinal: nextOrdinal,
                submission: submission,
                editedAt: nil,
                state: .queued,
                claimID: nil,
                claimedAt: nil,
                providerSubmittedAt: nil,
                providerSessionID: nil,
                terminalMessage: nil
            )
        }
    }

    public func listPersistedChatTurns(chatID: ChatID) throws -> [PersistedChatTurn] {
        try dbWriter.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT chat_id, turn_id, command_id, ordinal, state, user_text, context_refs_json,
                       submitted_at, edited_at, claim_id, claimed_at, provider_submitted_at,
                       provider_session_id, terminal_message, provider_id, model_id, finished_at,
                       input_tokens, output_tokens, thought_tokens, cache_read_tokens,
                       cache_write_tokens, cost_decimal, currency
                FROM chat_turns
                WHERE chat_id = ?
                ORDER BY ordinal ASC;
                """,
                arguments: [chatID.rawValue]
            )
            return try rows.map(Self.readPersistedChatTurn)
        }
    }

    @discardableResult
    public func editPersistedChatTurn(
        chatID: ChatID,
        turnID: ChatTurnID,
        userText: String,
        contextReferences: [ChatContextReference],
        editedAt: Date
    ) throws -> PersistedChatTurn {
        try mutate(event: { _ in
            self.localEvent(.chat, id: chatID.rawValue, change: .updated)
        }) { db in
            let refsJSON = String(data: try JSONEncoder().encode(contextReferences), encoding: .utf8) ?? "[]"
            try db.execute(sql: """
            UPDATE chat_turns
            SET user_text = ?, context_refs_json = ?, edited_at = ?
            WHERE chat_id = ? AND turn_id = ? AND state = ?;
            """, arguments: [
                userText, refsJSON, editedAt.timeIntervalSince1970,
                chatID.rawValue, turnID.rawValue, ChatTurnPersistenceState.queued.rawValue,
            ])
            guard db.changesCount > 0 else {
                throw WikiStoreError.unexpected("failed to edit persisted queued turn")
            }
            let row = try Row.fetchOne(
                db,
                sql: """
                SELECT chat_id, turn_id, command_id, ordinal, state, user_text, context_refs_json,
                       submitted_at, edited_at, claim_id, claimed_at, provider_submitted_at,
                       provider_session_id, terminal_message, provider_id, model_id, finished_at,
                       input_tokens, output_tokens, thought_tokens, cache_read_tokens,
                       cache_write_tokens, cost_decimal, currency
                FROM chat_turns WHERE chat_id = ? AND turn_id = ?;
                """,
                arguments: [chatID.rawValue, turnID.rawValue]
            )
            guard let row else {
                throw WikiStoreError.unexpected("failed to reload edited persisted queued turn")
            }
            return try Self.readPersistedChatTurn(from: row)
        }
    }

    @discardableResult
    public func removePersistedQueuedChatTurn(chatID: ChatID, turnID: ChatTurnID) throws -> Bool {
        try mutate(event: { _ in
            self.localEvent(.chat, id: chatID.rawValue, change: .updated)
        }) { db in
            try db.execute(
                sql: "DELETE FROM chat_turns WHERE chat_id = ? AND turn_id = ? AND state = ?;",
                arguments: [chatID.rawValue, turnID.rawValue, ChatTurnPersistenceState.queued.rawValue]
            )
            return db.changesCount > 0
        }
    }

    @discardableResult
    public func cancelUnclaimedPersistedChatTurn(chatID: ChatID, turnID: ChatTurnID) throws -> PersistedChatTurn? {
        let result: (turn: PersistedChatTurn?, didMutate: Bool) = try mutate(event: { result in
            result.didMutate ? self.localEvent(.chat, id: chatID.rawValue, change: .updated) : nil
        }) { db in
            let finishedAt = Date()
            try db.execute(sql: """
            UPDATE chat_turns
            SET state = ?, terminal_message = ?, finished_at = ?
            WHERE chat_id = ? AND turn_id = ? AND state = ? AND claim_id IS NULL;
            """, arguments: [
                ChatTurnPersistenceState.cancelled.rawValue,
                "Cancelled before provider claim",
                finishedAt.timeIntervalSince1970,
                chatID.rawValue,
                turnID.rawValue,
                ChatTurnPersistenceState.queued.rawValue,
            ])
            guard db.changesCount > 0 else { return (nil, false) }
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT chat_id, turn_id, command_id, ordinal, state, user_text, context_refs_json,
                       submitted_at, edited_at, claim_id, claimed_at, provider_submitted_at,
                       provider_session_id, terminal_message, provider_id, model_id, finished_at,
                       input_tokens, output_tokens, thought_tokens, cache_read_tokens,
                       cache_write_tokens, cost_decimal, currency
                FROM chat_turns WHERE chat_id = ? AND turn_id = ?;
                """,
                arguments: [chatID.rawValue, turnID.rawValue]
            ) else {
                throw WikiStoreError.unexpected("failed to reload cancelled persisted turn")
            }
            return (try Self.readPersistedChatTurn(from: row), true)
        }
        return result.turn
    }

    @discardableResult
    public func claimNextPersistedChatTurn(
        chatID: ChatID,
        claimID: ChatTurnClaimID,
        claimedAt: Date
    ) throws -> PersistedChatTurn? {
        try claimNextPersistedChatTurn(
            chatID: chatID,
            claimID: claimID,
            claimedAt: claimedAt,
            providerID: nil,
            modelID: nil
        )
    }

    @discardableResult
    public func claimNextPersistedChatTurn(
        chatID: ChatID,
        claimID: ChatTurnClaimID,
        claimedAt: Date,
        providerID: ProviderID?,
        modelID: ModelID?
    ) throws -> PersistedChatTurn? {
        try mutate(event: { _ in
            self.localEvent(.chat, id: chatID.rawValue, change: .updated)
        }) { db in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT turn_id
                FROM chat_turns
                WHERE chat_id = ? AND state = ?
                ORDER BY ordinal ASC
                LIMIT 1;
                """,
                arguments: [chatID.rawValue, ChatTurnPersistenceState.queued.rawValue]
            ) else {
                return nil
            }
            let turnID: String = row["turn_id"]
            try db.execute(sql: """
            UPDATE chat_turns
            SET state = ?, claim_id = ?, claimed_at = ?, provider_id = ?, model_id = ?
            WHERE chat_id = ? AND turn_id = ? AND state = ?;
            """, arguments: [
                ChatTurnPersistenceState.claimed.rawValue,
                claimID.rawValue,
                claimedAt.timeIntervalSince1970,
                providerID?.rawValue,
                modelID?.rawValue,
                chatID.rawValue,
                turnID,
                ChatTurnPersistenceState.queued.rawValue,
            ])
            guard db.changesCount > 0 else {
                return nil
            }
            let claimed = try Row.fetchOne(
                db,
                sql: """
                SELECT chat_id, turn_id, command_id, ordinal, state, user_text, context_refs_json,
                       submitted_at, edited_at, claim_id, claimed_at, provider_submitted_at,
                       provider_session_id, terminal_message, provider_id, model_id, finished_at,
                       input_tokens, output_tokens, thought_tokens, cache_read_tokens,
                       cache_write_tokens, cost_decimal, currency
                FROM chat_turns WHERE chat_id = ? AND turn_id = ?;
                """,
                arguments: [chatID.rawValue, turnID]
            )
            guard let claimed else {
                throw WikiStoreError.unexpected("failed to reload claimed persisted turn")
            }
            return try Self.readPersistedChatTurn(from: claimed)
        }
    }

    @discardableResult
    public func markPersistedChatTurnProviderSubmitted(
        chatID: ChatID,
        turnID: ChatTurnID,
        claimID: ChatTurnClaimID,
        providerSessionID: AcpSessionID?,
        submittedAt: Date
    ) throws -> PersistedChatTurn {
        try mutate(event: { _ in
            self.localEvent(.chat, id: chatID.rawValue, change: .updated)
        }) { db in
            let existingState = try String.fetchOne(
                db,
                sql: "SELECT state FROM chat_turns WHERE chat_id = ? AND turn_id = ?;",
                arguments: [chatID.rawValue, turnID.rawValue]
            )
            guard let existingState else { throw WikiStoreError.unexpected("persisted turn missing") }
            if existingState == ChatTurnPersistenceState.providerSubmitted.rawValue {
                guard let row = try Row.fetchOne(
                    db,
                    sql: """
                    SELECT chat_id, turn_id, command_id, ordinal, state, user_text, context_refs_json,
                           submitted_at, edited_at, claim_id, claimed_at, provider_submitted_at,
                           provider_session_id, terminal_message, provider_id, model_id, finished_at,
                           input_tokens, output_tokens, thought_tokens, cache_read_tokens,
                           cache_write_tokens, cost_decimal, currency
                    FROM chat_turns WHERE chat_id = ? AND turn_id = ?;
                    """,
                    arguments: [chatID.rawValue, turnID.rawValue]
                ) else {
                    throw WikiStoreError.unexpected("persisted submitted turn missing")
                }
                return try Self.readPersistedChatTurn(from: row)
            }
            try db.execute(sql: """
            UPDATE chat_turns
            SET state = ?, provider_submitted_at = ?, provider_session_id = ?
            WHERE chat_id = ? AND turn_id = ? AND state = ? AND claim_id = ?;
            """, arguments: [
                ChatTurnPersistenceState.providerSubmitted.rawValue,
                submittedAt.timeIntervalSince1970,
                providerSessionID?.rawValue,
                chatID.rawValue,
                turnID.rawValue,
                ChatTurnPersistenceState.claimed.rawValue,
                claimID.rawValue,
            ])
            guard db.changesCount > 0 else {
                throw WikiStoreError.unexpected("failed to mark persisted chat turn submitted")
            }
            let row = try Row.fetchOne(
                db,
                sql: """
                SELECT chat_id, turn_id, command_id, ordinal, state, user_text, context_refs_json,
                       submitted_at, edited_at, claim_id, claimed_at, provider_submitted_at,
                       provider_session_id, terminal_message, provider_id, model_id, finished_at,
                       input_tokens, output_tokens, thought_tokens, cache_read_tokens,
                       cache_write_tokens, cost_decimal, currency
                FROM chat_turns WHERE chat_id = ? AND turn_id = ?;
                """,
                arguments: [chatID.rawValue, turnID.rawValue]
            )
            guard let row else {
                throw WikiStoreError.unexpected("failed to reload submitted persisted turn")
            }
            return try Self.readPersistedChatTurn(from: row)
        }
    }

    @discardableResult
    public func finishPersistedChatTurn(
        chatID: ChatID,
        turnID: ChatTurnID,
        claimID: ChatTurnClaimID,
        state: ChatTurnPersistenceState,
        terminalMessage: String?
    ) throws -> PersistedChatTurn {
        try finishPersistedChatTurn(
            chatID: chatID,
            turnID: turnID,
            claimID: claimID,
            state: state,
            terminalMessage: terminalMessage,
            finishedAt: Date(),
            usage: nil
        )
    }

    @discardableResult
    public func finishPersistedChatTurn(
        chatID: ChatID,
        turnID: ChatTurnID,
        claimID: ChatTurnClaimID,
        state: ChatTurnPersistenceState,
        terminalMessage: String?,
        finishedAt: Date,
        usage: ChatTurnUsageValues?
    ) throws -> PersistedChatTurn {
        guard [.completed, .cancelled, .failed].contains(state) else {
            throw WikiStoreError.unexpected("invalid terminal persisted turn state")
        }
        if failNextTerminalChatTurnWrite {
            failNextTerminalChatTurnWrite = false
            throw WikiStoreError.unexpected("injected terminal chat-turn write failure")
        }
        let result: (turn: PersistedChatTurn, didMutate: Bool) = try mutate(event: { result in
            result.didMutate ? self.localEvent(.chat, id: chatID.rawValue, change: .updated) : nil
        }) { db in
            guard let existing = try Row.fetchOne(
                db,
                sql: """
                SELECT chat_id, turn_id, command_id, ordinal, state, user_text, context_refs_json,
                       submitted_at, edited_at, claim_id, claimed_at, provider_submitted_at,
                       provider_session_id, terminal_message, provider_id, model_id, finished_at,
                       input_tokens, output_tokens, thought_tokens, cache_read_tokens,
                       cache_write_tokens, cost_decimal, currency
                FROM chat_turns WHERE chat_id = ? AND turn_id = ?;
                """,
                arguments: [chatID.rawValue, turnID.rawValue]
            ) else {
                throw WikiStoreError.unexpected("persisted turn missing")
            }
            let existingTurn = try Self.readPersistedChatTurn(from: existing)
            if [.completed, .cancelled, .failed].contains(existingTurn.state) {
                return (existingTurn, false)
            }
            guard existingTurn.claimID == claimID else {
                throw MetadataStoreError.staleChatTurnClaim
            }
            guard [.claimed, .providerSubmitted].contains(existingTurn.state) else {
                throw MetadataStoreError.nonActiveChatTurnState(existingTurn.state)
            }
            let persistedUsage = usage ?? existingTurn.usage
            try Self.validateUsage(persistedUsage)
            try db.execute(sql: """
            UPDATE chat_turns
            SET state = ?, terminal_message = ?, finished_at = ?,
                input_tokens = ?, output_tokens = ?, thought_tokens = ?,
                cache_read_tokens = ?, cache_write_tokens = ?, cost_decimal = ?, currency = ?
            WHERE chat_id = ? AND turn_id = ? AND claim_id = ? AND state IN (?, ?);
            """, arguments: [
                state.rawValue,
                terminalMessage,
                finishedAt.timeIntervalSince1970,
                persistedUsage.inputTokens,
                persistedUsage.outputTokens,
                persistedUsage.thoughtTokens,
                persistedUsage.cacheReadTokens,
                persistedUsage.cacheWriteTokens,
                persistedUsage.cost.map(Self.encodeMetadataDecimal),
                persistedUsage.currency,
                chatID.rawValue,
                turnID.rawValue,
                claimID.rawValue,
                ChatTurnPersistenceState.claimed.rawValue,
                ChatTurnPersistenceState.providerSubmitted.rawValue,
            ])
            guard db.changesCount > 0 else {
                throw WikiStoreError.unexpected("failed to finish persisted chat turn")
            }
            let row = try Row.fetchOne(
                db,
                sql: """
                SELECT chat_id, turn_id, command_id, ordinal, state, user_text, context_refs_json,
                       submitted_at, edited_at, claim_id, claimed_at, provider_submitted_at,
                       provider_session_id, terminal_message, provider_id, model_id, finished_at,
                       input_tokens, output_tokens, thought_tokens, cache_read_tokens,
                       cache_write_tokens, cost_decimal, currency
                FROM chat_turns WHERE chat_id = ? AND turn_id = ?;
                """,
                arguments: [chatID.rawValue, turnID.rawValue]
            )
            guard let row else {
                throw WikiStoreError.unexpected("failed to reload finished persisted turn")
            }
            return (try Self.readPersistedChatTurn(from: row), true)
        }
        return result.turn
    }

    @discardableResult
    public func updatePersistedChatTurnUsage(
        chatID: ChatID,
        turnID: ChatTurnID,
        claimID: ChatTurnClaimID,
        usage: ChatTurnUsageValues
    ) throws -> PersistedChatTurn {
        try Self.validateUsage(usage)
        let result: (turn: PersistedChatTurn, didMutate: Bool) = try mutate(event: { result in
            result.didMutate ? self.localEvent(.chat, id: chatID.rawValue, change: .updated) : nil
        }) { db in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT chat_id, turn_id, command_id, ordinal, state, user_text, context_refs_json,
                       submitted_at, edited_at, claim_id, claimed_at, provider_submitted_at,
                       provider_session_id, terminal_message, provider_id, model_id, finished_at,
                       input_tokens, output_tokens, thought_tokens, cache_read_tokens,
                       cache_write_tokens, cost_decimal, currency
                FROM chat_turns WHERE chat_id = ? AND turn_id = ?;
                """,
                arguments: [chatID.rawValue, turnID.rawValue]
            ) else {
                throw WikiStoreError.unexpected("persisted turn missing")
            }
            let existing = try Self.readPersistedChatTurn(from: row)
            guard existing.claimID == claimID else { throw MetadataStoreError.staleChatTurnClaim }
            guard [.claimed, .providerSubmitted].contains(existing.state) else {
                throw MetadataStoreError.nonActiveChatTurnState(existing.state)
            }
            try db.execute(sql: """
            UPDATE chat_turns
            SET input_tokens = ?, output_tokens = ?, thought_tokens = ?,
                cache_read_tokens = ?, cache_write_tokens = ?, cost_decimal = ?, currency = ?
            WHERE chat_id = ? AND turn_id = ? AND claim_id = ? AND state IN (?, ?);
            """, arguments: [
                usage.inputTokens, usage.outputTokens, usage.thoughtTokens,
                usage.cacheReadTokens, usage.cacheWriteTokens,
                usage.cost.map(Self.encodeMetadataDecimal), usage.currency,
                chatID.rawValue, turnID.rawValue, claimID.rawValue,
                ChatTurnPersistenceState.claimed.rawValue,
                ChatTurnPersistenceState.providerSubmitted.rawValue,
            ])
            guard db.changesCount == 1 else { throw MetadataStoreError.staleChatTurnClaim }
            guard let updated = try Row.fetchOne(
                db,
                sql: """
                SELECT chat_id, turn_id, command_id, ordinal, state, user_text, context_refs_json,
                       submitted_at, edited_at, claim_id, claimed_at, provider_submitted_at,
                       provider_session_id, terminal_message, provider_id, model_id, finished_at,
                       input_tokens, output_tokens, thought_tokens, cache_read_tokens,
                       cache_write_tokens, cost_decimal, currency
                FROM chat_turns WHERE chat_id = ? AND turn_id = ?;
                """,
                arguments: [chatID.rawValue, turnID.rawValue]
            ) else {
                throw WikiStoreError.unexpected("failed to reload usage-updated persisted turn")
            }
            return (try Self.readPersistedChatTurn(from: updated), true)
        }
        return result.turn
    }

    public func chatTurnUsage(chatID: ChatID, turnID: ChatTurnID) throws -> ChatTurnUsage? {
        try dbWriter.read { db in
            guard try Self.hasChatTurnUsageColumns(in: db) else { return nil }
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT turn_id, provider_id, model_id, claimed_at, finished_at, state,
                       input_tokens, output_tokens, thought_tokens, cache_read_tokens,
                       cache_write_tokens, cost_decimal, currency
                FROM chat_turns WHERE chat_id = ? AND turn_id = ?;
                """,
                arguments: [chatID.rawValue, turnID.rawValue]
            ) else { return nil }
            return try Self.readChatTurnUsage(from: row)
        }
    }

    public func latestChatTurnUsage(chatID: ChatID) throws -> ChatTurnUsage? {
        try dbWriter.read { db in
            guard try Self.hasChatTurnUsageColumns(in: db) else { return nil }
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT turn_id, provider_id, model_id, claimed_at, finished_at, state,
                       input_tokens, output_tokens, thought_tokens, cache_read_tokens,
                       cache_write_tokens, cost_decimal, currency
                FROM chat_turns WHERE chat_id = ? ORDER BY ordinal DESC LIMIT 1;
                """,
                arguments: [chatID.rawValue]
            ) else { return nil }
            return try Self.readChatTurnUsage(from: row)
        }
    }

    public func chatUsageSummary(chatID: ChatID) throws -> ChatUsageSummary {
        try dbWriter.read { db in
            guard try Self.hasChatTurnUsageColumns(in: db) else { return .empty }
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT turn_id, provider_id, model_id, claimed_at, finished_at, state,
                       input_tokens, output_tokens, thought_tokens, cache_read_tokens,
                       cache_write_tokens, cost_decimal, currency
                FROM chat_turns WHERE chat_id = ? ORDER BY ordinal ASC;
                """,
                arguments: [chatID.rawValue]
            )
            guard !rows.isEmpty else { return .empty }
            let usages = try rows.map(Self.readChatTurnUsage)
            return try Self.summarizeChatUsage(usages)
        }
    }

    @discardableResult
    public func appendChatTranscriptItems(
        chatID: ChatID,
        items: [ChatTranscriptItem]
    ) throws -> [PersistedChatTranscriptItem] {
        guard !items.isEmpty else { return [] }
        return try mutate(event: { _ in
            self.localEvent(.chat, id: chatID.rawValue, change: .updated)
        }) { db in
            let exists = try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM chats WHERE id = ?;",
                arguments: [chatID.rawValue]
            ) ?? 0
            guard exists != 0 else { throw WikiStoreError.chatNotFound(chatID) }

            let transcriptMax = try Int64.fetchOne(
                db,
                sql: "SELECT COALESCE(MAX(cursor), 0) FROM chat_transcript_items WHERE chat_id = ?;",
                arguments: [chatID.rawValue]
            ) ?? 0
            let compatibilityMax = try Int.fetchOne(
                db,
                sql: "SELECT COALESCE(MAX(seq), -1) FROM chat_messages WHERE chat_id = ?;",
                arguments: [chatID.rawValue]
            ) ?? -1
            // Every durable transcript item has exactly one compatibility row.
            // Do not silently create an offset mapping after a legacy-only
            // write: summaries would then attach to the wrong transcript item.
            let expectedCompatibilityMax = Int(transcriptMax) - 1
            guard compatibilityMax == expectedCompatibilityMax else {
                throw WikiStoreError.unexpected(
                    "chat transcript and compatibility projection are out of sync"
                )
            }

            let itemEncoder = JSONEncoder()
            let eventEncoder = JSONEncoder()
            let now = Date()
            var nextCursor = transcriptMax
            var nextSeq = compatibilityMax + 1
            var inserted: [PersistedChatTranscriptItem] = []

            for item in items {
                let projectedEvent = LegacyChatTranscriptPersistenceProjection.project(item)
                let itemJSON = String(data: try itemEncoder.encode(item), encoding: .utf8) ?? "{}"
                let projectedData = try eventEncoder.encode(projectedEvent)
                let projectedJSON = String(data: projectedData, encoding: .utf8)
                let createdAt = Self.transcriptCreatedAt(for: item) ?? now
                if let existingCursor = try Self.transcriptCursor(
                    for: item,
                    chatID: chatID,
                    db: db
                ) {
                    try db.execute(sql: """
                    UPDATE chat_transcript_items
                    SET item_kind = ?, item_json = ?, projected_event_json = ?, projected_text = ?, created_at = ?
                    WHERE chat_id = ? AND cursor = ?;
                    """, arguments: [
                        Self.transcriptItemKind(item),
                        itemJSON,
                        projectedJSON,
                        projectedEvent.plainText,
                        createdAt.timeIntervalSince1970,
                        chatID.rawValue,
                        existingCursor.rawValue,
                    ])
                    let compatibilitySeq = Int(existingCursor.rawValue - 1)
                    try db.execute(sql: """
                    UPDATE chat_messages
                    SET role = ?, event_json = ?, text = ?, created_at = ?
                    WHERE chat_id = ? AND seq = ?;
                    """, arguments: [
                        projectedEvent.chatRole,
                        projectedJSON ?? "{}",
                        projectedEvent.plainText,
                        createdAt.timeIntervalSince1970,
                        chatID.rawValue,
                        compatibilitySeq,
                    ])
                    inserted.append(PersistedChatTranscriptItem(
                        cursor: existingCursor,
                        item: item,
                        projectedEventJSON: projectedJSON,
                        projectedPlainText: projectedEvent.plainText,
                        createdAt: createdAt
                    ))
                } else {
                    nextCursor += 1
                    try db.execute(sql: """
                    INSERT INTO chat_transcript_items (
                        chat_id, cursor, item_kind, item_json, projected_event_json, projected_text, created_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?);
                    """, arguments: [
                        chatID.rawValue,
                        nextCursor,
                        Self.transcriptItemKind(item),
                        itemJSON,
                        projectedJSON,
                        projectedEvent.plainText,
                        createdAt.timeIntervalSince1970,
                    ])
                    try db.execute(sql: """
                    INSERT INTO chat_messages (id, chat_id, seq, role, event_json, text, created_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?);
                    """, arguments: [
                        PageID(rawValue: ULID.generate()).rawValue,
                        chatID.rawValue,
                        nextSeq,
                        projectedEvent.chatRole,
                        projectedJSON ?? "{}",
                        projectedEvent.plainText,
                        createdAt.timeIntervalSince1970,
                    ])
                    inserted.append(PersistedChatTranscriptItem(
                        cursor: ChatTranscriptCursor(rawValue: nextCursor),
                        item: item,
                        projectedEventJSON: projectedJSON,
                        projectedPlainText: projectedEvent.plainText,
                        createdAt: createdAt
                    ))
                    nextSeq += 1
                }
            }

            try db.execute(sql: """
            UPDATE chats SET updated_at = ? WHERE id = ?;
            """, arguments: [Date().timeIntervalSince1970, chatID.rawValue])

            if let title = try String.fetchOne(
                db,
                sql: "SELECT title FROM chats WHERE id = ?;",
                arguments: [chatID.rawValue]
            ) {
                let body = (try String.fetchOne(
                    db,
                    sql: "SELECT COALESCE(GROUP_CONCAT(text, '\n'), '') FROM chat_messages WHERE chat_id = ?;",
                    arguments: [chatID.rawValue]
                )) ?? ""
                try db.execute(sql: """
                INSERT OR REPLACE INTO chat_search (chat_id, title, body) VALUES (?, ?, ?);
                """, arguments: [chatID.rawValue, title, body])
            }

            return inserted
        }
    }

    public func readChatTranscriptPage(
        chatID: ChatID,
        after cursor: ChatTranscriptCursor?,
        limit: Int
    ) throws -> ChatTranscriptPage {
        try dbWriter.read { db in
            let checkpointRaw = try Int64.fetchOne(
                db,
                sql: "SELECT COALESCE(MAX(cursor), 0) FROM chat_transcript_items WHERE chat_id = ?;",
                arguments: [chatID.rawValue]
            ) ?? 0
            let checkpoint = ChatTranscriptCursor(rawValue: checkpointRaw)
            let lowerBound = cursor?.rawValue ?? 0
            // v54 (#1266): the summary lives on the durable transcript row
            // itself; no compatibility join is needed.
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT chat_id, cursor, item_json, projected_event_json,
                       projected_text, created_at, summary
                FROM chat_transcript_items
                WHERE chat_id = ? AND cursor > ?
                ORDER BY cursor ASC
                LIMIT ?;
                """,
                arguments: [chatID.rawValue, lowerBound, max(0, limit)]
            )
            let items = try rows.map(Self.readPersistedChatTranscriptItem)
            let nextCursor = items.last.map(\.cursor)
            return ChatTranscriptPage(items: items, checkpoint: checkpoint, nextCursor: nextCursor)
        }
    }

    public func chatTranscriptCheckpoint(chatID: ChatID) throws -> ChatTranscriptCursor {
        try dbWriter.read { db in
            let raw = try Int64.fetchOne(
                db,
                sql: "SELECT COALESCE(MAX(cursor), 0) FROM chat_transcript_items WHERE chat_id = ?;",
                arguments: [chatID.rawValue]
            ) ?? 0
            return ChatTranscriptCursor(rawValue: raw)
        }
    }


    /// True when the `chats` table has all columns the chat-summary queries
    /// depend on (`acp_session_id` from v43, `model_provider_id` / `model_id`
    /// from v45). A read-only File Provider connection opened before the main
    /// app has migrated the DB will see an older schema; without this guard the
    /// query throws "no such column: c.acp_session_id" on every retry, causing
    /// a busy-loop (#931). Returning early with an empty result mirrors the
    /// `wikiIndexDocument()` graceful-fallback pattern for not-yet-migrated DBs.
    private func chatsSchemaIsReady(in db: Database) -> Bool {
        // Intentionally swallows the error: if the `chats` table doesn't exist
        // at all (even older schema), pragma_table_info returns empty and the
        // optimistic column checks below just fail — the desired "not ready"
        // result.
        do {
            let columns = try Self.tableColumnInfo("chats", in: db)
            return columns.contains("acp_session_id")
                && columns.contains("model_provider_id")
                && columns.contains("model_id")
                && columns.contains("configured_thinking_option_id")
                && columns.contains("effective_thinking_option_id")
        } catch {
            // swiftlint:disable:next silent_try_optional
            return false
        }
    }

    public func listChats() throws -> [ChatSummary] {
        try dbWriter.read { db in
            guard chatsSchemaIsReady(in: db) else { return [] }
            let rows = try Row.fetchAll(db, sql: """
            SELECT c.id, c.kind, c.title, c.created_at, c.updated_at,
                   (SELECT COUNT(*) FROM chat_messages m WHERE m.chat_id = c.id) AS msg_count,
                   c.acp_session_id,
                   c.model_provider_id, c.model_id,
                   c.configured_thinking_option_id, c.effective_thinking_option_id
            FROM chats c
            ORDER BY c.updated_at DESC, c.rowid DESC;
            """)
            return rows.map { row in
                Self.readChatSummary(from: row)
            }
        }
    }


    public func chatMessages(chatID: ChatID) throws -> [ChatMessage] {
        try dbWriter.read { db in
            let rows = try Row.fetchAll(db, sql: """
            SELECT id, seq, event_json, created_at, is_draft
            FROM chat_messages
            WHERE chat_id = ? ORDER BY seq ASC;
            """, arguments: [chatID.rawValue])
            let decoder = JSONDecoder()
            var out: [ChatMessage] = []
            for row in rows {
                guard
                    let json: String = row["event_json"],
                    let data = json.data(using: .utf8),
                    let event = DebugLog.trying("listChatMessages", operation: { try decoder.decode(AgentEvent.self, from: data) })
                else { continue }
                out.append(ChatMessage(
                    id: PageID(rawValue: row["id"]),
                    chatID: chatID,
                    seq: row["seq"],
                    event: event,
                    createdAt: Date(timeIntervalSince1970: row["created_at"]),
                    isDraft: (row["is_draft"] as Int?) == 1
                ))
            }
            return out
        }
    }


    public func renameChat(id: ChatID, to title: String) throws {
        try mutate(event: { _ in
            self.localEvent(.chat, id: id.rawValue, change: .updated)
        }) { db in
            try db.execute(sql: """
            UPDATE chats SET title = ?, updated_at = ?
            WHERE id = ?;
            """, arguments: [title, Date().timeIntervalSince1970, id.rawValue])
            // A 0-row UPDATE means the chat id is gone — throw .notFound inside
            // `mutate`'s body so the savepoint rolls back and no event is emitted
            // (mirrors updatePage / SQLiteWikiStore.renameChat).
            guard db.changesCount > 0 else { throw WikiStoreError.chatNotFound(id) }

            // Refresh the FTS sidecar title so keyword search reflects the new
            // name (the body is unchanged). A no-op if no chat_search row exists
            // yet (a chat with no messages has nothing to index).
            Self.refreshChatSearch(db: db, chatID: id, title: title)
        }
    }

    /// Refresh the FTS sidecar (title + concatenated message body) for a chat,
    /// on the caller's open `Database` — one transaction with the mutation that
    /// changed the title. A no-op when the chat has no messages (nothing to
    /// index). Failures are logged, never thrown: search is a sidecar, and a
    /// failed refresh must not roll back the title write. Mirrors
    /// `SQLiteWikiStore.renameChat`'s `upsertChatSearch(chatID:)`.
    private static func refreshChatSearch(db: Database, chatID: ChatID, title: String) {
        do {
            let body: String = (try String.fetchOne(
                db,
                sql: "SELECT COALESCE(GROUP_CONCAT(text, '\n'), '') FROM chat_messages WHERE chat_id = ?;",
                arguments: [chatID.rawValue]
            )) ?? ""
            try db.execute(sql: """
            INSERT OR REPLACE INTO chat_search (chat_id, title, body) VALUES (?, ?, ?);
            """, arguments: [chatID.rawValue, title, body])
        } catch {
            DebugLog.store("GRDBWikiStore.refreshChatSearch[\(chatID.rawValue)] failed — \(error)")
        }
    }

    /// Set a chat's title only when it is still empty (first send on an
    /// app-created empty chat). ONE conditional `UPDATE` — `id` AND `title = ''`
    /// predicates — so a concurrent manual rename can never be overwritten by a
    /// stale read-then-write: the row simply doesn't match anymore.
    ///
    /// Emission is driven by the result: `true` (row titled) emits exactly one
    /// `.chat .updated`; `false` (chat exists, already titled) emits nothing;
    /// a missing chat throws `.chatNotFound` inside the savepoint so it rolls
    /// back and emits nothing.
    @discardableResult
    public func setChatTitleIfEmpty(chatID: ChatID, title: String) throws -> Bool {
        try setChatTitleIf(chatID: chatID, expectedTitle: "", title: title)
    }

    /// The shared conditional-title write: ONE `UPDATE` matching both the chat
    /// id and the expected current title (empty string = the untitled case).
    /// Emission is driven by the result: `true` (row written) emits exactly
    /// one `.chat .updated`; `false` (current title differs — e.g. a manual
    /// rename) emits nothing; a missing chat throws `.chatNotFound` inside the
    /// savepoint so it rolls back and emits nothing.
    @discardableResult
    public func setChatTitleIf(
        chatID: ChatID, expectedTitle: String, title: String
    ) throws -> Bool {
        try mutate(event: { titled in
            titled ? self.localEvent(.chat, id: chatID.rawValue, change: .updated) : nil
        }) { db in
            try db.execute(sql: """
            UPDATE chats SET title = ?, updated_at = ?
            WHERE id = ? AND title = ?;
            """, arguments: [title, Date().timeIntervalSince1970,
                             chatID.rawValue, expectedTitle])
            if db.changesCount > 0 {
                // The chat just became searchable under its new title — refresh
                // the sidecar in the same transaction.
                Self.refreshChatSearch(db: db, chatID: chatID, title: title)
                return true
            }
            // No row matched: either the chat exists with a different title
            // (valid no-op — e.g. a manual rename won the race) or it does not
            // exist (error).
            let exists = try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM chats WHERE id = ?;",
                arguments: [chatID.rawValue]
            ) ?? 0
            guard exists != 0 else { throw WikiStoreError.chatNotFound(chatID) }
            return false
        }
    }

    public func deleteChat(id: ChatID) throws {
        try mutate(event: { _ in
            self.localEvent(.chat, id: id.rawValue, change: .deleted)
        }) { db in
            // chat_messages cascade on DELETE.
            try db.execute(sql: "DELETE FROM chats WHERE id = ?;",
                           arguments: [id.rawValue])
        }
    }

    /// Write (or clear) the ACP session ID for resume (#830). Bumps
    /// `updated_at`. Routes through `mutate(event:_:)` so it emits a
    /// `.chat .updated` event. Pass `nil` to clear (terminal teardown /
    /// permanent resume failure).
    public func updateChatAcpSessionId(chatID: ChatID, acpSessionId: AcpSessionID?) throws {
        try mutate(event: { _ in
            self.localEvent(.chat, id: chatID.rawValue, change: .updated)
        }) { db in
            try db.execute(sql: """
            UPDATE chats SET acp_session_id = ?, updated_at = ?
            WHERE id = ?;
            """, arguments: [acpSessionId?.rawValue, Date().timeIntervalSince1970,
                            chatID.rawValue])
            guard db.changesCount > 0 else { throw WikiStoreError.chatNotFound(chatID) }
        }
    }

    /// Write (or clear) the per-chat model override — the chat composer's
    /// `ProviderSelector` pinning a provider + model to THIS chat, outranking
    /// both the "chat" stage pin and the global default provider
    /// (`AgentProvidersConfig.provider(forStage:chatOverrideProviderId:)`).
    /// Pass `providerId: nil` to clear the override entirely (both columns
    /// are written together — a lone `modelId` with no `providerId` is not a
    /// representable state). Bumps `updated_at`. Routes through
    /// `mutate(event:_:)` so it emits a `.chat .updated` event, same as
    /// `updateChatAcpSessionId`.
    public func updateChatModelOverride(id: ChatID, providerId: ProviderID?, modelId: ModelID?) throws {
        try mutate(event: { _ in
            self.localEvent(.chat, id: id.rawValue, change: .updated)
        }) { db in
            try db.execute(sql: """
            UPDATE chats SET model_provider_id = ?, model_id = ?, updated_at = ?
            WHERE id = ?;
            """, arguments: [providerId?.rawValue, providerId == nil ? nil : modelId?.rawValue,
                            Date().timeIntervalSince1970, id.rawValue])
            guard db.changesCount > 0 else { throw WikiStoreError.chatNotFound(id) }
        }
    }

    public func updateChatModelAndThinkingSelection(
        chatID: ChatID,
        providerID: ProviderID?,
        modelID: ModelID?,
        configuredThinkingID: ChatConfigurationValueID?,
        effectiveThinkingID: ChatConfigurationValueID?
    ) throws {
        try mutate(event: { _ in
            self.localEvent(.chat, id: chatID.rawValue, change: .updated)
        }) { db in
            try db.execute(sql: """
            UPDATE chats
            SET model_provider_id = ?, model_id = ?,
                configured_thinking_option_id = ?, effective_thinking_option_id = ?,
                updated_at = ?
            WHERE id = ?;
            """, arguments: [
                providerID?.rawValue,
                providerID == nil ? nil : modelID?.rawValue,
                configuredThinkingID?.rawValue,
                effectiveThinkingID?.rawValue,
                Date().timeIntervalSince1970,
                chatID.rawValue,
            ])
            guard db.changesCount > 0 else { throw WikiStoreError.chatNotFound(chatID) }
        }
    }

    /// Write the cached one-line summary for a single transcript item
    /// (chat-summary plan §3.5; v54, issue #1266 — the summary lives on the
    /// durable `chat_transcript_items` row, keyed by the durable cursor, and
    /// a missing cursor row is a silent no-op because the caller's pending
    /// snapshot was stale). Routes through `mutate(event:_:)` and emits a
    /// `.chat .updated` event on the chat the message belongs to — the
    /// projection + model subscribe to `.chat` changes, and there is no
    /// standalone `.message` resource kind (`chat_messages` cascade-delete with
    /// `chats`). The write is idempotent (re-running on an already-summarized
    /// row overwrites the cached values), but the caller is expected to
    /// short-circuit when `summary` is non-nil (compute-once, AC.6).
    public func updateMessageSummary(
        chatID: ChatID, cursor: ChatTranscriptCursor, summary: String, kind: ChatMessageSummaryKind
    ) throws {
        try mutate(event: { _ in
            self.localEvent(.chat, id: chatID.rawValue, change: .updated)
        }) { db in
            try db.execute(sql: """
            UPDATE chat_transcript_items
            SET summary = ?, summary_kind = ?, summary_at = ?
            WHERE chat_id = ? AND cursor = ?;
            """, arguments: [summary, kind.rawValue,
                            Date().timeIntervalSince1970, chatID.rawValue, cursor.rawValue])
        }
    }

    public func listAllChatsOrderedByID() throws -> [ChatSummary] {
        try dbWriter.read { db in
            guard chatsSchemaIsReady(in: db) else { return [] }
            let rows = try Row.fetchAll(db, sql: """
            SELECT c.id, c.kind, c.title, c.created_at, c.updated_at,
                   (SELECT COUNT(*) FROM chat_messages m WHERE m.chat_id = c.id) AS msg_count,
                   c.acp_session_id,
                   c.model_provider_id, c.model_id,
                   c.configured_thinking_option_id, c.effective_thinking_option_id
            FROM chats c
            ORDER BY c.id ASC;
            """)
            return rows.map { row in
                Self.readChatSummary(from: row)
            }
        }
    }


    public func resolveChatByTitle(_ title: String) throws -> ChatID? {
        try dbWriter.read { db in
            if let id = try String.fetchOne(
                db,
                sql: "SELECT id FROM chats WHERE title = ? COLLATE NOCASE ORDER BY id ASC LIMIT 1;",
                arguments: [title]
            ) {
                return ChatID(rawValue: id)
            }
            return nil
        }
    }

    // MARK: - WikiStore protocol: Semantic chat search

    public func storeChatChunks(id: ChatID, chunks: [Data]) throws {
        try mutate(event: { _ in nil }) { db in
            try db.execute(sql: "DELETE FROM chat_chunks WHERE chat_id = ?;",
                           arguments: [id.rawValue])
            for (idx, embedding) in chunks.enumerated() {
                try db.execute(sql: """
                INSERT INTO chat_chunks (chat_id, chunk_idx, embedding)
                VALUES (?, ?, ?);
                """, arguments: [id.rawValue, idx, embedding])
            }
        }
    }

    public func missingChatEmbeddingWork() -> [(id: ChatID, text: String)] {
        do {
            return try dbWriter.read { db in
                // Build the embeddable text from the chat title + concatenated
                // user/assistant message text — exactly like
                // `SQLiteWikiStore.missingChatEmbeddingWork`. The FTS sidecar
                // (`chat_search`) is NOT used here because it may lag the chat's
                // actual messages (it's updated at append time, but the embeddable
                // text must reflect the raw message text, not the FTS body).
                let rows = try Row.fetchAll(db, sql: """
                SELECT c.id, c.title,
                       COALESCE((
                           SELECT GROUP_CONCAT(m.text, '\n')
                           FROM chat_messages m
                           WHERE m.chat_id = c.id AND m.role IN ('user', 'assistant')
                       ), '') AS body
                FROM chats c
                WHERE NOT EXISTS (
                    SELECT 1 FROM chat_chunks WHERE chat_id = c.id
                )
                ORDER BY c.id;
                """)
                return rows.map { row -> (id: ChatID, text: String) in
                    let id = ChatID(rawValue: row["id"])
                    let title: String = row["title"]
                    let body: String = row["body"]
                    return (id, body.isEmpty ? title : "\(title)\n\n\(body)")
                }
            }
        } catch {
            DebugLog.store("GRDBWikiStore.missingChatEmbeddingWork failed: \(error)")
            return []
        }
    }

    public func searchSimilarChats(query: String, limit: Int, bm25Leg: [ChatSummary]?) throws -> [ChatSummary] {
        // A read-only File Provider connection can see the older schema
        // (#931). Release the schema-check read before asking MiniLM to embed.
        let schemaReady = try dbWriter.read { db in chatsSchemaIsReady(in: db) }
        let embedderAvailable = EmbeddingService.isAvailable
        let queryBlob = schemaReady && embedderAvailable ? EmbeddingService.embeddingBlob(for: query) : nil
        return try dbWriter.read { db in
            let pool = max(limit * 2, limit)
            // --- BM25 leg (Tantivy) ---
            // Sole lexical leg post-#634. nil/empty → no BM25 results, only the
            // cosine semantic leg contributes.
            let ftsRows = bm25Leg ?? []

            // --- Semantic (cosine) pass + RRF ---
            // Swift-side dot product (issue #628) over L2-normalized chunk
            // embeddings. Same shape as `searchSimilar` (pages).
            if let queryBlob, let queryVec = VectorCosine.decode(queryBlob) {
                DebugLog.store("search[chats]: query=\(query) \(ftsRows.isEmpty ? "no-BM25" : "Tantivy-BM25"), cosine=true")
                let rows = try Row.fetchAll(db, sql: """
                    SELECT c.id, c.kind, c.title, c.created_at, c.updated_at,
                           (SELECT COUNT(*) FROM chat_messages m WHERE m.chat_id = c.id) AS msg_count,
                           cc.embedding, c.acp_session_id,
                           c.model_provider_id, c.model_id,
                           c.configured_thinking_option_id, c.effective_thinking_option_id
                    FROM chat_chunks cc
                    JOIN chats c ON c.id = cc.chat_id;
                    """)
                var best: [String: (sim: Float, row: Row)] = [:]
                best.reserveCapacity(rows.count)
                for row in rows {
                    let id: String = row["id"]
                    let embedding: Data = row["embedding"]
                    guard let v = VectorCosine.decode(embedding), v.count == queryVec.count else {
                        DebugLog.store("search[chats]: skipped undecodable chunk for \(id)")
                        continue
                    }
                    let sim = VectorCosine.dot(queryVec, v)
                    if sim > (best[id]?.sim ?? -.infinity) { best[id] = (sim, row) }
                }
                let semRows = best
                    .sorted { $0.value.sim > $1.value.sim }
                    .prefix(pool)
                    .map { _, entry in
                        return Self.readChatSummary(from: entry.row)
                    }
                return Array(RankFusion.rrf([semRows, ftsRows], id: \.id).prefix(limit))
            }
            let reason = !schemaReady ? "schema-unavailable" : (!embedderAvailable ? "embedder-unavailable" : (queryBlob == nil ? "query-vector-unavailable" : "query-vector-invalid"))
            DebugLog.store("search[chats]: query=\(query) \(ftsRows.isEmpty ? "no-BM25" : "Tantivy-BM25"), cosine=false reason=\(reason)")
            return Array(ftsRows.prefix(limit))
        }
    }


    // MARK: - WikiStore protocol: MIME repair and blob GC

    public func repairMIME(dryRun: Bool) throws -> MIMERepairReport {
        struct RepairWork {
            let items: [MIMERepairItem]
            let changedSourceIDs: [SourceID]
            let skippedBytelessCount: Int
        }

        let work: RepairWork = try mutateBatch(events: { (work: RepairWork) in
            guard !dryRun else { return [] }
            return work.changedSourceIDs.map {
                self.localEvent(.source, id: $0.rawValue, change: .updated)
            }
        }) { db in
            let limit = ContentArtifactValidationLimits.maximumInputByteCount
            let declaredMIMEs = registeredRendererSourceTypes.declaredMIMETypes.map(\.rawValue).sorted()
            let packagePredicate: String
            var arguments: StatementArguments = [limit]
            if declaredMIMEs.isEmpty {
                packagePredicate = "0"
            } else {
                let placeholders = Array(repeating: "?", count: declaredMIMEs.count).joined(separator: ",")
                packagePredicate = "s.mime_type IN (\(placeholders)) OR sv.mime_type IN (\(placeholders))"
                arguments += StatementArguments(declaredMIMEs + declaredMIMEs)
            }
            let rows = try Row.fetchAll(db, sql: """
            WITH active AS (
                SELECT s.id AS source_id,
                       COALESCE(
                           (SELECT r.version_id FROM refs r
                            WHERE r.kind = 'source-content' AND r.owner_id = s.id),
                           (SELECT MAX(sv2.id) FROM source_versions sv2 WHERE sv2.source_id = s.id)
                       ) AS version_id
                FROM sources s
            )
            SELECT s.id AS source_id,
                   s.filename AS filename,
                   s.mime_type AS source_mime,
                   sv.id AS version_id,
                   sv.mime_type AS version_mime,
                   sv.blob_hash AS blob_hash,
                   substr(b.content, 1, ?) AS content_prefix,
                   length(b.content) AS content_length
            FROM active a
            JOIN sources s ON s.id = a.source_id
            JOIN source_versions sv ON sv.id = a.version_id
            LEFT JOIN blobs b ON b.hash = sv.blob_hash
            WHERE s.mime_type IS NULL OR sv.mime_type IS NULL OR \(packagePredicate)
            ORDER BY s.id;
            """, arguments: arguments)

            var items: [MIMERepairItem] = []
            var changed: [SourceID] = []
            var skippedByteless = 0
            for row in rows {
                let sourceID = SourceID(rawValue: row["source_id"])
                let versionID = SourceVersionID(rawValue: row["version_id"])
                let filename: String = row["filename"]
                let oldSourceMIME: String? = row["source_mime"]
                let oldVersionMIME: String? = row["version_mime"]
                let nullState: MIMERepairNullState = switch (oldSourceMIME, oldVersionMIME) {
                case (nil, nil): .both
                case (nil, _): .sourceOnly
                case (_, nil): .activeVersionOnly
                case (_, _): .neither
                }
                let prefixData: Data? = row["content_prefix"]
                let totalLength: Int? = row["content_length"]
                let bytesAreComplete: Bool
                if let prefixData, let totalLength {
                    bytesAreComplete = totalLength <= prefixData.count
                } else {
                    bytesAreComplete = false
                }
                let completeness: ContentPrefixCompleteness = bytesAreComplete ? .complete : .truncated
                let ext = (filename as NSString).pathExtension.lowercased()
                let detection = ContentTypeDetector.detect(.init(
                    hints: .init(filenameExtension: ext.isEmpty ? nil : ext),
                    prefix: .init(bytes: prefixData ?? Data(), completeness: completeness)))
                let decision = MIMERepairDecision.decide(.init(
                    sourceMIMEType: oldSourceMIME,
                    versionMIMEType: oldVersionMIME,
                    filenameExtension: ext.isEmpty ? nil : ext,
                    detection: detection,
                    boundedBytes: prefixData,
                    bytesAreComplete: bytesAreComplete,
                    rendererSourceTypes: registeredRendererSourceTypes))
                if decision.status == .byteless { skippedByteless += 1 }
                let newMIME = decision.newMIMEType
                let shouldUpdate = !dryRun && newMIME != nil
                if shouldUpdate, let newMIME {
                    try db.execute(
                        sql: "UPDATE sources SET mime_type = ? WHERE id = ?;",
                        arguments: [newMIME, sourceID.rawValue])
                    try db.execute(
                        sql: "UPDATE source_versions SET mime_type = ? WHERE id = ?;",
                        arguments: [newMIME, versionID.rawValue])
                    changed.append(sourceID)
                }
                items.append(.init(
                    sourceID: sourceID,
                    sourceVersionID: versionID,
                    filename: filename,
                    nullState: nullState,
                    oldSourceMIMEType: oldSourceMIME,
                    oldVersionMIMEType: oldVersionMIME,
                    newMIMEType: newMIME,
                    detection: detection,
                    status: decision.status,
                    updated: shouldUpdate))
            }
            return RepairWork(items: items, changedSourceIDs: changed, skippedBytelessCount: skippedByteless)
        }
        let repairableCount = work.items.filter { $0.newMIMEType != nil }.count
        let skippedInconclusive = work.items.filter {
            [.inconclusive, .ambiguity, .conflict].contains($0.status)
        }.count
        return MIMERepairReport(
            scannedCount: work.items.count,
            repairableCount: repairableCount,
            updatedCount: work.changedSourceIDs.count,
            skippedBytelessCount: work.skippedBytelessCount,
            skippedInconclusiveCount: skippedInconclusive,
            applied: !dryRun,
            items: work.items)
    }

    public func vacuumBlobs(dryRun: Bool) throws -> BlobVacuumReport {
        try dbWriter.write { db in
            let row = try Row.fetchOne(db, sql: """
            SELECT COUNT(*) AS orphan_count, COALESCE(SUM(byte_size), 0) AS bytes
            FROM blobs
            WHERE hash NOT IN (SELECT blob_hash        FROM source_versions            WHERE blob_hash IS NOT NULL)
              AND hash NOT IN (SELECT thumbnail_hash FROM source_versions          WHERE thumbnail_hash IS NOT NULL)
              AND hash NOT IN (SELECT blob_hash      FROM source_markdown_versions WHERE blob_hash IS NOT NULL)
              AND hash NOT IN (SELECT blob_hash      FROM page_versions             WHERE blob_hash IS NOT NULL)
              AND hash NOT IN (SELECT blob_hash      FROM workspace_refs            WHERE blob_hash IS NOT NULL);
            """)
            let orphanCount: Int = (row?["orphan_count"]) ?? 0
            let bytes: Int = (row?["bytes"]) ?? 0

            if !dryRun {
                try db.execute(sql: """
                DELETE FROM blobs
                WHERE hash NOT IN (SELECT blob_hash        FROM source_versions            WHERE blob_hash IS NOT NULL)
                  AND hash NOT IN (SELECT thumbnail_hash FROM source_versions          WHERE thumbnail_hash IS NOT NULL)
                  AND hash NOT IN (SELECT blob_hash      FROM source_markdown_versions WHERE blob_hash IS NOT NULL)
                  AND hash NOT IN (SELECT blob_hash      FROM page_versions             WHERE blob_hash IS NOT NULL)
                  AND hash NOT IN (SELECT blob_hash      FROM workspace_refs            WHERE blob_hash IS NOT NULL);
                """)
            }
            return BlobVacuumReport(
                orphanCount: orphanCount, bytesReclaimed: bytes, applied: !dryRun
            )
        }
    }


    public func vacuumActivities(dryRun: Bool) throws -> ActivityVacuumReport {
        try dbWriter.write { db in
            let orphanPredicate = """
            id NOT IN (SELECT activity_id FROM source_versions            WHERE activity_id IS NOT NULL)
            AND id NOT IN (SELECT activity_id FROM source_markdown_versions WHERE activity_id IS NOT NULL)
            AND id NOT IN (SELECT activity_id FROM page_versions           WHERE activity_id IS NOT NULL)
            AND id NOT IN (SELECT activity_id FROM page_okf_verifications WHERE activity_id IS NOT NULL)
            AND id NOT IN (SELECT removed_by_activity_id FROM page_okf_verifications WHERE removed_by_activity_id IS NOT NULL)
            AND id NOT IN (SELECT activity_id FROM source_markdown_okf_verifications WHERE activity_id IS NOT NULL)
            AND id NOT IN (SELECT removed_by_activity_id FROM source_markdown_okf_verifications WHERE removed_by_activity_id IS NOT NULL)
            """
            let orphanCount = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM activities WHERE \(orphanPredicate);"
            ) ?? 0

            if !dryRun {
                try db.execute(
                    sql: "DELETE FROM activities WHERE \(orphanPredicate);"
                )
            }
            return ActivityVacuumReport(
                orphanCount: orphanCount, applied: !dryRun
            )
        }
    }


    public func vacuumPageVersions(dryRun: Bool) throws -> PageVersionVacuumReport {
        try dbWriter.write { db in
            // --- Compute reachable set (orphanPageVersionIDs) ---

            // Start with the direct ref targets.
            var reachable: Set<String> = []
            let refRows = try Row.fetchAll(db, sql: """
            SELECT version_id FROM refs WHERE kind = 'page-content' AND version_id IS NOT NULL;
            """)
            for row in refRows {
                if let vid: String = row["version_id"] { reachable.insert(vid) }
            }

            // Workspace-referenced versions (version_id and base_version_id).
            let wsRows = try Row.fetchAll(db, sql: """
            SELECT version_id FROM workspace_refs WHERE version_id IS NOT NULL
            UNION
            SELECT base_version_id FROM workspace_refs WHERE base_version_id IS NOT NULL;
            """)
            for row in wsRows {
                if let vid: String = row["version_id"] { reachable.insert(vid) }
            }

            // Transitively walk the ancestor chain from each reachable version (BFS
            // walking UP via parent_id / merge_parent_id toward the root).
            var frontier = reachable
            while !frontier.isEmpty {
                let placeholders = frontier.map { _ in "?" }.joined(separator: ",")
                let parentRows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT DISTINCT parent_id AS pid FROM page_versions
                    WHERE id IN (\(placeholders)) AND parent_id IS NOT NULL
                    UNION
                    SELECT DISTINCT merge_parent_id AS pid FROM page_versions
                    WHERE id IN (\(placeholders)) AND merge_parent_id IS NOT NULL;
                    """,
                    arguments: StatementArguments([String](frontier) + [String](frontier))
                )
                var newReachable: Set<String> = []
                for row in parentRows {
                    if let pid: String = row["pid"], !reachable.contains(pid) {
                        newReachable.insert(pid)
                    }
                }
                reachable.formUnion(newReachable)
                frontier = newReachable
            }

            // --- Count + delete orphans ---
            let orphanCount: Int
            if reachable.isEmpty {
                orphanCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM page_versions;") ?? 0
            } else {
                let placeholders = reachable.map { _ in "?" }.joined(separator: ",")
                orphanCount = try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM page_versions WHERE id NOT IN (\(placeholders));",
                    arguments: StatementArguments([String](reachable))
                ) ?? 0
            }

            if !dryRun && orphanCount > 0 {
                if reachable.isEmpty {
                    try db.execute(sql: "DELETE FROM page_versions;")
                } else {
                    let placeholders = reachable.map { _ in "?" }.joined(separator: ",")
                    try db.execute(
                        sql: "DELETE FROM page_versions WHERE id NOT IN (\(placeholders));",
                        arguments: StatementArguments([String](reachable))
                    )
                }
            }
            return PageVersionVacuumReport(
                deletedCount: orphanCount, applied: !dryRun
            )
        }
    }


    // MARK: - WikiStore protocol: Wiki metadata

    public func getMetadata(_ key: String) throws -> String? {
        try dbWriter.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT value FROM wiki_metadata WHERE key = ?;",
                arguments: [key]
            )
        }
    }

    public func setMetadata(_ key: String, value: String) throws {
        // NO-EMIT: metadata flags don't change projected content.
        try dbWriter.write { db in
            try db.execute(sql: """
            INSERT INTO wiki_metadata (key, value) VALUES (?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value;
            """, arguments: [key, value])
        }
    }

    // MARK: - Row decoding helpers

    /// Read a `SourceSummary` from a GRDB `Row` (named column access, not
    /// positional). Mirrors QueueStore's `readItem(from:)` pattern.
    private static func readSourceSummary(from row: Row) throws -> SourceSummary {
        let id: String = row["id"]
        let filename: String = row["filename"]
        let ext: String = row["ext"]
        let mime: String? = row["mime_type"]
        let byteSize: Int64 = row["byte_size"]
        let createdAt: Double = row["created_at"]
        let updatedAt: Double = row["updated_at"]
        let version: Int = row["version"]
        let zoteroKey: String? = row["external_item_key"]
        let zoteroTitle: String? = row["external_item_title"]
        let displayName: String? = row["display_name"]
        let roleRaw: String = row["role"]

        return SourceSummary(
            id: SourceID(rawValue: id),
            filename: filename,
            ext: ext,
            mimeType: mime,
            byteSize: Int(byteSize),
            createdAt: Date(timeIntervalSince1970: createdAt),
            updatedAt: Date(timeIntervalSince1970: updatedAt),
            version: version,
            externalItemKey: zoteroKey,
            externalItemTitle: zoteroTitle,
            displayName: displayName,
            role: SourceRole(rawValue: roleRaw) ?? .primary
        )
    }

    private static func readPersistedChatTurn(from row: Row) throws -> PersistedChatTurn {
        let chatID = ChatID(rawValue: row["chat_id"])
        let turnID = ChatTurnID(rawValue: row["turn_id"])
        let commandID = ChatCommandID(rawValue: row["command_id"])
        let ordinal: Int = row["ordinal"]
        let stateRaw: String = row["state"]
        guard let state = ChatTurnPersistenceState(rawValue: stateRaw) else {
            throw WikiStoreError.unexpected("unknown persisted chat turn state: \(stateRaw)")
        }
        let userText: String = row["user_text"]
        let refsJSON: String = row["context_refs_json"]
        let refsData = refsJSON.data(using: .utf8) ?? Data("[]".utf8)
        let refs = try JSONDecoder().decode([ChatContextReference].self, from: refsData)
        let submittedAt: Double = row["submitted_at"]
        let editedAt: Double? = row["edited_at"]
        let claimID: String? = row["claim_id"]
        let claimedAt: Double? = row["claimed_at"]
        let providerSubmittedAt: Double? = row["provider_submitted_at"]
        let providerSessionID: String? = row["provider_session_id"]
        let terminalMessage: String? = row["terminal_message"]
        let providerID: String? = row["provider_id"]
        let modelID: String? = row["model_id"]
        let finishedAt: Double? = row["finished_at"]
        let inputTokens: Int? = row["input_tokens"]
        let outputTokens: Int? = row["output_tokens"]
        let thoughtTokens: Int? = row["thought_tokens"]
        let cacheReadTokens: Int? = row["cache_read_tokens"]
        let cacheWriteTokens: Int? = row["cache_write_tokens"]
        let costRaw: String? = row["cost_decimal"]
        let currency: String? = row["currency"]
        let cost = try costRaw.map(Self.decodeMetadataDecimal)
        return PersistedChatTurn(
            chatID: chatID,
            ordinal: ordinal,
            submission: ChatTurnSubmission(
                commandID: commandID,
                turnID: turnID,
                userText: userText,
                contextReferences: refs,
                submittedAt: Date(timeIntervalSince1970: submittedAt)
            ),
            editedAt: editedAt.map(Date.init(timeIntervalSince1970:)),
            state: state,
            claimID: claimID.map(ChatTurnClaimID.init(rawValue:)),
            claimedAt: claimedAt.map(Date.init(timeIntervalSince1970:)),
            providerSubmittedAt: providerSubmittedAt.map(Date.init(timeIntervalSince1970:)),
            providerSessionID: providerSessionID.map(AcpSessionID.init(rawValue:)),
            terminalMessage: terminalMessage,
            providerID: providerID.map(ProviderID.init(rawValue:)),
            modelID: modelID.map(ModelID.init(rawValue:)),
            finishedAt: finishedAt.map(Date.init(timeIntervalSince1970:)),
            usage: ChatTurnUsageValues(
                inputTokens: inputTokens,
                outputTokens: outputTokens,
                thoughtTokens: thoughtTokens,
                cacheReadTokens: cacheReadTokens,
                cacheWriteTokens: cacheWriteTokens,
                cost: cost,
                currency: currency
            )
        )
    }

    private static func decodeMetadataDecimal(_ rawValue: String) throws -> Decimal {
        guard let decimal = Decimal(string: rawValue, locale: Locale(identifier: "en_US_POSIX")) else {
            throw MetadataStoreError.malformedDecimal(rawValue)
        }
        return decimal
    }

    private static func encodeMetadataDecimal(_ value: Decimal) -> String {
        NSDecimalNumber(decimal: value).stringValue
    }

    private static func validateUsage(_ usage: ChatTurnUsageValues) throws {
        let values: [(String, Int?)] = [
            ("input_tokens", usage.inputTokens),
            ("output_tokens", usage.outputTokens),
            ("thought_tokens", usage.thoughtTokens),
            ("cache_read_tokens", usage.cacheReadTokens),
            ("cache_write_tokens", usage.cacheWriteTokens),
        ]
        for (field, value) in values where (value ?? 0) < 0 {
            throw MetadataStoreError.invalidUsageValue(field: field)
        }
        if usage.cost == nil, usage.currency != nil {
            throw MetadataStoreError.invalidUsageValue(field: "currency")
        }
        if usage.cost != nil, usage.currency == nil {
            throw MetadataStoreError.invalidUsageValue(field: "cost_decimal")
        }
    }

    private static func hasChatTurnUsageColumns(in db: Database) throws -> Bool {
        let required: Set<String> = [
            "provider_id", "model_id", "finished_at", "input_tokens", "output_tokens",
            "thought_tokens", "cache_read_tokens", "cache_write_tokens", "cost_decimal", "currency",
        ]
        return required.isSubset(of: try tableColumnInfo("chat_turns", in: db))
    }

    private static func readChatTurnUsage(from row: Row) throws -> ChatTurnUsage {
        let stateRaw: String = row["state"]
        guard let state = ChatTurnPersistenceState(rawValue: stateRaw) else {
            throw WikiStoreError.unexpected("unknown persisted chat turn state: \(stateRaw)")
        }
        let providerID: String? = row["provider_id"]
        let modelID: String? = row["model_id"]
        let startedAt: Double? = row["claimed_at"]
        let finishedAt: Double? = row["finished_at"]
        let costRaw: String? = row["cost_decimal"]
        return ChatTurnUsage(
            turnID: ChatTurnID(rawValue: row["turn_id"]),
            providerID: providerID.map(ProviderID.init(rawValue:)),
            modelID: modelID.map(ModelID.init(rawValue:)),
            startedAt: startedAt.map(Date.init(timeIntervalSince1970:)),
            finishedAt: finishedAt.map(Date.init(timeIntervalSince1970:)),
            state: state,
            inputTokens: row["input_tokens"],
            outputTokens: row["output_tokens"],
            thoughtTokens: row["thought_tokens"],
            cacheReadTokens: row["cache_read_tokens"],
            cacheWriteTokens: row["cache_write_tokens"],
            cost: try costRaw.map(decodeMetadataDecimal),
            currency: row["currency"]
        )
    }

    private static func summarizeChatUsage(_ usages: [ChatTurnUsage]) throws -> ChatUsageSummary {
        var inputTokens = 0
        var outputTokens = 0
        var thoughtTokens = 0
        var cacheReadTokens = 0
        var cacheWriteTokens = 0
        var totalCost = Decimal.zero
        var costCurrency: String?
        var costAvailable = true

        for usage in usages {
            inputTokens = try checkedMetadataAddition(inputTokens, usage.inputTokens)
            outputTokens = try checkedMetadataAddition(outputTokens, usage.outputTokens)
            thoughtTokens = try checkedMetadataAddition(thoughtTokens, usage.thoughtTokens)
            cacheReadTokens = try checkedMetadataAddition(cacheReadTokens, usage.cacheReadTokens)
            cacheWriteTokens = try checkedMetadataAddition(cacheWriteTokens, usage.cacheWriteTokens)

            guard let cost = usage.cost else { continue }
            guard let currency = usage.currency else {
                costAvailable = false
                continue
            }
            if let costCurrency, costCurrency != currency {
                costAvailable = false
                continue
            }
            costCurrency = currency
            totalCost += cost
        }
        return ChatUsageSummary(
            latestTurn: usages.last,
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            thoughtTokens: thoughtTokens,
            cacheReadTokens: cacheReadTokens,
            cacheWriteTokens: cacheWriteTokens,
            cost: costAvailable && costCurrency != nil ? totalCost : nil,
            currency: costAvailable && costCurrency != nil ? costCurrency : nil
        )
    }

    private static func checkedMetadataAddition(_ total: Int, _ value: Int?) throws -> Int {
        guard let value else { return total }
        let (result, overflow) = total.addingReportingOverflow(value)
        guard !overflow else { throw MetadataStoreError.counterOverflow }
        return result
    }

    private static func readPersistedChatTranscriptItem(from row: Row) throws -> PersistedChatTranscriptItem {
        let cursor = ChatTranscriptCursor(rawValue: row["cursor"])
        let itemJSON: String = row["item_json"]
        let chatID = ChatID(rawValue: row["chat_id"])
        let item = try Self.decodePersistedTranscriptItem(
            itemJSON,
            chatID: chatID,
            cursor: cursor
        )
        let projectedEventJSON: String? = row["projected_event_json"]
        let projectedText: String = row["projected_text"]
        let createdAt: Double = row["created_at"]
        let summary: String? = row["summary"]
        return PersistedChatTranscriptItem(
            cursor: cursor,
            item: item,
            projectedEventJSON: projectedEventJSON,
            projectedPlainText: projectedText,
            createdAt: Date(timeIntervalSince1970: createdAt),
            summary: summary
        )
    }

    private static func transcriptItemKind(_ item: ChatTranscriptItem) -> String {
        switch item {
        case .message: return "message"
        case .toolCall: return "toolCall"
        case .systemNotice: return "systemNotice"
        case .turnFailure: return "turnFailure"
        }
    }

    private static func transcriptCursor(
        for item: ChatTranscriptItem,
        chatID: ChatID,
        db: Database
    ) throws -> ChatTranscriptCursor? {
        let rows = try Row.fetchAll(
            db,
            sql: """
            SELECT cursor, item_json
            FROM chat_transcript_items
            WHERE chat_id = ? AND item_kind = ?
            ORDER BY cursor DESC;
            """,
            arguments: [chatID.rawValue, transcriptItemKind(item)]
        )
        for row in rows {
            let itemJSON: String = row["item_json"]
            guard itemJSON.data(using: .utf8) != nil else {
                continue
            }
            let persisted: ChatTranscriptItem
            do {
                persisted = try Self.decodePersistedTranscriptItem(
                    itemJSON,
                    chatID: chatID,
                    cursor: ChatTranscriptCursor(rawValue: row["cursor"])
                )
            } catch {
                DebugLog.store("GRDBWikiStore.transcriptCursor decode failed: \(error)")
                continue
            }
            switch (persisted, item) {
            case let (.message(existing), .message(candidate))
                where existing.messageID == candidate.messageID:
                return ChatTranscriptCursor(rawValue: row["cursor"])
            case let (.toolCall(existing), .toolCall(candidate))
                where existing.toolCallID == candidate.toolCallID:
                return ChatTranscriptCursor(rawValue: row["cursor"])
            case let (.turnFailure(existing), .turnFailure(candidate))
                where existing.failureID == candidate.failureID:
                return ChatTranscriptCursor(rawValue: row["cursor"])
            case let (.systemNotice(existing), .systemNotice(candidate))
                where existing.noticeID == candidate.noticeID:
                return ChatTranscriptCursor(rawValue: row["cursor"])
            default:
                continue
            }
        }
        return nil
    }

    /// Decode a persisted item without mutating the database. This is the
    /// legacy page compatibility boundary for a read-only or partially
    /// migrated store. Normal `ChatTranscriptItem` decoding intentionally
    /// remains strict.
    private static func decodePersistedTranscriptItem(
        _ itemJSON: String,
        chatID: ChatID,
        cursor: ChatTranscriptCursor
    ) throws -> ChatTranscriptItem {
        guard let itemData = itemJSON.data(using: .utf8) else {
            throw WikiStoreError.unexpected("invalid persisted chat transcript JSON")
        }
        do {
            return try JSONDecoder().decode(ChatTranscriptItem.self, from: itemData)
        } catch let error as ChatTranscriptItemDecodingError {
            switch error {
            case .missingNoticeIdentity, .missingFailureIdentity:
                let repaired = try Self.rewritingLegacyTranscriptItemJSON(
                    itemJSON,
                    chatID: chatID,
                    cursor: cursor
                )
                return try JSONDecoder().decode(ChatTranscriptItem.self, from: repaired)
            }
        }
    }

    /// Derive the same identifier for migration and read-only compatibility.
    /// The cursor is durable provenance, never a display position.
    private static func legacyTranscriptItemID(
        chatID: ChatID,
        cursor: ChatTranscriptCursor,
        itemKind: String
    ) -> String {
        "chat-transcript-v47:\(itemKind):\(chatID.rawValue):\(cursor.rawValue)"
    }

    private static func rewritingLegacyTranscriptItemJSON(
        _ itemJSON: String,
        chatID: ChatID,
        cursor: ChatTranscriptCursor
    ) throws -> Data {
        let object = try JSONSerialization.jsonObject(with: Data(itemJSON.utf8))
        guard var root = object as? [String: Any] else {
            throw WikiStoreError.unexpected("invalid persisted chat transcript object")
        }

        let cases: [(itemKind: String, payloadKey: String)] = [
            ("systemNotice", "noticeID"),
            ("turnFailure", "failureID"),
        ]
        for candidate in cases {
            guard var associated = root[candidate.itemKind] as? [String: Any],
                  var payload = associated["_0"] as? [String: Any]
            else { continue }

            if payload[candidate.payloadKey] == nil {
                payload[candidate.payloadKey] = Self.legacyTranscriptItemID(
                    chatID: chatID,
                    cursor: cursor,
                    itemKind: candidate.itemKind
                )
                associated["_0"] = payload
                root[candidate.itemKind] = associated
            }
            return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        }
        return Data(itemJSON.utf8)
    }

    private static func assignLegacyTranscriptItemIDsV47(in db: Database) throws {
        let rows = try Row.fetchAll(
            db,
            sql: """
            SELECT chat_id, cursor, item_json
            FROM chat_transcript_items
            WHERE item_kind IN ('systemNotice', 'turnFailure')
            ORDER BY chat_id ASC, cursor ASC;
            """
        )
        for row in rows {
            let chatID = ChatID(rawValue: row["chat_id"])
            let cursor = ChatTranscriptCursor(rawValue: row["cursor"])
            let itemJSON: String = row["item_json"]
            let rewritten = try Self.rewritingLegacyTranscriptItemJSON(
                itemJSON,
                chatID: chatID,
                cursor: cursor
            )
            guard String(data: rewritten, encoding: .utf8) != itemJSON else { continue }
            try db.execute(
                sql: "UPDATE chat_transcript_items SET item_json = ? WHERE chat_id = ? AND cursor = ?;",
                arguments: [String(decoding: rewritten, as: UTF8.self), chatID.rawValue, cursor.rawValue]
            )
        }
    }

    private static func transcriptCreatedAt(for item: ChatTranscriptItem) -> Date? {
        switch item {
        case .message(let message):
            return message.createdAt
        case .toolCall(let toolCall):
            return toolCall.updatedAt
        case .systemNotice(let notice):
            return notice.createdAt
        case .turnFailure(let failure):
            return failure.createdAt
        }
    }

    // MARK: - GRDB implementation helpers

    /// Read a complete ChatSummary from a GRDB Row. Every caller selects the
    /// provider/model and thinking-selection columns so list, get, search, and
    /// File Provider projections preserve the same durable state.
    private static func readChatSummary(from row: Row) -> ChatSummary {
        let acpSessionId: String? = row["acp_session_id"]
        let modelProviderId: String? = row["model_provider_id"]
        let modelId: String? = row["model_id"]
        let configuredThinkingOptionID: String? = row["configured_thinking_option_id"]
        let effectiveThinkingOptionID: String? = row["effective_thinking_option_id"]
        return ChatSummary(
            id: ChatID(rawValue: row["id"]),
            kind: ChatKind(rawValue: row["kind"]) ?? .edit,
            title: row["title"],
            createdAt: Date(timeIntervalSince1970: row["created_at"]),
            updatedAt: Date(timeIntervalSince1970: row["updated_at"]),
            messageCount: row["msg_count"],
            acpSessionId: acpSessionId.map { AcpSessionID(rawValue: $0) },
            modelProviderId: modelProviderId.map { ProviderID(rawValue: $0) },
            modelId: modelId.map { ModelID(rawValue: $0) },
            configuredThinkingOptionID: configuredThinkingOptionID.map {
                ChatConfigurationValueID(rawValue: $0)
            },
            effectiveThinkingOptionID: effectiveThinkingOptionID.map {
                ChatConfigurationValueID(rawValue: $0)
            }
        )
    }


    /// The ingest byte cap (100 MiB). Mirrors `SQLiteWikiStore.ingestByteCap`
    /// — defined locally so GRDBWikiStore is self-contained (no cross-store
    /// reference). Public so tests can assert the cap (e.g. `SourcesTests`).
    public static let ingestByteCap = 100 * 1024 * 1024

    /// Get-or-create an agent by (name, kind), returning its id. Idempotent.
    /// Mirrors `SQLiteWikiStore.ensureAgent`. `db:`-taking so it is safe inside
    /// `mutate`.


    /// Get-or-create an agent by (name, kind), returning its id. Idempotent.
    /// Mirrors `SQLiteWikiStore.ensureAgent`. `db:`-taking so it is safe inside
    /// `mutate`.
    private func ensureAgent(
        name: String, kind: String = "software",
        version: String? = nil, externalRef: String? = nil,
        on db: Database
    ) throws -> String {
        if let id = try String.fetchOne(
            db,
            sql: "SELECT id FROM agents WHERE name = ? AND kind = ? LIMIT 1;",
            arguments: [name, kind]
        ) {
            return id
        }
        let id = ULID.generate()
        try db.execute(sql: """
        INSERT INTO agents (id, kind, name, version, external_ref)
        VALUES (?, ?, ?, ?, ?);
        """, arguments: [id, kind, name, version, externalRef])
        return id
    }

    /// Persists stable normalized agent columns alongside the versioned plan.
    /// Unlike the old name-only lookup, this keeps provider/model snapshots from
    /// one extraction from being reused by another extraction with a new model.
    private func ensureExtractionAgent(
        producer: ExtractionProducer, providerID: ProviderID?, modelID: ModelID?,
        toolVersion: String?, on db: Database
    ) throws -> String {
        let name: String
        let version: String?
        let externalRef: String?
        switch producer {
        case .backend(let backend):
            name = backend.agentName
            version = modelID?.rawValue
            externalRef = providerID?.rawValue
        case .tool(let tool):
            name = tool.rawValue
            version = toolVersion
            externalRef = nil
        case .legacy(let rawTechnique):
            name = rawTechnique ?? ExtractionBackend.legacyAgentName
            version = nil
            externalRef = nil
        case .installedPackage(let package):
            name = "extractor-package:\(package.packageID)"
            version = package.version
            externalRef = package.digest
        case .hostSpeech(let speech):
            name = "\(ExtractionHostSpeechProducer.technique):\(speech.engine)"
            version = speech.localeID
            externalRef = speech.acquisitionFetcher.digest
        }
        if let id = try String.fetchOne(
            db,
            sql: """
            SELECT id FROM agents
            WHERE name = ? AND kind = 'software' AND version IS ? AND external_ref IS ?
            LIMIT 1;
            """,
            arguments: [name, version, externalRef]
        ) {
            return id
        }
        let id = ULID.generate()
        try db.execute(sql: """
        INSERT INTO agents (id, kind, name, version, external_ref)
        VALUES (?, 'software', ?, ?, ?);
        """, arguments: [id, name, version, externalRef])
        return id
    }

    private static func validateDerivedMarkdownRequest(
        origin: SourceMarkdownOrigin, producer: ExtractionProducer?, providerID: ProviderID?,
        modelID: ModelID?, toolVersion: String?
    ) throws {
        switch origin {
        case .user, .source, .revert:
            throw AppendDerivedMarkdownError.nonDerivedOrigin(origin)
        case .extraction, .transcript:
            break
        }
        guard let producer else {
            if modelID != nil { throw AppendDerivedMarkdownError.modelRequiresProviderBackedProducer }
            if providerID != nil { throw AppendDerivedMarkdownError.providerFieldsUnsupportedForLocalTool }
            return
        }
        switch producer {
        case .backend:
            if toolVersion != nil { throw AppendDerivedMarkdownError.toolVersionUnsupportedForBackend }
        case .tool, .legacy:
            if providerID != nil || modelID != nil {
                throw AppendDerivedMarkdownError.providerFieldsUnsupportedForLocalTool
            }
        case .installedPackage(let package):
            if providerID != nil {
                throw AppendDerivedMarkdownError.providerFieldsUnsupportedForLocalTool
            }
            guard package.packageID.isEmpty == false,
                  package.version.isEmpty == false,
                  package.digest.isEmpty == false,
                  package.registrationID.rawValue.isEmpty == false,
                  package.protocolRevision.rawValue > 0 else {
                throw AppendDerivedMarkdownError.invalidInstalledPackageProducer
            }
            // The package may report model metadata. It is not a provider model
            // and therefore does not use `modelID`.
        case .hostSpeech(let speech):
            if providerID != nil || modelID != nil || toolVersion != nil {
                throw AppendDerivedMarkdownError.providerFieldsUnsupportedForLocalTool
            }
            guard speech.engine.isEmpty == false,
                  speech.localeID.isEmpty == false,
                  speech.acquisitionFetcher.packageID.isEmpty == false,
                  speech.acquisitionFetcher.digest.isEmpty == false,
                  speech.acquisitionFetcher.protocolRevision.rawValue > 0 else {
                throw AppendDerivedMarkdownError.invalidHostSpeechProducer
            }
        }
    }

    private static func technique(for producer: ExtractionProducer?) -> String? {
        guard let producer else { return nil }
        switch producer {
        case .backend(let backend): return backend.rawValue
        case .tool(let tool): return tool.rawValue
        case .legacy(let rawTechnique): return rawTechnique
        case .installedPackage(let package): return "extractor-package:\(package.packageID)"
        case .hostSpeech: return ExtractionHostSpeechProducer.technique
        }
    }

    private static func legacyProducer(technique: String?) -> ExtractionProducer? {
        guard let technique else { return nil }
        if let backend = ExtractionBackend(rawValue: technique) { return .backend(backend) }
        if let tool = ExtractionTool(rawValue: technique) { return .tool(tool) }
        return .legacy(rawTechnique: technique)
    }

    private static func producer(for backend: ExtractionBackend) -> ExtractionProducer {
        switch backend {
        case .localPdf2md: return .tool(.pdf2md)
        case .doclingServe: return .tool(.docling)
        case .acp, .anthropic, .gemini: return .backend(backend)
        }
    }

    private static func defaultProviderID(for backend: ExtractionBackend) -> ProviderID? {
        switch backend {
        case .anthropic: return ProviderID(rawValue: "anthropic")
        case .gemini: return ProviderID(rawValue: "gemini")
        case .acp, .localPdf2md, .doclingServe: return nil
        }
    }

    /// CAS-store a markdown body: SHA-256 (UTF-8) → `INSERT OR IGNORE` blob →
    /// return the hex hash. Mirrors `SQLiteWikiStore.storeMarkdownBlob`.


    /// CAS-store a markdown body: SHA-256 (UTF-8) → `INSERT OR IGNORE` blob →
    /// return the hex hash. Mirrors `SQLiteWikiStore.storeMarkdownBlob`.
    private func storeMarkdownBlob(_ content: String, on db: Database) throws -> String {
        let data = Data(content.utf8)
        let hash = portableSHA256( data)
            .map { String(format: "%02x", $0) }.joined()
        try db.execute(sql: """
        INSERT OR IGNORE INTO blobs (hash, byte_size, content) VALUES (?, ?, ?);
        """, arguments: [hash, Int64(data.count), data])
        return hash
    }

    /// The active content version for `sourceID`: prefer the `source-content`
    /// ref, else `MAX(id)` (the default-active rule, §4.3). `db:`-taking.
    /// Mirrors `SQLiteWikiStore.activeContentVersion`.


    /// The active content version for `sourceID`: prefer the `source-content`
    /// ref, else `MAX(id)` (the default-active rule, §4.3). `db:`-taking.
    /// Mirrors `SQLiteWikiStore.activeContentVersion`.
    private func activeContentVersion(sourceID: SourceID, on db: Database) throws -> SourceVersion? {
        let cols = """
        id, source_id, parent_id, blob_hash, mime_type,
        activity_id, external_identity, fetched_at
        """
        if let row = try Row.fetchOne(
            db,
            sql: """
            SELECT \(cols)
            FROM refs r
            JOIN source_versions sv ON sv.id = r.version_id
            WHERE r.kind = 'source-content' AND r.owner_id = ?;
            """,
            arguments: [sourceID.rawValue]
        ) {
            return try Self.readSourceVersion(from: row)
        }
        guard let row = try Row.fetchOne(
            db,
            sql: """
            SELECT \(cols)
            FROM source_versions
            WHERE source_id = ? ORDER BY id DESC LIMIT 1;
            """,
            arguments: [sourceID.rawValue]
        ) else { return nil }
        return try Self.readSourceVersion(from: row)
    }

    /// Public protocol impl: the active content version for `sourceID`.
    /// Routes the read through `dbWriter.read` (the serial reader queue), which
    /// is reentrant-safe from within the private `db:`-taking helper. Mirrors
    /// `SQLiteWikiStore.activeContentVersion(sourceID:)` exactly.
    public func activeContentVersion(sourceID: SourceID) throws -> SourceVersion? {
        try dbWriter.read { db in
            try self.activeContentVersion(sourceID: sourceID, on: db)
        }
    }

    public func initialContentVersion(sourceID: SourceID) throws -> SourceVersion? {
        try dbWriter.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT id, source_id, parent_id, blob_hash, mime_type,
                       activity_id, external_identity, fetched_at
                FROM source_versions
                WHERE source_id = ? AND parent_id IS NULL
                LIMIT 1;
                """,
                arguments: [sourceID.rawValue]
            ) else { return nil }
            return try Self.readSourceVersion(from: row)
        }
    }

    public func sourceVersion(id: SourceVersionID) throws -> SourceVersion? {
        try dbWriter.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT id, source_id, parent_id, blob_hash, mime_type,
                       activity_id, external_identity, fetched_at
                FROM source_versions WHERE id = ?;
                """,
                arguments: [id.rawValue]
            ) else { return nil }
            return try Self.readSourceVersion(from: row)
        }
    }

    /// The `generation` of the `source-content` ref for `sourceID`, or nil.
    /// Mirrors `SQLiteWikiStore.refGeneration`.


    /// The `generation` of the `source-content` ref for `sourceID`, or nil.
    /// Mirrors `SQLiteWikiStore.refGeneration`.
    private func refGeneration(sourceID: SourceID, on db: Database) throws -> Int? {
        try Int.fetchOne(
            db,
            sql: "SELECT generation FROM refs WHERE kind = 'source-content' AND owner_id = ?;",
            arguments: [sourceID.rawValue]
        )
    }

    /// Decode a `source_versions` row (named columns) into a `SourceVersion`.
    /// NULLable columns read as optionals via `row["col"]`.


    /// Decode a `source_versions` row (named columns) into a `SourceVersion`.
    /// NULLable columns read as optionals via `row["col"]`.
    private static func readSourceVersion(from row: Row) throws -> SourceVersion {
        let id: String = row["id"]
        let sourceIDStr: String = row["source_id"]
        let parentID: String? = row["parent_id"]
        let blobHash: String? = row["blob_hash"]
        let mimeType: String? = row["mime_type"]
        let activityID: String? = row["activity_id"]
        let externalIdentity: String? = row["external_identity"]
        let fetchedAt: Double = row["fetched_at"]
        return SourceVersion(
            id: SourceVersionID(rawValue: id),
            sourceID: SourceID(rawValue: sourceIDStr),
            parentID: parentID.map(SourceVersionID.init(rawValue:)),
            blobHash: blobHash,
            mimeType: mimeType,
            activityID: activityID,
            externalIdentity: externalIdentity,
            fetchedAt: Date(timeIntervalSince1970: fetchedAt)
        )
    }

    /// The shared SELECT-list + LEFT JOIN that resolves a CAS'd markdown row's
    /// content from its blob (the resolved-body invariant). Column order MUST
    /// stay in lockstep with `readMarkdownVersion(from:)`. The resolved body
    /// is aliased `body` so it is accessible by name (POSITIONAL access on a
    /// COALESCE expression without an alias is fragile).


    /// The shared SELECT-list + LEFT JOIN that resolves a CAS'd markdown row's
    /// content from its blob (the resolved-body invariant). Column order MUST
    /// stay in lockstep with `readMarkdownVersion(from:)`. The resolved body
    /// is aliased `body` so it is accessible by name (POSITIONAL access on a
    /// COALESCE expression without an alias is fragile).
    private static let smvSelectColumns = """
    smv.id, smv.file_id, smv.parent_id,
    COALESCE(CAST(b.content AS TEXT), '') AS body,
    smv.origin, smv.note, smv.created_at,
    smv.activity_id, smv.source_version_id, smv.blob_hash, smv.mime_type,
    smv.technique
    """

    private static let smvBlobJoin = "LEFT JOIN blobs b ON b.hash = smv.blob_hash"

    /// Read one `source_markdown_versions` row from a GRDB `Row` (named columns
    /// — `body` is the aliased COALESCE expression from `smvSelectColumns`).
    /// Mirrors `sourceMarkdownVersion(from:)`.


    /// Read one `source_markdown_versions` row from a GRDB `Row` (named columns
    /// — `body` is the aliased COALESCE expression from `smvSelectColumns`).
    /// Mirrors `sourceMarkdownVersion(from:)`.
    private static func readMarkdownVersion(from row: Row) -> SourceMarkdownVersion {
        let parentID: String? = row["parent_id"]
        let content: String = row["body"]
        let originRaw: String = row["origin"]
        let note: String? = row["note"]
        let createdAt: Double = row["created_at"]
        let activityID: String? = row["activity_id"]
        let sourceVersionID: String? = row["source_version_id"]
        let blobHash: String? = row["blob_hash"]
        let mimeType: String = row["mime_type"]
        let technique: String? = row["technique"]
        return SourceMarkdownVersion(
            id: SourceMarkdownVersionID(rawValue: row["id"]),
            sourceID: SourceID(rawValue: row["file_id"]),
            parentID: parentID.map(SourceMarkdownVersionID.init(rawValue:)),
            content: content,
            origin: SourceMarkdownOrigin(rawValue: originRaw) ?? .extraction,
            note: note,
            createdAt: Date(timeIntervalSince1970: createdAt),
            activityID: activityID,
            sourceVersionID: sourceVersionID.map(SourceVersionID.init(rawValue:)),
            blobHash: blobHash,
            mimeType: mimeType.isEmpty ? MimeType.markdown : mimeType,
            technique: technique
        )
    }

    /// UPSERT the `source_search` FTS backing row (title + body). The FTS5
    /// triggers on `source_search` keep `sources_fts` fresh. Best-effort: a
    /// failure is logged, never thrown (mirrors SQLiteWikiStore's `try?` guard).


    /// UPSERT the `source_search` FTS backing row (title + body). The FTS5
    /// triggers on `source_search` keep `sources_fts` fresh. Best-effort: a
    /// failure is logged, never thrown (mirrors SQLiteWikiStore's `try?` guard).
    private func upsertSourceSearch(sourceID: SourceID, body: String, on db: Database) {
        guard let title = DebugLog.trying("upsertSourceSearch", operation: {
            try String.fetchOne(
                db,
                sql: "SELECT COALESCE(display_name, filename) FROM sources WHERE id = ?;",
                arguments: [sourceID.rawValue]
            )
        }) else { return }
        do {
            try db.execute(sql: """
            INSERT OR REPLACE INTO source_search (source_id, title, body) VALUES (?, ?, ?);
            """, arguments: [sourceID.rawValue, title, body])
        } catch {
            DebugLog.store("GRDBWikiStore.upsertSourceSearch[\(sourceID.rawValue)] failed: \(error)")
        }
    }

    /// Whether the embedder is loaded — the semantic-cosine gate now that
    /// the C scalar target is retired (issue #628). Best-effort re-embed still
    /// routes through `EmbeddingService.isAvailable` directly (no separate
    /// probe).


    // MARK: - Source embedding certificates

    /// Test-only recorder for the existing CAS scheduling contract.
    var reembedInterceptor: (@Sendable (SourceID, String) -> Void)?

    private static let sourceEmbeddingHeadJoin = """
        LEFT JOIN source_markdown_versions smv ON smv.id = COALESCE(
            (SELECT r.version_id FROM refs r
             JOIN source_markdown_versions active ON active.id = r.version_id AND active.file_id = s.id
             WHERE r.kind = 'source-derived' AND r.owner_id = s.id),
            (SELECT MAX(previous.id) FROM source_markdown_versions previous WHERE previous.file_id = s.id))
        """

    private static let sourceEmbeddingTitleSQL = "COALESCE(s.display_name, s.filename)"
    private static let sourceEmbeddingKindSQL = """
        CASE
            WHEN smv.id IS NULL THEN '\(SourceEmbeddingMarkdownIdentity.Kind.absent.rawValue)'
            WHEN smv.blob_hash IS NULL THEN '\(SourceEmbeddingMarkdownIdentity.Kind.legacy.rawValue)'
            ELSE '\(SourceEmbeddingMarkdownIdentity.Kind.blob.rawValue)'
        END
        """

    /// A matching certificate is authoritative even if a writer left a wake hint.
    /// Recovery, the commit-time gate, and semantic search use this comparison.
    private static func sourceEmbeddingMatchesSQL(model: String) -> String {
        """
        COALESCE(
            se.markdown_kind = (\(sourceEmbeddingKindSQL))
            AND se.blob_hash IS smv.blob_hash
            AND (smv.blob_hash IS NOT NULL OR se.markdown_version_id IS smv.id)
            AND se.title_bytes = CAST(\(sourceEmbeddingTitleSQL) AS BLOB)
            AND se.embedder = \(model)
            AND se.chunk_revision = \(SourceEmbeddingIdentity.currentChunkRevision)
            AND se.chunk_count = (SELECT COUNT(*) FROM source_chunks sc WHERE sc.source_id = s.id),
            0
        )
        """
    }

    private static let storedEmbeddingModelSQL = "(SELECT embedder FROM embedding_meta WHERE id = 1)"

    /// Update the hint in the content transaction, retaining the previous
    /// certificate. A → B → A can reuse A if B never replaced its chunks.
    private static func updateSourceEmbeddingHint(
        _ sourceID: SourceID, repeatedBody: Bool = false, on db: Database
    ) throws {
        try db.execute(sql: """
            INSERT INTO source_embedding_state (source_id, pending)
            SELECT s.id, NOT \(sourceEmbeddingMatchesSQL(model: storedEmbeddingModelSQL))
            FROM sources s
            \(sourceEmbeddingHeadJoin)
            LEFT JOIN source_embedding_state se ON se.source_id = s.id
            WHERE s.id = ?
            ON CONFLICT(source_id) DO UPDATE SET pending = excluded.pending
            WHERE NOT ? OR source_embedding_state.pending != excluded.pending;
            """, arguments: [sourceID.rawValue, repeatedBody])
    }

    private static func recordSourceMarkdownEmbeddingChange(
        _ sourceID: SourceID, previousHash: String?, newHash: String, on db: Database
    ) throws {
        // Equal adjacent hashes can avoid repeating the hint write. Only the
        // certificate comparison can suppress inference.
        try updateSourceEmbeddingHint(sourceID, repeatedBody: previousHash == newHash, on: db)
    }

    private static func sourceEmbeddingTitle(_ sourceID: SourceID, on db: Database) throws -> Data? {
        try Data.fetchOne(db, sql: """
            SELECT CAST(\(sourceEmbeddingTitleSQL) AS BLOB) FROM sources s WHERE s.id = ?;
            """, arguments: [sourceID.rawValue])
    }

    private static func recordSourceEmbeddingTitleChange(
        _ sourceID: SourceID, previous: Data?, on db: Database
    ) throws -> Bool {
        guard let current = try sourceEmbeddingTitle(sourceID, on: db), current != previous else {
            return false
        }
        try updateSourceEmbeddingHint(sourceID, on: db)
        return true
    }

    /// A specific source can be checked directly, or a batch paged using `after`.
    public func sourceEmbeddingWork(
        model: SourceEmbeddingModel, kind: SourceEmbeddingWorkKind, limit: Int,
        after: SourceID? = nil, sourceID: SourceID? = nil
    ) throws -> [SourceID] {
        guard limit > 0 else { return [] }
        let sourceFilter = sourceID == nil ? "s.id > ?" : "s.id = ?"
        let classification = switch kind {
        case .upgrade:
            """
            (se.cutover = 1 OR (se.source_id IS NULL AND NOT EXISTS (
                SELECT 1 FROM source_chunks sc WHERE sc.source_id = s.id
            )))
            """
        case .recovery:
            "se.cutover = 0"
        case .readiness:
            "se.source_id IS NOT NULL"
        }
        return try dbWriter.read { db in
            try String.fetchAll(db, sql: """
                SELECT s.id
                FROM sources s
                \(Self.sourceEmbeddingHeadJoin)
                LEFT JOIN source_embedding_state se ON se.source_id = s.id
                WHERE \(sourceFilter) AND \(classification)
                  AND NOT \(Self.sourceEmbeddingMatchesSQL(model: "?"))
                ORDER BY s.id
                LIMIT ?;
                """, arguments: [sourceID?.rawValue ?? after?.rawValue ?? "", model.identifier, limit])
                .map(SourceID.init(rawValue:))
        }
    }

    /// A superseded upgrade item counts as visited. Its current input remains
    /// eligible for the ordinary recovery pass while the model still matches.
    public func markSourceUpgradeVisited(sourceID: SourceID, model: SourceEmbeddingModel) throws {
        try mutate(event: { _ in nil }) { db in
            try db.execute(sql: """
                INSERT INTO source_embedding_state (source_id, pending)
                SELECT id, 1 FROM sources
                WHERE id = ? AND \(Self.storedEmbeddingModelSQL) = ?
                ON CONFLICT(source_id) DO UPDATE SET cutover = 0;
                """, arguments: [sourceID.rawValue, model.identifier])
        }
    }

    private func sourceEmbeddingRow(
        sourceID: SourceID, model: String, on db: Database
    ) throws -> Row? {
        try Row.fetchOne(db, sql: """
            SELECT smv.id AS markdown_id, smv.blob_hash,
                   \(Self.sourceEmbeddingTitleSQL) AS title,
                   CAST(\(Self.sourceEmbeddingTitleSQL) AS BLOB) AS title_bytes,
                   \(Self.sourceEmbeddingMatchesSQL(model: "?")) AS is_current
            FROM sources s
            \(Self.sourceEmbeddingHeadJoin)
            LEFT JOIN source_embedding_state se ON se.source_id = s.id
            WHERE s.id = ?;
            """, arguments: [model, sourceID.rawValue])
    }

    private static func sourceEmbeddingIdentity(row: Row, model: String) -> SourceEmbeddingIdentity {
        let rawVersionID: String? = row["markdown_id"]
        let blobHash: String? = row["blob_hash"]
        let markdown: SourceEmbeddingMarkdownIdentity
        if let blobHash {
            markdown = .blob(blobHash)
        } else if let rawVersionID {
            markdown = .legacy(SourceMarkdownVersionID(rawValue: rawVersionID))
        } else {
            markdown = .absent
        }
        return SourceEmbeddingIdentity(
            markdown: markdown, titleBytes: row["title_bytes"], embedder: model,
            chunkRevision: SourceEmbeddingIdentity.currentChunkRevision)
    }

    public func sourceEmbeddingSnapshot(
        sourceID: SourceID, model: SourceEmbeddingModel
    ) throws -> SourceEmbeddingSnapshot? {
        try dbWriter.read { db in
            guard let row = try sourceEmbeddingRow(
                sourceID: sourceID, model: model.identifier, on: db
            ), !(row["is_current"] as Bool) else { return nil }
            let identity = Self.sourceEmbeddingIdentity(row: row, model: model.identifier)
            let body: String
            if case .blob(let hash) = identity.markdown {
                guard let resolved = try String.fetchOne(db, sql: """
                    SELECT CAST(content AS TEXT) FROM blobs WHERE hash = ?;
                    """, arguments: [hash]) else {
                    throw WikiStoreError.unexpected("Unresolved Markdown blob for source \(sourceID.rawValue)")
                }
                body = resolved
            } else {
                // Matches processedMarkdownHead for absent and hashless legacy bodies.
                body = ""
            }
            let rawVersionID: String? = row["markdown_id"]
            return SourceEmbeddingSnapshot(
                sourceID: sourceID, activeVersionID: rawVersionID.map(SourceMarkdownVersionID.init(rawValue:)),
                body: body, title: row["title"], identity: identity)
        }
    }

    public func publishSourceEmbedding(
        _ snapshot: SourceEmbeddingSnapshot, chunks: [Data]
    ) throws -> SourceEmbeddingPublication {
        try mutate(event: { _ in nil }) { db in
            let identity = snapshot.identity
            guard let row = try sourceEmbeddingRow(
                sourceID: snapshot.sourceID, model: identity.embedder, on: db
            ) else { return .deleted }
            guard try String.fetchOne(db, sql: "SELECT \(Self.storedEmbeddingModelSQL);") == identity.embedder else {
                return .modelMismatch
            }
            guard Self.sourceEmbeddingIdentity(row: row, model: identity.embedder) == identity else {
                return .superseded
            }
            if row["is_current"] as Bool { return .alreadyCurrent }

            try Self.replaceSourceChunks(id: snapshot.sourceID, chunks: chunks, on: db)
            try db.execute(sql: """
                INSERT INTO source_embedding_state
                  (source_id, markdown_version_id, markdown_kind, blob_hash, title_bytes,
                   embedder, chunk_revision, chunk_count, pending, cutover)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0, 0)
                ON CONFLICT(source_id) DO UPDATE SET
                  markdown_version_id = excluded.markdown_version_id,
                  markdown_kind = excluded.markdown_kind,
                  blob_hash = excluded.blob_hash,
                  title_bytes = excluded.title_bytes,
                  embedder = excluded.embedder,
                  chunk_revision = excluded.chunk_revision,
                  chunk_count = excluded.chunk_count,
                  pending = 0,
                  cutover = 0;
                """, arguments: [
                    snapshot.sourceID.rawValue, snapshot.activeVersionID?.rawValue, identity.markdown.kind.rawValue,
                    identity.markdown.blobHash, identity.titleBytes, identity.embedder, identity.chunkRevision, chunks.count,
                ])
            return .published
        }
    }

    public func reembedSourceIfNeeded(
        sourceID: SourceID,
        model: SourceEmbeddingModel,
        shouldCancel: @escaping @Sendable () -> Bool = { false },
        withPublication: @Sendable (@Sendable () throws -> SourceEmbeddingPublication) throws -> SourceEmbeddingPublication? = { try $0() }
    ) throws -> SourceEmbeddingPublication? {
        try runSourceEmbedding(
            sourceID: sourceID, model: model, reconcile: false,
            shouldCancel: shouldCancel, withPublication: withPublication)
    }

    /// Retire this store incarnation's in-memory job admission before its
    /// owner drains outstanding publication and removes database artifacts.
    public func retireSourceEmbeddingJobs() {
        sourceEmbeddingLock.withLock { sourceEmbeddingRetired = true }
    }

    public var hasActiveSourceEmbeddingJobs: Bool {
        sourceEmbeddingLock.withLock { !activeSourceEmbeddings.isEmpty }
    }

    private func runSourceEmbedding(
        sourceID: SourceID,
        model: SourceEmbeddingModel,
        reconcile: Bool,
        shouldCancel: @escaping @Sendable () -> Bool,
        withPublication: @Sendable (@Sendable () throws -> SourceEmbeddingPublication) throws -> SourceEmbeddingPublication?
    ) throws -> SourceEmbeddingPublication? {
        // Never wait for another source job while serving an append. Its result
        // will either match the new input or leave the committed work eligible.
        let admitted = sourceEmbeddingLock.withLock {
            !sourceEmbeddingRetired && activeSourceEmbeddings.insert(sourceID).inserted
        }
        guard admitted else { return nil }
        defer { sourceEmbeddingLock.withLock { _ = activeSourceEmbeddings.remove(sourceID) } }
        let cancelled: @Sendable () -> Bool = { [self] in
            shouldCancel() || sourceEmbeddingLock.withLock { sourceEmbeddingRetired }
        }
        guard !cancelled() else { return nil }
        if reconcile {
            guard !dbWriter.unsafeReentrantWrite({ $0.isInsideTransaction }) else {
                DebugLog.store("Source embedding deferred until outer commit for \(sourceID.rawValue)")
                return nil
            }
            guard sourceEmbeddingModelProvider()?.identifier == model.identifier else { return .modelMismatch }
            try reconcileEmbeddingModel(model.identifier)
        }
        guard let snapshot = try sourceEmbeddingSnapshot(sourceID: sourceID, model: model) else {
            return .alreadyCurrent
        }
        guard let chunks = model.embedChunks(for: snapshot.text, shouldCancel: cancelled), !cancelled() else { return nil }
        return try withPublication { try self.publishSourceEmbedding(snapshot, chunks: chunks) }
    }

    /// Standalone callers run this after their outermost commit. The model uses
    /// the current committed snapshot, which may already be a newer version.
    private func reembedSource(sourceID: SourceID) {
        guard sourceEmbeddingPolicy == .synchronous else { return }
        do {
            if let reembedInterceptor {
                reembedInterceptor(sourceID, try processedMarkdownHead(sourceID: sourceID)?.content ?? "")
                return
            }
            guard let model = sourceEmbeddingModelProvider() else { return }
            let result = try runSourceEmbedding(
                sourceID: sourceID, model: model, reconcile: true,
                shouldCancel: { false }, withPublication: { try $0() })
            if result == .modelMismatch {
                DebugLog.store("Source embedding model changed before publication for \(sourceID.rawValue)")
            }
        } catch {
            DebugLog.store("Source embedding for \(sourceID.rawValue) failed: \(error)")
        }
    }

    /// The `version_id` of the `source-derived` ref for `sourceID`, or nil.
    /// Mirrors `SQLiteWikiStore.markdownDerivedRef`.


    /// The `version_id` of the `source-derived` ref for `sourceID`, or nil.
    /// Mirrors `SQLiteWikiStore.markdownDerivedRef`.
    private func markdownDerivedRef(sourceID: SourceID, on db: Database) throws -> SourceMarkdownVersionID? {
        try String.fetchOne(
            db,
            sql: "SELECT version_id FROM refs WHERE kind = 'source-derived' AND owner_id = ?;",
            arguments: [sourceID.rawValue]
        ).map(SourceMarkdownVersionID.init(rawValue:))
    }

    /// The current `generation` of the `source-derived` ref, or nil.
    /// Mirrors `SQLiteWikiStore.markdownDerivedGeneration`.


    /// The current `generation` of the `source-derived` ref, or nil.
    /// Mirrors `SQLiteWikiStore.markdownDerivedGeneration`.
    private func markdownDerivedGeneration(sourceID: SourceID, on db: Database) throws -> Int? {
        try Int.fetchOne(
            db,
            sql: "SELECT generation FROM refs WHERE kind = 'source-derived' AND owner_id = ?;",
            arguments: [sourceID.rawValue]
        )
    }

    /// UPSERT the `source-derived` ref (generation + 1). `db:`-taking.
    /// Mirrors `SQLiteWikiStore.upsertMarkdownDerivedRef`.
    /// CONTRACT: caller is inside `mutate`.


    /// UPSERT the `source-derived` ref (generation + 1). `db:`-taking.
    /// Mirrors `SQLiteWikiStore.upsertMarkdownDerivedRef`.
    /// CONTRACT: caller is inside `mutate`.
    private func upsertMarkdownDerivedRef(
        sourceID: SourceID, versionID: SourceMarkdownVersionID, now: Double, on db: Database
    ) throws {
        let prevGeneration = try markdownDerivedGeneration(sourceID: sourceID, on: db)
        let nextGeneration = (prevGeneration ?? 0) + 1
        try db.execute(sql: """
        INSERT INTO refs (kind, owner_id, version_id, generation, updated_at)
        VALUES ('source-derived', ?, ?, ?, ?)
        ON CONFLICT(kind, owner_id) DO UPDATE SET
            version_id = excluded.version_id,
            generation = excluded.generation,
            updated_at = excluded.updated_at;
        """, arguments: [sourceID.rawValue, versionID.rawValue, Int64(nextGeneration), now])
    }


    /// Decode an origin row. NULL activity/agent columns degrade gracefully
    /// (matches `pageOriginFrom(row:)` for pages). Position 0..7 mirrors the
    /// SELECT column order in `sourceOrigin`/`sourceEditHistory`. `sv.id` and
    /// `sv.fetched_at` are NOT NULL per the `source_versions` schema; the
    /// LEFT-joined columns can be NULL. Position 7 is the `runTitle` subquery
    /// (#745) — NULL for non-chat agents or when the chat has been deleted.
    private static func originFrom(row: Row) -> SourceOrigin {
        let versionID = SourceVersionID(rawValue: (row[0] as String?) ?? "")
        let agentName: String? = row[1]
        let agentKind: String? = row[2]
        let activityKind: String? = row[3]
        let plan: String? = row[4]
        let externalRef: String? = row[5]
        let externalIdentity: String? = row[6]
        let fetchedAt: Double = (row[7] as Double?) ?? 0
        let runTitle: String? = row[8]
        return SourceOrigin(
            versionID: versionID,
            agentName: agentName ?? "unknown",
            agentKind: agentKind ?? "software",
            activityKind: activityKind ?? "import",
            plan: plan,
            externalRef: externalRef,
            externalIdentity: externalIdentity,
            runTitle: runTitle,
            fetchedAt: Date(timeIntervalSince1970: fetchedAt)
        )
    }


    /// Fetch one source summary by id on an open `db`. `db:`-taking so it is
    /// safe inside `mutate`. Mirrors `SQLiteWikiStore.getSource`.
    private static func getSourceSummary(id: SourceID, on db: Database) throws -> SourceSummary {
        guard let row = try Row.fetchOne(
            db,
            sql: """
            SELECT id, filename, ext, mime_type, byte_size, created_at, updated_at, version,
                   external_item_key, external_item_title, display_name, role
            FROM sources WHERE id = ?;
            """,
            arguments: [id.rawValue]
        ) else {
            throw WikiStoreError.sourceNotFound(id)
        }
        return try Self.readSourceSummary(from: row)
    }

    /// Post-commit FTS upsert for `source_search` (opens its own write so it
    /// must be called AFTER `mutate` returns, never inside).


    /// `db:`-taking HEAD read for use inside `mutate` (cannot call the public
    /// `processedMarkdownHead` — it re-enters `dbWriter.read` and deadlocks).
    private func processedMarkdownHead(sourceID: SourceID, on db: Database) throws -> SourceMarkdownVersion? {
        if let row = try Row.fetchOne(
            db,
            sql: """
            SELECT \(Self.smvSelectColumns)
            FROM refs r
            JOIN source_markdown_versions smv ON smv.id = r.version_id
            \(Self.smvBlobJoin)
            WHERE r.kind = 'source-derived' AND r.owner_id = ?;
            """,
            arguments: [sourceID.rawValue]
        ) {
            return Self.readMarkdownVersion(from: row)
        }
        guard let row = try Row.fetchOne(
            db,
            sql: """
            SELECT \(Self.smvSelectColumns)
            FROM source_markdown_versions smv
            \(Self.smvBlobJoin)
            WHERE smv.file_id = ? ORDER BY smv.id DESC LIMIT 1;
            """,
            arguments: [sourceID.rawValue]
        ) else { return nil }
        return Self.readMarkdownVersion(from: row)
    }


    /// Inline append for the revert fallback (target had no blob_hash). `db:`-
    /// taking; emits FTS inline. The caller's post-commit re-embed runs on
    /// `result.content`.
    private func appendProcessedMarkdownInline(
        sourceID: SourceID, content: String,
        origin: SourceMarkdownOrigin, note: String?, technique: String?,
        parentID: SourceMarkdownVersionID?, db: Database
    ) throws -> SourceMarkdownVersion {
        let id = SourceMarkdownVersionID(rawValue: ULID.generate())
        let now = Date()
        let blobHash = try self.storeMarkdownBlob(content, on: db)
        try db.execute(sql: """
        INSERT INTO source_markdown_versions
          (id, file_id, parent_id, origin, note, created_at,
           blob_hash, mime_type, technique)
        VALUES (?, ?, ?, ?, ?, ?, ?, 'text/markdown', ?);
        """, arguments: [id.rawValue, sourceID.rawValue, parentID?.rawValue,
                        origin.rawValue, note, now.timeIntervalSince1970,
                        blobHash, technique])
        self.upsertSourceSearch(sourceID: sourceID, body: content, on: db)
        return SourceMarkdownVersion(
            id: id, sourceID: sourceID, parentID: parentID,
            content: content, origin: origin, note: note, createdAt: now,
            blobHash: blobHash, mimeType: MimeType.markdown, technique: technique
        )
    }

    /// Static version of `pageHeadVersionIDLocked` that operates on a `Database`
    /// handle (usable inside `mutate`/`read` bodies). Mirrors
    /// `SQLiteWikiStore.pageHeadVersionIDLocked`.
    private static func pageHeadVersionIDLocked(pageID: PageID, on db: Database) throws -> PageVersionID? {
        // Try the explicit ref first.
        if let vid = try String.fetchOne(
            db,
            sql: "SELECT version_id FROM refs WHERE kind = 'page-content' AND owner_id = ?;",
            arguments: [pageID.rawValue]
        ) {
            return PageVersionID(rawValue: vid)
        }
        // No ref → default-active = MAX(id) for this page.
        DebugLog.store("pageHeadVersionIDLocked: MAX(id) fallback for page \(pageID.rawValue) — no page-content ref found (should not happen after v34 migration)")
        return try String.fetchOne(
            db,
            sql: "SELECT id FROM page_versions WHERE page_id = ? ORDER BY id DESC LIMIT 1;",
            arguments: [pageID.rawValue]
        ).map(PageVersionID.init(rawValue:))
    }

    /// Internal: resolve the workspace's current version for a page.
    /// Returns nil if the page has no workspace_ref or if the page is staged as
    /// a created page (version_id is NULL — content lives in blob_hash).


    /// Internal: resolve the workspace's current version for a page.
    /// Returns nil if the page has no workspace_ref or if the page is staged as
    /// a created page (version_id is NULL — content lives in blob_hash).
    private static func workspacePageVersionLocked(
        workspaceID: WorkspaceID, pageID: PageID, on db: Database
    ) throws -> PageVersionID? {
        try String.fetchOne(
            db,
            sql: """
            SELECT version_id FROM workspace_refs
            WHERE workspace_id = ? AND kind = 'page-content' AND owner_id = ?;
            """,
            arguments: [workspaceID.rawValue, pageID.rawValue]
        ).map(PageVersionID.init(rawValue:))
        // NOTE: SQLiteWikiStore returns nil when version_id column is NULL.
        // GRDB's String.fetchOne returns nil for both "no row" and "NULL value",
        // which matches the desired behavior exactly.
    }

    /// Fetch the body text of a page version from its blob.


    /// Fetch the body text of a page version from its blob.
    private func fetchVersionBody(db: Database, versionID: PageVersionID) throws -> String {
        guard let row = try Row.fetchOne(db, sql: """
        SELECT b.content FROM page_versions pv
        JOIN blobs b ON b.hash = pv.blob_hash
        WHERE pv.id = ?;
        """, arguments: [versionID.rawValue]) else {
            throw WikiStoreError.unexpected("version \(versionID) not found")
        }
        let data: Data = row["content"]
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// Coalescing window for autosave amend (Phase 4). Same-actor saves within
    /// this window amend the head version in place instead of appending.


    /// Coalescing window for autosave amend (Phase 4). Same-actor saves within
    /// this window amend the head version in place instead of appending.
    /// Default same-actor amend window. Tests widen the instance property to
    /// remove the wall-clock race; production always uses the default.
    static let defaultAmendCoalescingWindow: TimeInterval = 5.0
    var amendCoalescingWindow: TimeInterval = GRDBWikiStore.defaultAmendCoalescingWindow

    /// Attempt to amend the head page version in place instead of appending.
    /// Returns the (unchanged) version id if amend succeeded, or nil to fall
    /// through to the append path. All five conditions must hold:
    /// 1. Same actor (pages.last_edited_by == incoming lastEditedBy).
    /// 2. Head saved within the coalescing window.
    /// 3. Head has no children (no parent_id/merge_parent_id points at it).
    /// 4. No workspace_refs row references the head.
    /// 5. Blind-write guard: pages.body_markdown matches the head blob.


    /// Attempt to amend the head page version in place instead of appending.
    /// Returns the (unchanged) version id if amend succeeded, or nil to fall
    /// through to the append path. All five conditions must hold:
    /// 1. Same actor (pages.last_edited_by == incoming lastEditedBy).
    /// 2. Head saved within the coalescing window.
    /// 3. Head has no children (no parent_id/merge_parent_id points at it).
    /// 4. No workspace_refs row references the head.
    /// 5. Blind-write guard: pages.body_markdown matches the head blob.
    private func tryAmendPageVersion(
        db: Database, pageID: PageID, head: PageVersionID?, title: String, slug: String,
        body: String, bodyData: Data, hash: String,
        lastEditedBy: String?, provenance: [PageVersionSourceInput], now: Date, nowTS: Double
    ) throws -> PageVersionID? {
        // Need a head to amend.
        guard let head else { return nil }

        // Provenance is immutable evidence. Amending is valid only when the
        // caller supplied exactly the already-attached edge set.
        let existingProvenance = try Row.fetchAll(
            db,
            sql: """
            SELECT source_id, role FROM page_version_sources
            WHERE page_version_id = ? ORDER BY role, source_id;
            """,
            arguments: [head.rawValue]
        ).map { row -> PageVersionSourceInput in
            let rawRole: String = row["role"]
            guard let role = PageVersionSourceRole(rawValue: rawRole) else {
                throw MetadataStoreError.unknownPageVersionSourceRole(rawRole)
            }
            return PageVersionSourceInput(sourceID: SourceID(rawValue: row["source_id"]), role: role)
        }
        guard existingProvenance == provenance else { return nil }

        // 1. Same-actor check.
        guard let lastEditedBy else { return nil }
        guard let existingActor = try String.fetchOne(
            db, sql: "SELECT last_edited_by FROM pages WHERE id = ?;",
            arguments: [pageID.rawValue]
        ), existingActor == lastEditedBy else { return nil }

        // 2. Within the coalescing window.
        guard let savedAt = try Double.fetchOne(
            db, sql: "SELECT saved_at FROM page_versions WHERE id = ?;",
            arguments: [head.rawValue]
        ) else { return nil }
        let elapsed = nowTS - savedAt
        guard elapsed >= 0 && elapsed <= amendCoalescingWindow else { return nil }

        // 3. Head has no children.
        let childCount = try Int.fetchOne(
            db, sql: "SELECT COUNT(*) FROM page_versions WHERE parent_id = ? OR merge_parent_id = ?;",
            arguments: [head.rawValue, head.rawValue]
        ) ?? 0
        guard childCount == 0 else { return nil }

        // 4. No workspace_refs row references the head.
        let wsCount = try Int.fetchOne(
            db, sql: "SELECT COUNT(*) FROM workspace_refs WHERE version_id = ? OR base_version_id = ?;",
            arguments: [head.rawValue, head.rawValue]
        ) ?? 0
        guard wsCount == 0 else { return nil }

        // 5. Blind-write guard: pages.body_markdown must match the head blob.
        guard let headBlobRow = try Row.fetchOne(db, sql: """
        SELECT b.content FROM page_versions pv
        JOIN blobs b ON b.hash = pv.blob_hash
        WHERE pv.id = ?;
        """, arguments: [head.rawValue]) else { return nil }
        let headBlobData: Data = headBlobRow["content"]
        guard let mirrorBody = try String.fetchOne(
            db, sql: "SELECT body_markdown FROM pages WHERE id = ?;",
            arguments: [pageID.rawValue]
        ) else { return nil }
        guard Data(mirrorBody.utf8) == headBlobData else { return nil }

        // All conditions hold — amend in place.
        DebugLog.store("appendPageVersion: amending head \(head) for page \(pageID.rawValue) (same-actor coalescing, \(String(format: "%.2f", elapsed))s since last save)")

        // Insert the new blob.
        try db.execute(sql: """
        INSERT OR IGNORE INTO blobs (hash, byte_size, content) VALUES (?, ?, ?);
        """, arguments: [hash, Int64(bodyData.count), bodyData])

        // Update the head version's blob_hash + title in place.
        try db.execute(sql: """
        UPDATE page_versions SET blob_hash = ?, title = ? WHERE id = ?;
        """, arguments: [hash, title, head.rawValue])

        // Update the denormalized pages mirror.
        try db.execute(sql: """
        UPDATE pages
        SET title = ?, slug = ?, body_markdown = ?,
            updated_at = ?, version = version + 1, last_edited_by = ?
        WHERE id = ?;
        """, arguments: [title, slug, body, nowTS, lastEditedBy, pageID.rawValue])
        guard db.changesCount > 0 else { throw WikiStoreError.notFound(pageID) }

        // Bump the page-content ref generation.
        try db.execute(sql: """
        INSERT INTO refs (kind, owner_id, version_id, generation, updated_at)
        VALUES ('page-content', ?, ?, 1, ?)
        ON CONFLICT(kind, owner_id) DO UPDATE SET
            version_id = excluded.version_id,
            generation = generation + 1,
            updated_at = excluded.updated_at;
        """, arguments: [pageID.rawValue, head.rawValue, nowTS])

        return head
    }

    /// #763: resolve the agent identity from a workspace-staged page version's
    /// activity (created by `workspaceWritePage` with the real author). Falls
    /// back to `legacyImportAgentID` when no workspace version or agent is
    /// found (genuinely degraded path — same as pre-#763).
    private func workspaceVersionAgentID(
        db: Database, pageID: PageID
    ) throws -> String {
        if let row = try Row.fetchOne(
            db, sql: """
            SELECT a.id, a.name, a.kind FROM workspace_refs wr
            LEFT JOIN page_versions pv ON pv.id = wr.version_id
            LEFT JOIN activities act ON act.id = pv.activity_id
            LEFT JOIN agents a ON a.id = act.agent_id
            WHERE wr.kind = 'page-content' AND wr.owner_id = ?
            ORDER BY wr.updated_at DESC LIMIT 1;
            """, arguments: [pageID.rawValue]
        ), let name = row["name"] as String?,
           let kind = row["kind"] as String? {
            return try ensureAgent(name: name, kind: kind, on: db)
        }
        return try legacyImportAgentID(on: db)
    }

    /// Fast-forward an existing page: repoint the main page-content ref to the
    /// workspace's version + update the pages mirror from the version's blob.


    /// Fast-forward an existing page: repoint the main page-content ref to the
    /// workspace's version + update the pages mirror from the version's blob.
    private func fastForwardPage(
        db: Database, pageID: PageID, versionID: PageVersionID
    ) throws -> PageVersionID {
        guard let row = try Row.fetchOne(db, sql: """
        SELECT pv.blob_hash, pv.title, b.content
        FROM page_versions pv
        JOIN blobs b ON b.hash = pv.blob_hash
        WHERE pv.id = ? AND pv.page_id = ?;
        """, arguments: [versionID.rawValue, pageID.rawValue]) else {
            throw WikiStoreError.unexpected("workspaceMerge: version \(versionID.rawValue) not found for page \(pageID.rawValue)")
        }
        let title: String = row["title"]
        let bodyData: Data = row["content"]
        let body = String(data: bodyData, encoding: .utf8) ?? ""

        // Update the pages mirror.
        let sanitizedTitle = WikiNameRules.sanitized(title)
        let slug = try self.uniqueSlug(from: sanitizedTitle, id: pageID, on: db)
        let now = Date().timeIntervalSince1970
        try db.execute(sql: """
        UPDATE pages
        SET title = ?, slug = ?, body_markdown = ?,
            updated_at = ?, version = version + 1
        WHERE id = ?;
        """, arguments: [sanitizedTitle, slug, body, now, pageID.rawValue])

        // Repoint the main page-content ref.
        try db.execute(sql: """
        INSERT INTO refs (kind, owner_id, version_id, generation, updated_at)
        VALUES ('page-content', ?, ?, 1, ?)
        ON CONFLICT(kind, owner_id) DO UPDATE SET
            version_id = excluded.version_id,
            generation = generation + 1,
            updated_at = excluded.updated_at;
        """, arguments: [pageID.rawValue, versionID.rawValue, now])
        // The version this fast-forward committed (the staged workspace
        // version — the publication's own commit record).
        return versionID
    }

    /// Mint a created page at merge time (v35 staged-page path). Creates the
    /// pages row, a root page_versions row from the staged blob, and a
    /// page-content ref pointing at it. Returns the committed root version.
    private func mintCreatedPage(
        db: Database, workspaceID: WorkspaceID, pageID: PageID, blobHash: String, title: String
    ) throws -> PageVersionID {
        // Fetch the staged body from the blob.
        guard let blobRow = try Row.fetchOne(
            db, sql: "SELECT content FROM blobs WHERE hash = ?;",
            arguments: [blobHash]
        ) else {
            throw WikiStoreError.unexpected("mintCreatedPage: blob \(blobHash) not found")
        }
        let bodyData: Data = blobRow["content"]
        let body = String(data: bodyData, encoding: .utf8) ?? ""

        let date = Date()
        let now = date.timeIntervalSince1970
        let slug = try self.uniqueSlug(from: title, id: pageID, on: db)

        // 1. Create the pages row.
        try db.execute(sql: """
        INSERT INTO pages (id, title, slug, body_markdown, created_at, updated_at, version)
        VALUES (?, ?, ?, ?, ?, ?, 1);
        """, arguments: [pageID.rawValue, title, slug, body, now, now])

        // The helper owns the root activity, immutable version, provenance
        // edges, mirror, and page-content ref in this same transaction.
        let agentID = try self.workspaceVersionAgentID(db: db, pageID: pageID)
        let sources = try self.workspaceRefSourceInputs(
            workspaceID: workspaceID, pageID: pageID, on: db)
        let committed = try self.createPageVersionWithProvenance(on: db, request: .init(
            pageID: pageID, head: nil, mergeParentID: nil, title: title,
            body: body, bodyData: bodyData, hash: blobHash,
            activityAgent: .existingAgentID(agentID), activityKind: "edit",
            now: date, nowTS: now, provenance: sources,
            publication: .main(slug: slug, mirrorMutation: .seed)
        ))
        return committed.versionID
    }

    /// The result of a diff3 merge attempt for a single page. `.merged`
    /// carries the version the merge minted and committed (the publication's
    /// own commit record for that page).
    private enum Diff3MergeResult {
        case merged(PageVersionID)
        case conflict
    }

    /// Attempt a three-way diff3 merge for a divergent page (W2). Fetches the
    /// three blobs (base, ours=main, theirs=workspace), runs Diff3.merge. If clean,
    /// creates a merge version + updates mirror + ref + regenerates links. If
    /// conflict, returns .conflict (caller parks).


    /// Attempt a three-way diff3 merge for a divergent page (W2). Fetches the
    /// three blobs (base, ours=main, theirs=workspace), runs Diff3.merge. If clean,
    /// creates a merge version + updates mirror + ref + regenerates links. If
    /// conflict, returns .conflict (caller parks).
    private func diff3MergePage(
        db: Database, pageID: PageID, baseVersionID: PageVersionID,
        mainVersionID: PageVersionID, wsVersionID: PageVersionID
    ) throws -> Diff3MergeResult {
        // Fetch the three blobs.
        let baseText = try self.fetchVersionBody(db: db, versionID: baseVersionID)
        let oursText = try self.fetchVersionBody(db: db, versionID: mainVersionID)
        let theirsText = try self.fetchVersionBody(db: db, versionID: wsVersionID)

        // Run diff3.
        let result = Diff3.merge(base: baseText, ours: oursText, theirs: theirsText)
        guard case .clean(let mergedText) = result else {
            return .conflict
        }

        // Create the merge version.
        let mergedData = Data(mergedText.utf8)
        let hash = portableSHA256( mergedData)
            .map { String(format: "%02x", $0) }.joined()
        let now = Date()
        let nowTS = now.timeIntervalSince1970

        // A body-only workspace change must not undo a main title edit.
        let baseTitle = try String.fetchOne(db, sql: "SELECT title FROM page_versions WHERE id = ?;",
                                           arguments: [baseVersionID.rawValue])
        let workspaceTitle = try String.fetchOne(db, sql: "SELECT title FROM page_versions WHERE id = ?;",
                                                arguments: [wsVersionID.rawValue])
        let mainTitle = try String.fetchOne(db, sql: "SELECT title FROM pages WHERE id = ?;",
                                           arguments: [pageID.rawValue])
        let title = ((workspaceTitle == baseTitle) ? mainTitle : workspaceTitle) ?? ""

        let sanitizedTitle = WikiNameRules.sanitized(title)
        let slug = try self.uniqueSlug(from: sanitizedTitle, id: pageID, on: db)
        let agentID = try self.workspaceVersionAgentID(db: db, pageID: pageID)
        let existingAuthor = try String.fetchOne(
            db, sql: "SELECT last_edited_by FROM pages WHERE id = ?;",
            arguments: [pageID.rawValue])
        let committed = try self.createPageVersionWithProvenance(on: db, request: .init(
            pageID: pageID, head: mainVersionID, mergeParentID: wsVersionID,
            title: sanitizedTitle, body: mergedText, bodyData: mergedData, hash: hash,
            activityAgent: .existingAgentID(agentID, mirrorAuthor: existingAuthor),
            activityKind: "merge", now: now, nowTS: nowTS,
            provenance: try self.unionPageVersionSourceInputs([mainVersionID, wsVersionID], on: db),
            publication: .main(slug: slug, mirrorMutation: .append)
        ))

        // Derived-data regeneration: re-parse wiki links (non-fatal).
        // NOTE: Cannot call self.replaceLinks here — it re-enters mutate/dbWriter.write
        // and would deadlock. Inline the logic on the same db handle.
        do {
            let parsedLinks = WikiLinkParser.parse(mergedText)
            try db.execute(sql: "DELETE FROM page_links WHERE from_page_id = ?;",
                           arguments: [pageID.rawValue])
            for link in parsedLinks {
                // Resolve title → page id inline (lowest ULID, case-insensitive).
                if let targetID = try String.fetchOne(
                    db,
                    sql: "SELECT id FROM pages WHERE title = ? COLLATE NOCASE ORDER BY id ASC LIMIT 1;",
                    arguments: [link.target]
                ) {
                    try db.execute(sql: """
                    INSERT OR IGNORE INTO page_links (from_page_id, to_page_id, link_text)
                    VALUES (?, ?, ?);
                    """, arguments: [pageID.rawValue, targetID, link.linkText])
                }
            }
        } catch {
            DebugLog.store("diff3MergePage: link replacement failed for page \(pageID.rawValue): \(error)")
        }

        return .merged(committed.versionID)
    }

    // MARK: - File Provider read-projection helpers

    /// Roll the source-content ref back to `versionID`, refreshing the
    /// denormalized `sources` mirror (byte_size, mime_type, content_hash).
    /// Ported from the former `SQLiteWikiStore.rollbackSourceContent`.
    public func rollbackSourceContent(sourceID: SourceID, to versionID: SourceVersionID) throws {
        try mutate(event: { _ in
            self.localEvent(.source, id: sourceID.rawValue, change: .updated)
        }) { db in
            try self.rollbackSourceContentBody(db: db, sourceID: sourceID, versionID: versionID)
        }
    }

    private func rollbackSourceContentBody(db: Database, sourceID: SourceID, versionID: SourceVersionID) throws {
        // Use inSavepoint (not inTransaction) — this method is called from inside
        // mutate()'s inSavepoint, so inSavepoint nests as a SAVEPOINT instead
        // of failing with "cannot start a transaction within a transaction".
        try db.inSavepoint {
            guard let target = try Row.fetchOne(
                db,
                sql: """
                SELECT blob_hash, mime_type FROM source_versions
                WHERE id = ? AND source_id = ?;
                """,
                arguments: [versionID.rawValue, sourceID.rawValue]
            ) else {
                throw WikiStoreError.sourceVersionNotFound(versionID)
            }
            let blobHash: String? = target["blob_hash"]
            let mime: String? = target["mime_type"]

            var byteSize: Int64 = 0
            if let blobHash {
                byteSize = (try Int64.fetchOne(
                    db, sql: "SELECT byte_size FROM blobs WHERE hash = ?;",
                    arguments: [blobHash]
                )) ?? 0
            }

            let prevGeneration: Int = try self.refGeneration(sourceID: sourceID, on: db) ?? 0
            let nextGeneration: Int64 = Int64(prevGeneration + 1)
            let nowTS: Double = Date().timeIntervalSince1970
            try db.execute(sql: """
            INSERT INTO refs (kind, owner_id, version_id, generation, updated_at)
            VALUES ('source-content', ?, ?, ?, ?)
            ON CONFLICT(kind, owner_id) DO UPDATE SET
                version_id = excluded.version_id,
                generation = excluded.generation,
                updated_at = excluded.updated_at;
            """, arguments: [sourceID.rawValue, versionID.rawValue, nextGeneration, nowTS])

            try db.execute(sql: """
            UPDATE sources SET byte_size = ?, content_hash = ?, updated_at = ?,
                                version = version + 1, ingested_at = NULL
            WHERE id = ?;
            """, arguments: [byteSize, blobHash, nowTS, sourceID.rawValue])
            if let mime {
                try db.execute(sql: "UPDATE sources SET mime_type = ? WHERE id = ?;",
                               arguments: [mime, sourceID.rawValue])
            }
            return .commit
        }
    }

    /// All pages ordered by id (for the File Provider index projection).
    /// Ported from the former SQLiteWikiStore.listAllPagesOrderedByID.
    public func listAllPagesOrderedByID() throws -> [WikiPage] {
        try dbWriter.read { db in
            let rows = try Row.fetchAll(db, sql: """
            SELECT id, title, slug, body_markdown, created_at, updated_at, version
            FROM pages ORDER BY id ASC;
            """)
            return rows.map { row in
                WikiPage(
                    id: PageID(rawValue: row["id"]),
                    title: row["title"],
                    slug: row["slug"],
                    bodyMarkdown: row["body_markdown"],
                    createdAt: Date(timeIntervalSince1970: row["created_at"]),
                    updatedAt: Date(timeIntervalSince1970: row["updated_at"]),
                    version: row["version"]
                )
            }
        }
    }

    /// The source summary for `id`. Ported from the former
    /// SQLiteWikiStore.getSource(id:).
    public func getSource(id: SourceID) throws -> SourceSummary {
        try dbWriter.read { db in try Self.getSourceSummary(id: id, on: db) }
    }

    /// One chat summary by id. Ported from the former
    /// SQLiteWikiStore.getChat(id:).
    public func getChat(id: ChatID) throws -> ChatSummary {
        try dbWriter.read { db in
            guard chatsSchemaIsReady(in: db) else { throw WikiStoreError.chatNotFound(id) }
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT c.id, c.kind, c.title, c.created_at, c.updated_at,
                       (SELECT COUNT(*) FROM chat_messages m WHERE m.chat_id = c.id) AS msg_count,
                       c.acp_session_id,
                       c.model_provider_id, c.model_id,
                       c.configured_thinking_option_id, c.effective_thinking_option_id
                FROM chats c WHERE c.id = ?;
                """,
                arguments: [id.rawValue]
            ) else { throw WikiStoreError.chatNotFound(id) }
            return Self.readChatSummary(from: row)
        }
    }

    /// All page-to-page links ordered (for the File Provider link index).
    /// Ported from the former SQLiteWikiStore.listAllLinks().
    public func listAllLinks() throws -> [IndexGenerators.LinkRow] {
        try dbWriter.read { db in
            let rows = try Row.fetchAll(db, sql: """
            SELECT from_page_id, to_page_id, link_text
            FROM page_links ORDER BY from_page_id, to_page_id;
            """)
            return rows.map { row in
                IndexGenerators.LinkRow(
                    from: row["from_page_id"],
                    to: row["to_page_id"],
                    linkText: row["link_text"],
                    type: "page"
                )
            }
        }
    }

    /// All page-to-source links ordered (for the File Provider link index).
    /// Ported from the former SQLiteWikiStore.listAllSourceLinks().
    public func listAllSourceLinks() throws -> [IndexGenerators.LinkRow] {
        try dbWriter.read { db in
            let rows = try Row.fetchAll(db, sql: """
            SELECT from_page_id, to_source_id, link_text
            FROM source_links ORDER BY from_page_id, to_source_id;
            """)
            return rows.map { row in
                IndexGenerators.LinkRow(
                    from: row["from_page_id"],
                    to: row["to_source_id"],
                    linkText: row["link_text"],
                    type: "source"
                )
            }
        }
    }

    /// All log entries ordered (for the File Provider log projection).
    /// Ported from the former SQLiteWikiStore.listAllLogEntriesOrderedByID().
    public func listAllLogEntriesOrderedByID() throws -> [LogEntry] {
        try dbWriter.read { db in
            let rows = try Row.fetchAll(db, sql: """
            SELECT id, ts, kind, title, note FROM log ORDER BY ts ASC, rowid ASC;
            """)
            return rows.map { row in
                let note: String? = row["note"]
                return LogEntry(
                    id: PageID(rawValue: row["id"]),
                    timestamp: Date(timeIntervalSince1970: row["ts"]),
                    kind: LogEntry.Kind(rawValue: row["kind"]) ?? .ingest,
                    title: row["title"],
                    note: note
                )
            }
        }
    }
    /// All sources ordered by id with a has_markdown flag (for the File
    /// Provider index projection). Ported from the former
    /// SQLiteWikiStore.listAllSourcesOrderedByID.
    public func listAllSourcesOrderedByID() throws -> [IndexGenerators.SourceIndexRow] {
        try dbWriter.read { db in
            let rows = try Row.fetchAll(db, sql: """
            SELECT s.id, s.filename, s.ext, s.mime_type, s.byte_size,
                   s.created_at, s.updated_at, s.version, s.display_name,
                   (SELECT 1 FROM source_markdown_versions WHERE file_id = s.id LIMIT 1) IS NOT NULL AS has_markdown
            FROM sources s ORDER BY s.id ASC;
            """)
            return rows.map { row in
                let mime: String? = row["mime_type"]
                let displayName: String? = row["display_name"]
                return IndexGenerators.SourceIndexRow(
                    id: row["id"],
                    filename: row["filename"],
                    ext: row["ext"],
                    mime: mime,
                    byteSize: row["byte_size"],
                    createdAt: Date(timeIntervalSince1970: row["created_at"]),
                    updatedAt: Date(timeIntervalSince1970: row["updated_at"]),
                    version: row["version"],
                    displayName: displayName,
                    hasMarkdown: (row["has_markdown"] as Int?) == 1
                )
            }
        }
    }

    /// Head `source_markdown_versions` row per source (ref-resolved or
    /// default-active MAX), for the File Provider's `.md`-sibling projection.
    /// Resilient: returns `[:]` if the tables don't exist (pre-migration read
    /// connection). Ported from the former
    /// SQLiteWikiStore.processedMarkdownHeadsBySource.
    public func processedMarkdownHeadsBySource() throws -> [String: SourceMarkdownVersion] {
        do {
            return try dbWriter.read { db in
                let rows = try Row.fetchAll(db, sql: """
                WITH heads(source_id, head_id) AS (
                    SELECT s.id,
                           COALESCE(
                             (SELECT r.version_id FROM refs r
                              WHERE r.kind = 'source-derived' AND r.owner_id = s.id),
                             (SELECT MAX(id) FROM source_markdown_versions WHERE file_id = s.id)
                           )
                    FROM sources s
                )
                SELECT \(Self.smvSelectColumns)
                FROM heads
                JOIN source_markdown_versions smv ON smv.id = heads.head_id
                \(Self.smvBlobJoin);
                """)
                var result: [String: SourceMarkdownVersion] = [:]
                for row in rows {
                    let version = Self.readMarkdownVersion(from: row)
                    result[version.sourceID.rawValue] = version
                }
                return result
            }
        } catch {
            return [:]
        }
    }

    // MARK: - Source credibility signals (OKF v0.2 §5.1, issue #927)

    /// Cite-usage aggregate for one source: the number of DISTINCT pages
    /// citing it via a cite-role `source_links` row, plus the newest
    /// `updated_at` among those citing pages. Uncited sources are absent from
    /// the returned map — callers treat "missing" as count 0.
    public struct SourceUsageSignal: Equatable, Sendable {
        public let sourceID: SourceID
        public let citeCount: Int
        /// Nil iff `citeCount == 0`.
        public let latestCitingPageUpdatedAt: Date?

        public init(sourceID: SourceID, citeCount: Int, latestCitingPageUpdatedAt: Date?) {
            self.sourceID = sourceID
            self.citeCount = citeCount
            self.latestCitingPageUpdatedAt = latestCitingPageUpdatedAt
        }
    }

    /// The producer recorded on one source's head markdown version, for the
    /// OKF `author` signal. Nils when the head records no producer — the key
    /// is then omitted from frontmatter (truthful-omissive emission).
    public struct SourceHeadProducer: Equatable, Sendable {
        public let sourceID: SourceID
        public let producerName: String?
        public let producerVersion: String?

        public init(sourceID: SourceID, producerName: String?, producerVersion: String?) {
            self.sourceID = sourceID
            self.producerName = producerName
            self.producerVersion = producerVersion
        }
    }

    /// Batched read-only aggregate over `source_links` → `pages` for the
    /// projection's `usage_count` / `usage_window` signals. One SELECT per
    /// ≤500-id chunk (sorted, deduped input so results are deterministic); a
    /// single value type crosses the method boundary — no statement handles,
    /// no connection state.
    public func sourceUsageSignals(sourceIDs: [SourceID]) throws -> [SourceID: SourceUsageSignal] {
        let ids = Array(Set(sourceIDs)).sorted { $0.rawValue < $1.rawValue }
        guard !ids.isEmpty else { return [:] }
        var result: [SourceID: SourceUsageSignal] = [:]
        result.reserveCapacity(ids.count)
        try dbWriter.read { db in
            for start in stride(from: 0, to: ids.count, by: 500) {
                let chunk = ids[start..<min(start + 500, ids.count)]
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT sl.to_source_id AS source_id,
                           COUNT(DISTINCT sl.from_page_id) AS cite_count,
                           MAX(p.updated_at) AS latest_updated_at
                    FROM source_links sl
                    JOIN pages p ON p.id = sl.from_page_id
                    WHERE sl.role = ? AND sl.to_source_id IN (\(placeholders))
                    GROUP BY sl.to_source_id;
                    """,
                    arguments: StatementArguments([PageSourceLinkRole.cite.rawValue] + chunk.map(\.rawValue)))
                for row in rows {
                    let sourceID = SourceID(rawValue: row["source_id"])
                    let latest: Double? = row["latest_updated_at"]
                    result[sourceID] = SourceUsageSignal(
                        sourceID: sourceID,
                        citeCount: row["cite_count"],
                        latestCitingPageUpdatedAt: latest.map { Date(timeIntervalSince1970: $0) })
                }
            }
        }
        return result
    }

    /// Batched head-producer lookup for the projection's `author` signal,
    /// reusing the head-version resolution the `.md`-sibling serving path uses
    /// (`processedMarkdownHeadsBySource`): ref-resolved first, else MAX(id) on
    /// the version chain. One SELECT per ≤500-id chunk.
    public func sourceHeadProducers(sourceIDs: [SourceID]) throws -> [SourceID: SourceHeadProducer] {
        let ids = Array(Set(sourceIDs)).sorted { $0.rawValue < $1.rawValue }
        guard !ids.isEmpty else { return [:] }
        var result: [SourceID: SourceHeadProducer] = [:]
        result.reserveCapacity(ids.count)
        try dbWriter.read { db in
            for start in stride(from: 0, to: ids.count, by: 500) {
                let chunk = ids[start..<min(start + 500, ids.count)]
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                    WITH heads(source_id, head_id) AS (
                        SELECT s.id,
                               COALESCE(
                                 (SELECT r.version_id FROM refs r
                                  WHERE r.kind = 'source-derived' AND r.owner_id = s.id),
                                 (SELECT MAX(id) FROM source_markdown_versions WHERE file_id = s.id)
                               )
                        FROM sources s
                        WHERE s.id IN (\(placeholders))
                    )
                    SELECT heads.source_id AS source_id, a.name AS name, a.version AS version
                    FROM heads
                    LEFT JOIN source_markdown_versions smv ON smv.id = heads.head_id
                    LEFT JOIN activities act ON act.id = smv.activity_id
                    LEFT JOIN agents a ON a.id = act.agent_id;
                    """,
                    arguments: StatementArguments(chunk.map(\.rawValue)))
                for row in rows {
                    let sourceID = SourceID(rawValue: row["source_id"])
                    let name: String? = row["name"]
                    let version: String? = row["version"]
                    result[sourceID] = SourceHeadProducer(
                        sourceID: sourceID, producerName: name, producerVersion: version)
                }
            }
        }
        return result
    }

    // MARK: - Ported from SQLiteWikiStore (test/protocol parity)

    /// The SQL fragment that selects the HEAD processed-markdown body text for a
    /// source `s`. Resolves the active ref first (if any), else falls back to
    /// `MAX(id)` on the version chain — the same default-active rule used
    /// throughout the store. Mirrors `SQLiteWikiStore.smvHeadBodySQL`.
    private static let smvHeadBodySQL = """
    COALESCE((
      SELECT CAST(b.content AS TEXT)
      FROM source_markdown_versions smv
      LEFT JOIN blobs b ON b.hash = smv.blob_hash
      WHERE smv.id = COALESCE(
        (SELECT r.version_id FROM refs r
         WHERE r.kind = 'source-derived' AND r.owner_id = s.id
         AND EXISTS (SELECT 1 FROM source_markdown_versions smv3
                     WHERE smv3.id = r.version_id)),
        (SELECT MAX(smv2.id) FROM source_markdown_versions smv2
         WHERE smv2.file_id = s.id)
      )
    ), '')
    """

    // MARK: - withTransaction (reentrant savepoint wrapper)

    /// Wraps a closure in a transaction (BEGIN IMMEDIATE at the outermost level,
    /// SAVEPOINT when nested). Public methods called inside (e.g. `createPage`,
    /// `storePageChunks`) re-enter `mutate` → `dbWriter.writeWithoutTransaction`
    /// → `db.inSavepoint`, which nests as a SAVEPOINT — no deadlock, no
    /// "cannot start a transaction within a transaction". Mirrors
    /// `SQLiteWikiStore.withTransaction`.
    ///
    /// Internal (not private) so tests can exercise nesting directly.
    func withTransaction<T>(_ body: () throws -> T) throws -> T {
        let result = MutationResultBox<T>()
        // `unsafeReentrantWrite` (not `writeWithoutTransaction`) so a `mutate`
        // call inside `body` re-enters inline (GRDB Case 2) instead of tripping
        // DatabasePool's "not reentrant" fatal error. `inSavepoint` nests as a
        // SAVEPOINT inside the outer write.
        try dbWriter.unsafeReentrantWrite { db in
            try db.inSavepoint {
                result.value = try body()
                return .commit
            }
        }
        switch result.value {
        case .some(let value): return value
        case .none: throw WikiStoreError.unexpected("transaction completed without a result")
        }
    }

    // MARK: - Source version history

    /// The full content-version chain for a source, newest-first (parallel to
    /// `processedMarkdownHistory`). Empty when the source has no versions.
    /// Mirrors `SQLiteWikiStore.contentVersionHistory(sourceID:)`.
    public func contentVersionHistory(sourceID: SourceID) throws -> [SourceVersion] {
        try dbWriter.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT id, source_id, parent_id, blob_hash, mime_type,
                       activity_id, external_identity, fetched_at
                FROM source_versions WHERE source_id = ? ORDER BY id DESC;
                """,
                arguments: [sourceID.rawValue]
            )
            return rows.map { row in
                SourceVersion(
                    id: SourceVersionID(rawValue: row["id"]),
                    sourceID: SourceID(rawValue: row["source_id"]),
                    parentID: (row["parent_id"] as String?).map(SourceVersionID.init(rawValue:)),
                    blobHash: row["blob_hash"],
                    mimeType: row["mime_type"],
                    activityID: row["activity_id"],
                    externalIdentity: row["external_identity"],
                    fetchedAt: Date(timeIntervalSince1970: row["fetched_at"])
                )
            }
        }
    }

    // MARK: - Embedder consistency

    /// Check the stored embedder identifier in `embedding_meta` against the
    /// currently selected embedder. On mismatch, wipes `page_chunks` and
    /// `source_chunks` so the async backfill re-embeds everything with the new
    /// embedder. Mirrors `SQLiteWikiStore.ensureEmbedderConsistency`.
    ///
    /// `activeIdentifierOverride` is injected by tests; production passes `nil`
    /// and the live `EmbeddingService.selectedEmbedderIdentifier()` is used.
    func ensureEmbedderConsistency(activeIdentifierOverride: String? = nil) {
        // The app and its XPC daemon use the same bundled model. The CLI and
        // File Provider must not replace that model's chunk index.
        let bundlePath = Bundle.main.bundlePath
        guard activeIdentifierOverride != nil
                || bundlePath.hasSuffix(".app")
                || bundlePath.hasSuffix(".xpc") else { return }
        // The app can reconcile at open from its bundled model. The daemon
        // needs a loaded model before it can replace the shared chunk index.
        if activeIdentifierOverride == nil && bundlePath.hasSuffix(".xpc")
            && !EmbeddingService.isAvailable { return }
        guard let activeIdentifier = activeIdentifierOverride ?? EmbeddingService.selectedEmbedderIdentifier() else { return }
        do {
            try reconcileEmbeddingModel(activeIdentifier)
        } catch {
            DebugLog.store("ensureEmbedderConsistency: failed — \(error)")
        }
    }

    /// Derived index maintenance emits no resource event. Readers see the old
    /// model and index or the new model and invalidated index in one snapshot.
    @discardableResult
    public func reconcileEmbeddingModel(_ identifier: String) throws -> Bool {
        let changed = try mutate(event: { _ in nil }) { db in
            let stored = try String.fetchOne(db, sql: "SELECT \(Self.storedEmbeddingModelSQL);")
            guard stored != identifier else { return false }
            // Only sources losing an index count toward the activation sheet.
            // Ordinary tracked appends with no prior index remain recovery work.
            try db.execute(sql: """
                INSERT INTO source_embedding_state (source_id, pending, cutover)
                SELECT s.id, 1, 1 FROM sources s
                WHERE EXISTS(SELECT 1 FROM source_chunks sc WHERE sc.source_id = s.id)
                ON CONFLICT(source_id) DO UPDATE SET cutover = 1;
                """)
            try db.execute(sql: """
                UPDATE source_embedding_state
                SET markdown_version_id = NULL, markdown_kind = NULL, blob_hash = NULL,
                    title_bytes = NULL, embedder = NULL, chunk_revision = NULL,
                    chunk_count = NULL, pending = 1;
                """)
            try db.execute(sql: "DELETE FROM page_chunks;")
            try db.execute(sql: "DELETE FROM source_chunks;")
            try db.execute(sql: "DELETE FROM chat_chunks;")
            try db.execute(sql: """
                INSERT OR REPLACE INTO embedding_meta(id, embedder) VALUES (1, ?);
                """, arguments: [identifier])
            return true
        }
        if changed { DebugLog.store("Embedding index cut over to \(identifier)") }
        return changed
    }

    // MARK: - Launch search-index self-heal

    /// Self-heal search indexes on every writable open. Idempotent + near-zero
    /// cost when nothing is missing, so search "just works" without a manual
    /// reindex. NOT run by the read-only File Provider connection. Mirrors
    /// `SQLiteWikiStore.ensureSearchIndexesPopulated`.
    ///
    /// Steps:
    /// 0. Reconcile the stored embedder identifier against the active one.
    /// 0a. Ensure the byteless-source dedup UNIQUE partial index exists (for
    ///     pre-v20 DBs that predate Phase 3b).
    /// 1. Seed a v1 processed-markdown version for markdown-native sources
    ///    that have none, so their body is searchable.
    /// 2. Backfill the `source_search` / `chat_search` sidecars for rows
    ///    lacking one. (Post-#634 these tables have no FTS5 reader, but the
    ///    writes are kept as harmless orphans — `upsertSourceSearch` /
    ///    `upsertChatSearch` continue to populate them, the Tantivy sidecar
    ///    is the BM25 index now.)
    private func ensureSearchIndexesPopulated() {
        // 0. Reconcile embedder (app-gated internally).
        ensureEmbedderConsistency()

        // Steps 0a, 2, 2b are pure SQL → one write block. Each operation
        // catches its own errors (best-effort, idempotent) so the write block
        // itself does not throw.
        dbWriter.writeWithoutTransaction { db in
            // 0a. Byteless-source dedup index (idempotent; no-op once it exists).
            do {
                try db.execute(sql: """
                CREATE UNIQUE INDEX IF NOT EXISTS source_versions_byteless_eid
                    ON source_versions(external_identity) WHERE blob_hash IS NULL;
                """)
            } catch {
                DebugLog.store("ensureSearchIndexes: byteless index create failed — \(error)")
            }

            // 2. Backfill source_search for sources lacking a row (PDFs/binaries
            //    → name-only). Post-#634 there's no FTS5 reader, but the sidecar
            //    is kept (Tantivy can read it if extended; harmless orphan writes
            //    otherwise).
            do {
                try db.execute(sql: """
                INSERT OR IGNORE INTO source_search (source_id, title, body)
                SELECT s.id, COALESCE(s.display_name, s.filename),
                       \(Self.smvHeadBodySQL)
                FROM sources s;
                """)
            } catch {
                DebugLog.store("ensureSearchIndexes: source_search backfill failed — \(error)")
            }

            // 2b. Backfill chat_search for chats lacking a row (created before v28,
            //     or whose append predates the sidecar). One row per chat:
            //     title + concatenated message text.
            do {
                try db.execute(sql: """
                INSERT OR IGNORE INTO chat_search (chat_id, title, body)
                SELECT c.id, c.title,
                       COALESCE((SELECT GROUP_CONCAT(m.text, '\n')
                                 FROM chat_messages m WHERE m.chat_id = c.id), '')
                FROM chats c
                WHERE c.id NOT IN (SELECT chat_id FROM chat_search);
                """)
            } catch {
                DebugLog.store("ensureSearchIndexes: chat_search backfill failed — \(error)")
            }
        }

        // 1. Seed markdown-native sources lacking a version. Done outside the
        //    write block because `appendProcessedMarkdown` opens its own
        //    transaction (via `mutate`) and fires post-commit re-embed/event work.
        _ = seedNativeMarkdownSources()
    }

    /// Seed the first processed-markdown version for markdown-native sources that
    /// lack one, by decoding their raw bytes as UTF-8 — the same lazy seeding the
    /// UI used to do on first view. Returns the count seeded. Best-effort.
    /// Mirrors `SQLiteWikiStore.seedNativeMarkdownSources`.
    private func seedNativeMarkdownSources() -> Int {
        // Collect IDs first (read), then seed each outside any write block so
        // `appendProcessedMarkdown`'s own `mutate` transaction + post-commit work
        // (re-embed, event emit) run cleanly.
        let ids: [SourceID]
        do {
            ids = try dbWriter.read { db in
                try String.fetchAll(
                    db,
                    sql: """
                    SELECT s.id FROM sources s
                    WHERE s.mime_type LIKE 'text/%'
                      AND NOT EXISTS (SELECT 1 FROM source_markdown_versions smv
                                      WHERE smv.file_id = s.id);
                    """
                ).map { SourceID(rawValue: $0) }
            }
        } catch {
            DebugLog.store("seedNativeMarkdownSources: id query failed — \(error)")
            return 0
        }
        var seeded = 0
        for id in ids {
            guard let bytes = DebugLog.trying("seedNativeMarkdownSources", operation: { try sourceContent(id: id) }),
                  let text = String(data: bytes, encoding: .utf8) else { continue }
            do {
                _ = try appendProcessedMarkdown(
                    sourceID: id, content: text, origin: .source, note: nil)
            } catch {
                DebugLog.store("seedNativeMarkdownSources: append failed for \(id.rawValue) — \(error)")
                continue
            }
            seeded += 1
        }
        if seeded > 0 {
            DebugLog.store("seedNativeMarkdownSources: seeded \(seeded) source(s)")
        }
        return seeded
    }

    // MARK: - Source link queries

    /// Read the `pinned_version_id` for a source-link edge `(from, to, role)`.
    /// Returns the resolved version id, or nil when the edge has no pin (NULL)
    /// or doesn't exist. Mirrors `SQLiteWikiStore.sourceLinkPin`.
    public func sourceLinkPin(from pageID: PageID, to sourceID: SourceID,
                              role: WikiLinkParser.LinkRole = .cite) throws -> SourceMarkdownVersionID? {
        try dbWriter.read { db in
            let row = try Row.fetchOne(
                db,
                sql: """
                SELECT pinned_version_id FROM source_links
                WHERE from_page_id = ? AND to_source_id = ? AND role = ?;
                """,
                arguments: [pageID.rawValue, sourceID.rawValue, role.rawValue]
            )
            guard let row else { return nil }
            // Distinguish NULL (no pin) from a TEXT value.
            let value: String? = row["pinned_version_id"]
            return value.map(SourceMarkdownVersionID.init(rawValue:))
        }
    }

    /// Pages whose bodies link to `sourceID` via `[[source:…]]` (by source ID —
    /// stable across renames). Used by `renameSource` to find candidate pages
    /// for link rewriting. One query, zero false positives. Mirrors
    /// `SQLiteWikiStore.sourceLinkingPages`.
    public func sourceLinkingPages(to sourceID: SourceID) throws -> [PageID] {
        try dbWriter.read { db in
            let rows = try String.fetchAll(
                db,
                sql: "SELECT DISTINCT from_page_id FROM source_links WHERE to_source_id = ?;",
                arguments: [sourceID.rawValue]
            )
            return rows.map { PageID(rawValue: $0) }
        }
    }

    /// Pages whose bodies link to `pageID` via `[[wiki-link]]` — the incoming
    /// page-link edge set (issue #219). Mirrors `sourceLinkingPages`.
    public func pageLinkingPages(to pageID: PageID) throws -> [PageID] {
        try dbWriter.read { db in
            let rows = try String.fetchAll(
                db,
                sql: "SELECT DISTINCT from_page_id FROM page_links WHERE to_page_id = ?;",
                arguments: [pageID.rawValue]
            )
            return rows.map { PageID(rawValue: $0) }
        }
    }

    public func sourceLinks(from pageID: PageID) throws -> [PageSourceLink] {
        try dbWriter.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT from_page_id, to_source_id, link_text, role
                FROM source_links
                WHERE from_page_id = ?
                ORDER BY to_source_id, role, COALESCE(pinned_version_id, '');
                """,
                arguments: [pageID.rawValue]
            )
            return rows.compactMap { row in
                guard let role = PageSourceLinkRole(rawValue: row["role"]) else { return nil }
                return PageSourceLink(
                    pageID: PageID(rawValue: row["from_page_id"]),
                    sourceID: SourceID(rawValue: row["to_source_id"]),
                    linkText: row["link_text"],
                    role: role
                )
            }
        }
    }

    public func processedMarkdownProducer(versionID: SourceMarkdownVersionID) throws -> SourceMarkdownProducer? {
        try dbWriter.read { db in
            let row = try Row.fetchOne(
                db,
                sql: """
                SELECT a.name, a.version
                FROM source_markdown_versions smv
                LEFT JOIN activities act ON act.id = smv.activity_id
                LEFT JOIN agents a ON a.id = act.agent_id
                WHERE smv.id = ?;
                """,
                arguments: [versionID.rawValue]
            )
            guard let row, let name: String = row["name"] else { return nil }
            let version: String? = row["version"]
            return SourceMarkdownProducer(name: name, version: version)
        }
    }

    public func extractionProvenance(markdownVersionID: SourceMarkdownVersionID) throws -> ExtractionProvenance? {
        try dbWriter.read { db in
            try Self.readExtractionProvenance(markdownVersionID: markdownVersionID, in: db)
        }
    }

    public func activeExtractionProvenance(sourceID: SourceID) throws -> ExtractionProvenance? {
        try dbWriter.read { db in
            guard let head = try self.processedMarkdownHead(sourceID: sourceID, on: db) else { return nil }
            return try Self.readExtractionProvenance(markdownVersionID: head.id, in: db)
        }
    }

    private static func readExtractionProvenance(
        markdownVersionID: SourceMarkdownVersionID, in db: Database
    ) throws -> ExtractionProvenance? {
        guard let row = try Row.fetchOne(
            db,
            sql: """
            SELECT smv.id, smv.file_id, smv.origin, smv.technique, smv.created_at,
                   smv.source_version_id, smv.activity_id, act.plan AS activity_plan,
                   a.external_ref AS provider_id, a.version AS agent_version
            FROM source_markdown_versions smv
            LEFT JOIN activities act ON act.id = smv.activity_id
            LEFT JOIN agents a ON a.id = act.agent_id
            WHERE smv.id = ?;
            """,
            arguments: [markdownVersionID.rawValue]
        ) else { return nil }
        let originRaw: String = row["origin"]
        guard let origin = SourceMarkdownOrigin(rawValue: originRaw) else {
            throw WikiStoreError.unexpected("unknown source markdown origin: \(originRaw)")
        }
        // User and source seed rows have no extraction semantics. Revert rows
        // retain their origin so a future inspector can follow existing lineage.
        if origin == .user || origin == .source { return nil }
        let technique: String? = row["technique"]
        let activityID: String? = row["activity_id"]
        let normalizedProducer: ExtractionProducer? = {
            guard activityID != nil, let technique else { return nil }
            if let backend = ExtractionBackend(rawValue: technique) { return .backend(backend) }
            if let tool = ExtractionTool(rawValue: technique) { return .tool(tool) }
            return .legacy(rawTechnique: technique)
        }()
        let plan: ExtractionActivityPlan?
        if let json: String = row["activity_plan"] {
            // A malformed or unsupported plan does not hide normalized legacy
            // columns. The codec still exposes typed failures to direct callers.
            do {
                plan = try ExtractionActivityPlanCodec.decode(json)
            } catch {
                DebugLog.store("extraction provenance plan decode failed for \(markdownVersionID.rawValue): \(error)")
                plan = nil
            }
        } else {
            plan = nil
        }
        let producer = origin == .revert ? nil : (plan?.producer ?? normalizedProducer)
        let providerRaw: String? = row["provider_id"]
        let agentVersion: String? = row["agent_version"]
        let isBackend: Bool
        if case .backend = producer { isBackend = true } else { isBackend = false }
        let isTool: Bool
        if case .tool = producer { isTool = true } else { isTool = false }
        let isInstalledPackage: Bool
        if case .installedPackage = producer { isInstalledPackage = true } else { isInstalledPackage = false }
        let createdAt: Double = row["created_at"]
        let sourceVersion: String? = row["source_version_id"]
        return ExtractionProvenance(
            markdownVersionID: SourceMarkdownVersionID(rawValue: row["id"]),
            sourceID: SourceID(rawValue: row["file_id"]),
            origin: origin,
            producer: producer,
            // Agent provider/model metadata describes a backend invocation.
            // A local tool or an unknown legacy technique may still have an
            // historical activity join, but presenting those values as a
            // provider/model would make unsupported provenance claims.
            providerID: isBackend ? (plan?.providerID ?? providerRaw.map(ProviderID.init(rawValue:))) : nil,
            modelID: isBackend && origin == .extraction
                ? (plan?.modelID ?? agentVersion.map(ModelID.init(rawValue:))) : nil,
            toolVersion: isTool || isInstalledPackage
                ? (plan?.toolVersion ?? agentVersion) : nil,
            createdAt: Date(timeIntervalSince1970: createdAt),
            sourceVersionID: plan?.sourceVersionID ?? sourceVersion.map(SourceVersionID.init(rawValue:))
        )
    }

    // MARK: - Test hooks (#if DEBUG)

    // No C-scalar registration test hook anymore — the vendored scalar target
    // is retired (issue #628). Semantic-cosine ranking is now pure Swift
    // (`VectorCosine`); tests assert the ranker directly (`VectorCosineTests`)
    // rather than probing a C-extension scalar on the connection.
}
