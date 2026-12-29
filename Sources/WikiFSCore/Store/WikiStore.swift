import Foundation

/// Errors thrown by a `WikiStore`. `.sqlite` carries the SQLite result code and
/// the `sqlite3_errmsg` text so failures are diagnosable; `.notFound` is raised
/// when a requested page id has no row.
public enum WikiStoreError: Error, CustomStringConvertible {
    case open(String)
    case sqlite(code: Int32, message: String)
    case notFound(PageID)
    case chatNotFound(ChatID)
    case sourceNotFound(SourceID)
    case sourceVersionNotFound(SourceVersionID)
    case sourceMarkdownVersionNotFound(SourceMarkdownVersionID)
    /// Thrown by `appendUserProcessedMarkdown` when the source has no
    /// processed-markdown chain yet — extract/seed first, then rewrite.
    case noProcessedMarkdown(SourceID)
    case deletionRestricted(ResourceDeletionRestriction)
    case invalidBookmarkRow(id: String, reason: String)
    case invalidRendererEventID(String)
    case unexpected(String)
    /// Thrown by `addSource` when the incoming bytes are byte-identical to an
    /// already-stored source (matched by `content_hash`). Carries the existing
    /// row so callers can reference it (e.g. "already added as <name>") instead
    /// of just reporting a bare failure.
    case duplicateContent(existing: SourceSummary)
    /// Thrown before URL materialization when an active source already records
    /// the same normalized URL provenance. This remains distinct from content
    /// hash deduplication, which happens only after bytes are available.
    case duplicateURL(existing: SourceSummary)

    public var description: String {
        switch self {
        case .open(let m): return "WikiStore open failed: \(m)"
        case .sqlite(let code, let message): return "SQLite error \(code): \(message)"
        case .notFound(let id): return "Page not found: \(id.rawValue)"
        case .chatNotFound(let id): return "Page not found: \(id.rawValue)"
        case .sourceNotFound(let id): return "Source not found: \(id.rawValue)"
        case .sourceVersionNotFound(let id): return "Source version not found: \(id.rawValue)"
        case .sourceMarkdownVersionNotFound(let id): return "Source markdown version not found: \(id.rawValue)"
        case .noProcessedMarkdown(let id): return "Source has no processed markdown yet: \(id.rawValue) — extract or seed it first"
        case .deletionRestricted(.provenance(let blockers)):
            return "Source deletion restricted by \(blockers.values.count) page version provenance reference(s)"
        case .invalidBookmarkRow(let id, let reason): return "Invalid bookmark row \(id): \(reason)"
        case .invalidRendererEventID(let raw): return "Invalid renderer event ID: \(raw)"
        case .unexpected(let m): return "Unexpected: \(m)"
        case .duplicateContent(let existing):
            return "Duplicate content: already stored as \(existing.effectiveName) (\(existing.id.rawValue))"
        case .duplicateURL(let existing):
            return "Duplicate URL: already stored as \(existing.effectiveName) (\(existing.id.rawValue))"
        }
    }
}

extension WikiStoreError: LocalizedError {
    public var errorDescription: String? { description }
}

/// Result of a blob-GC sweep (`WikiStore.vacuumBlobs`). `bytesReclaimed` is the
/// SUM of orphan `byte_size`; on a dry run it is the bytes that *would* be
/// reclaimed. `applied` is `true` only when the call actually deleted rows.
public struct BlobVacuumReport: Equatable, Sendable {
    public let orphanCount: Int
    public let bytesReclaimed: Int
    public let applied: Bool

    public init(orphanCount: Int, bytesReclaimed: Int, applied: Bool) {
        self.orphanCount = orphanCount
        self.bytesReclaimed = bytesReclaimed
        self.applied = applied
    }
}

/// Result of an activity-GC sweep (`WikiStore.vacuumActivities`). Activities
/// carry no byte payload, so the report is just a count + whether the delete
/// ran. `applied` is `true` only when the call actually deleted rows.
public struct ActivityVacuumReport: Equatable, Sendable {
    public let orphanCount: Int
    public let applied: Bool

    public init(orphanCount: Int, applied: Bool) {
        self.orphanCount = orphanCount
        self.applied = applied
    }
}

/// Result of a page-version-GC sweep (`WikiStore.vacuumPageVersions`).
/// Page versions carry no byte payload separate from blobs (the blob is
/// deduped separately), so the report is just a count + whether the delete ran.
/// `applied` is `true` only when the call actually deleted rows.
public struct PageVersionVacuumReport: Equatable, Sendable {
    public let deletedCount: Int
    public let applied: Bool

    public init(deletedCount: Int, applied: Bool) {
        self.deletedCount = deletedCount
        self.applied = applied
    }
}

/// Combined result of a `vacuum-all` sweep (blobs + activities). Used by the
/// app's Help-menu confirm flow and the `wikictl admin vacuum-all` command so
/// a single pass reports everything reclaimable.
public enum MIMERepairNullState: String, Codable, Equatable, Sendable {
    case sourceOnly
    case activeVersionOnly
    case both
    /// Neither stored MIME value is NULL: both mirrors carry a value.
    case neither
}

public enum MIMERepairStatus: String, Codable, Equatable, Sendable {
    case detectorRepair
    case packageAliasNormalization
    case canonicalNoOp
    case conflict
    case ambiguity
    case byteless
    case inconclusive
}

public struct MIMERepairItem: Codable, Equatable, Sendable {
    public let sourceID: SourceID
    public let sourceVersionID: SourceVersionID
    public let filename: String
    public let nullState: MIMERepairNullState
    public let oldSourceMIMEType: String?
    public let oldVersionMIMEType: String?
    public let newMIMEType: String?
    public let detection: ContentTypeDetectionResult
    public let status: MIMERepairStatus
    public let updated: Bool

    public init(
        sourceID: SourceID,
        sourceVersionID: SourceVersionID,
        filename: String,
        nullState: MIMERepairNullState,
        oldSourceMIMEType: String?,
        oldVersionMIMEType: String?,
        newMIMEType: String?,
        detection: ContentTypeDetectionResult,
        status: MIMERepairStatus? = nil,
        updated: Bool
    ) {
        self.sourceID = sourceID
        self.sourceVersionID = sourceVersionID
        self.filename = filename
        self.nullState = nullState
        self.oldSourceMIMEType = oldSourceMIMEType
        self.oldVersionMIMEType = oldVersionMIMEType
        self.newMIMEType = newMIMEType
        self.detection = detection
        self.status = status ?? (newMIMEType == nil ? .inconclusive : .detectorRepair)
        self.updated = updated
    }
}

public struct MIMERepairReport: Codable, Equatable, Sendable {
    public let scannedCount: Int
    public let repairableCount: Int
    public let updatedCount: Int
    public let skippedBytelessCount: Int
    public let skippedInconclusiveCount: Int
    public let applied: Bool
    public let items: [MIMERepairItem]

    public init(
        scannedCount: Int,
        repairableCount: Int,
        updatedCount: Int,
        skippedBytelessCount: Int,
        skippedInconclusiveCount: Int,
        applied: Bool,
        items: [MIMERepairItem]
    ) {
        self.scannedCount = scannedCount
        self.repairableCount = repairableCount
        self.updatedCount = updatedCount
        self.skippedBytelessCount = skippedBytelessCount
        self.skippedInconclusiveCount = skippedInconclusiveCount
        self.applied = applied
        self.items = items
    }
}

public struct VacuumReport: Equatable, Sendable {
    public let blobs: BlobVacuumReport
    public let activities: ActivityVacuumReport
    public let pageVersions: PageVersionVacuumReport

    public init(blobs: BlobVacuumReport, activities: ActivityVacuumReport, pageVersions: PageVersionVacuumReport) {
        self.blobs = blobs
        self.activities = activities
        self.pageVersions = pageVersions
    }

    /// `true` when neither sweep found anything to reclaim.
    public var isEmpty: Bool { blobs.orphanCount == 0 && activities.orphanCount == 0 && pageVersions.deletedCount == 0 }

    /// Human-readable summary for the vacuum confirm alert. Handles the empty
    /// case, pluralization, and byte formatting so the SwiftUI alert body stays
    /// a one-liner (keeps the type checker happy in the complex app-scene body).
    public var alertMessage: String {
        if isEmpty {
            return "No orphaned blobs, activities, or page versions found — nothing to reclaim."
        }
        let bytes = ByteCountFormatter.string(
            fromByteCount: Int64(blobs.bytesReclaimed), countStyle: .file)
        var parts: [String] = []
        if blobs.orphanCount > 0 {
            parts.append("\(blobs.orphanCount) orphan blob\(blobs.orphanCount == 1 ? "" : "s"), \(bytes)")
        }
        if activities.orphanCount > 0 {
            parts.append("\(activities.orphanCount) orphaned activit\(activities.orphanCount == 1 ? "y" : "ies")")
        }
        if pageVersions.deletedCount > 0 {
            parts.append("\(pageVersions.deletedCount) orphaned page version\(pageVersions.deletedCount == 1 ? "" : "s")")
        }
        return "\(parts.joined(separator: "; ")) reclaimable. This removes data no source references and cannot be undone."
    }
}

public enum PageSourceLinkRole: String, Sendable {
    case cite
    case embed
}

public struct PageSourceLink: Equatable, Sendable {
    public let pageID: PageID
    public let sourceID: SourceID
    public let linkText: String
    public let role: PageSourceLinkRole

    public init(pageID: PageID, sourceID: SourceID, linkText: String, role: PageSourceLinkRole) {
        self.pageID = pageID
        self.sourceID = sourceID
        self.linkText = linkText
        self.role = role
    }
}

/// Read/write storage interface for wiki pages (INITIAL.md §3). The SQLite
/// implementation is the source of truth; the Phase 2 File Provider extension
/// will adopt a read-only subset (`WikiReadStore`) of this.
public protocol WikiStore: AnyObject, Sendable {
    /// Per-wiki resource-change event bus. `GRDBWikiStore` emits one event per
    /// public mutating method (outside its recursive lock, via `mutate()`);
    /// `nil` for stores that never surface changes (e.g. `wikictl`'s own store,
    /// where emit is a silent no-op). Set once by the app wiring during wiki
    /// open; the File Provider signaler and the model's external-reload path
    /// both subscribe to it. See `plans/event-bus.md`.
    var eventBus: WikiEventBus? { get set }

    /// The active extractor registrations' declared input surface
    /// (`ExtractionBackendRegistry.registeredExtractionInputs()`), kept in
    /// sync by the owning model. Registration-driven recognition: a generic
    /// archive container an ACTIVE registration declares as its input (a
    /// `.docx` IS a zip) stores its registered type at ingestion instead of
    /// the sniff's `application/zip`. `.none` keeps sniff-only behavior.
    var registeredExtractionInputs: RegisteredExtractionInputs { get set }

    /// Source-format claims from the active, validated renderer catalog.
    /// This is separate from extractor registrations and carries no ingestion
    /// policy. `.none` keeps renderer-aware consumers unavailable when a host
    /// does not compose renderer services.
    var registeredRendererSourceTypes: RegisteredRendererSourceTypes { get set }

    /// Page summaries ordered by the given sort criterion.
    func listPages(sortBy: PageSortOrder) async throws -> [WikiPageSummary]
    func getPage(id: PageID) async throws -> WikiPage
    /// Create a page with no author. Convenience so callers omitting
    /// `createdBy` (the common case) route through a protocol requirement —
    /// protocol requirements can't declare default arguments, so both backends
    /// implement this 1-arg forwarder. Equivalent to
    /// `createPage(title: createdBy: nil)`.
    @discardableResult
    func createPage(title: String) async throws -> WikiPage
    func createPage(
        title: String, body: String, createdBy: String?,
        provenance: [PageVersionSourceInput]
    ) async throws -> WikiPage
    func createPage(title: String, createdBy: String?, provenance: [PageVersionSourceInput]) async throws -> WikiPage
    func updatePage(id: PageID, title: String, body: String, lastEditedBy: String?, provenance: [PageVersionSourceInput]) async throws
    /// Compatibility forwarder: deletes one page through the protected
    /// contract with the `.preserve` link policy (ghost links stay, matching
    /// bookmarks are always removed). Equivalent to
    /// `deleteResources(ResourceDeletionRequest(target: .page(id), linkPolicy: .preserve))`.
    func deletePage(id: PageID) async throws

    // MARK: - Protected deletion (issue #219 hardening)
    //
    // The single deletion seam for supported writers (app model, `wikictl`).
    // Impact discovery, provenance validation, optional link rewrites, bookmark
    // cleanup, and target deletion all happen in ONE write transaction, and the
    // post-commit event batch is emitted only after that transaction commits.
    // The legacy single-target methods below forward through the `.preserve`
    // request so no supported caller can bypass mandatory bookmark cleanup.

    /// Compute what references the given targets — linking pages, matching
    /// bookmarks, provenance blockers, and the incoming-link edge count — as
    /// one deterministic snapshot. Throwing (never an empty result on failure):
    /// a failed read surfaces as an error so callers cannot mistake it for
    /// "nothing references these targets". Read-only; emits nothing.
    func deletionImpact(for targets: Set<ResourceDeletionTarget>) async throws -> DeletionImpact

    /// Delete the request's targets under its link policy in ONE transaction:
    /// rechecked impact → provenance validation (any blocker throws the typed
    /// restriction before the first mutation) → optional `.unlink` rewrites →
    /// mandatory bookmark-leaf removal (with sibling renumbering) → target-row
    /// deletion with dependent graph cleanup. Any failure rolls back the whole
    /// operation and emits nothing; a commit emits `.page .updated` per
    /// rewritten page, `.bookmark .deleted` per removed bookmark, and one
    /// `.deleted` event per target row that actually existed. Missing targets
    /// are idempotent no-ops (stale matching bookmarks are still removed, but
    /// no target-deleted event is emitted for a row that wasn't there).
    @discardableResult
    func deleteResources(_ request: ResourceDeletionRequest) async throws -> ResourceDeletionResult

    /// Resolve a page *title* to its id, or nil if no page has that title.
    /// On duplicate titles, the lowest ULID (oldest page) wins. Used by
    /// `[[wiki-link]]` resolution (INITIAL §4 v1).
    func resolveTitleToID(_ title: String) async throws -> PageID?

    /// Resolve a `[[source:…]]` target to a source id. Matches display_name first,
    /// falling back to filename (so a retired display name still resolves via its
    /// original filename). Case-insensitive (COLLATE NOCASE). On a multi-match
    /// collision, the most recently updated source wins.
    func resolveSourceByName(_ displayName: String) async throws -> SourceID?

    /// Replace ALL outgoing links for `pageID` with the resolved subset of
    /// `parsedLinks`, in one transaction. Targets that don't resolve to a page
    /// are omitted (the schema forbids a NULL `to_page_id`). Self-links allowed.
    func replaceLinks(from pageID: PageID, parsedLinks: [ParsedLink]) async throws

    /// The composed page write (cumulative ingestion, plan phase 4 §9):
    /// title/id resolution, the ``PageWriteExpectation`` check, body
    /// canonicalization, the content/version/provenance write, and parsed-link
    /// replacement — ONE operation from the caller's point of view.
    ///
    /// `GRDBWikiStore` implements this with a single `mutate(event:)`
    /// transaction: a changed commit emits exactly ONE `ResourceChangeEvent`
    /// (`.created` for a new page, `.updated` otherwise); CAS failures,
    /// create-only conflicts (`PageCreateConflictError`), and link-write
    /// failures roll back every content-bearing row and emit nothing. Body
    /// canonicalization uses in-transaction resolvers so the canonical form
    /// agrees with the committed title graph.
    ///
    /// Non-GRDB conformers get the documented sequential default below
    /// (legacy multi-call semantics, NOT atomic). Tests that assert
    /// atomicity/event guarantees must run against `GRDBWikiStore`.
    @discardableResult
    func upsertPage(
        id: PageID?,
        title: String,
        rawBody: String,
        expectation: PageWriteExpectation,
        author: String?,
        provenance: [PageVersionSourceInput]
    ) async throws -> PageUpsert.Outcome

    /// Pages whose bodies link TO `pageID` via `[[wiki-link]]` — the incoming
    /// edge set (issue #219). Used to warn before deleting a page that other
    /// pages still reference, and to rewrite those links to plain text.
    func pageLinkingPages(to pageID: PageID) async throws -> [PageID]

    /// Pages whose bodies link TO `sourceID` via `[[source:…]]` — the incoming
    /// source-link edge set (issue #219). Used to warn before deleting a source
    /// that pages still cite, and to rewrite those citations to plain text.
    func sourceLinkingPages(to sourceID: SourceID) async throws -> [PageID]

    // MARK: - Ingested files (Phase 5)
    //
    // Only the three methods `WikiStoreModel` actually calls live on the
    // protocol. The read-projection helpers (listAllSourcesOrderedByID,
    // getSource, sourceContent) stay concrete on `GRDBWikiStore` —
    // the File Provider extension uses the concrete read store, exactly as it
    // does for `listAllPagesOrderedByID` / `listAllLinks`.

    /// Store verbatim source bytes with typed detection hints and neutral
    /// external metadata. The store detects the canonical MIME from these bytes.
    /// Duplicate detection applies to every caller at this boundary.
    /// 2-arg convenience: store a source with only `filename` + `data` (all
    /// trailing args default to `nil` / `.primary`). Protocol requirements can't
    /// declare default arguments, so both backends implement this forwarder,
    /// which routes to the full-signature impl with the trailing args at their
    /// defaults. This is the most common test call shape.
    @discardableResult
    func addSource(filename: String, data: Data) async throws -> SourceSummary

    @discardableResult
    func addSource(
        filename: String,
        data: Data,
        detectionHints: ContentTypeDetectionHints,
        ingestMetadata: SourceIngestMetadata?,
        provenance: SourceProvenance?,
        role: SourceRole,
        originalPath: String?,
        activityID: String?,
        resolvedDisplayName: String??
    ) async throws -> SourceSummary

    /// Store a **byteless** source: a source whose identity row + v1 content
    /// version carry NO blob (`blob_hash = NULL`, `byte_size = 0`,
    /// `content_hash = NULL`). The source is a pointer to an external resource
    /// (e.g. an Apple Podcasts episode); its derived alternative (the transcript
    /// markdown) is stored separately via `appendProcessedMarkdown`. Mirrors
    /// `addSource`'s transaction discipline minus the blob/hash write. Dedups on
    /// `external_identity` (when non-nil) among byteless sources — throws
    /// `.duplicateContent(existing:)` if one already exists with the same
    /// identity. See `plans/graph-model-and-versioning.md` §11.
    ///
    /// IMPORTANT: `sources.content_hash IS NULL` is used as a one-shot
    /// "needs backfill" sentinel ONLY inside the schema-version-gated v20
    /// migration block (already shipped; cannot re-trigger). Byteless rows with
    /// `content_hash = NULL` are safe, but NO future migration may reuse that
    /// sentinel — a byteless row would falsely match it.
    @discardableResult
    func addBytelessSource(
        filename: String,
        mimeType: String?,
        provenance: SourceProvenance,
        role: SourceRole
    ) async throws -> SourceSummary

    /// Source summaries (no content blob), most-recent-first.
    func listSources() async throws -> [SourceSummary]

    // MARK: - Wiki strategy (per-wiki editorial document)

    /// One atomic snapshot of the committed strategy singleton — the strategy
    /// document **and** its revision from a single read. This is the read an
    /// editor loads before saving: two separate reads can straddle a write
    /// and pair a stale body with a fresh revision, defeating the save's
    /// compare-and-swap. Use `WikiStrategyState.saveExpectation` as the
    /// save's `expectedRevision`. Read-only: emits nothing.
    func getWikiStrategyState() async throws -> WikiStrategyState

    /// The committed strategy document for this wiki, or `nil` when the wiki
    /// uses the **Default** strategy. Absence is the representation of Default
    /// — no sentinel name, no special page, and a reset tombstone reads back
    /// as `nil` exactly like a never-written wiki. Read-only: emits nothing
    /// and returns a copied `Sendable` value.
    func getWikiStrategy() async throws -> WikiStrategy?

    /// The committed revision counter, **including tombstones**: `nil` when
    /// no strategy row has ever been written, otherwise the row's revision —
    /// whether that row holds a live strategy or a Default tombstone kept
    /// after a reset. An editor that read a Default wiki composes its
    /// compare-and-swap expectation from this value (`nil` for true absence,
    /// the tombstone revision otherwise). Read-only: emits nothing.
    func wikiStrategyRevision() async throws -> WikiStrategyRevision?

    /// Compare-and-swap save of the strategy document. `expectedRevision`
    /// must equal the committed row revision exactly — `nil` matches only a
    /// wiki where no row has ever been written — checked in the same
    /// transaction as the write, so a conflicting editor's work is never
    /// overwritten. A mismatch throws `WikiStrategyConflictError` before any
    /// row change.
    ///
    /// Limits are enforced at this boundary (`WikiStrategy.validatedInput`):
    /// name ≤ `WikiStrategy.nameCharacterLimit` characters after trimming,
    /// instructions ≤ `WikiStrategy.instructionsUTF8ByteLimit` UTF-8 bytes.
    /// Oversized input throws `WikiStrategyTextError`; nothing is truncated.
    /// Whitespace-only instructions reset the wiki to the Default strategy,
    /// retaining a tombstone row so the revision stays monotonic across the
    /// reset.
    ///
    /// A **changed** save advances the revision by exactly one and emits one
    /// `ResourceChangeEvent` (kind `.strategy`, id `"wiki_strategy"`):
    /// `.created` when Default became custom, `.updated` when a custom
    /// strategy changed, `.deleted` when a custom strategy reset to Default.
    /// An **unchanged** save writes nothing, does not advance the revision,
    /// and emits nothing. Strategy saves never enqueue ingestion or rewrite
    /// pages.
    @discardableResult
    func saveWikiStrategy(
        name: String,
        instructions: String,
        expectedRevision: WikiStrategyRevision?
    ) async throws -> WikiStrategySaveOutcome

    // MARK: - Renderer settings (dynamic renderers Phase 3)

    func listRendererSourcePreferences() async throws -> [RendererSourcePreference]
    func rendererSourcePreference(sourceID: SourceID) async throws -> RendererSourcePreference?
    func setRendererSourcePreference(sourceID: SourceID, preference: RendererPreferenceReference) async throws
    func rendererSourcePresentation(sourceID: SourceID) async throws -> RendererSourcePresentation?
    func setRendererSourcePresentation(sourceID: SourceID, presentation: RendererSourcePresentationMode) async throws
    func removeRendererSourcePresentation(sourceID: SourceID) async throws
    func rendererSettingsJournalRecords() async throws -> [PersistedWikiStoreChangeRecord]

    /// The verbatim content bytes for one source, fetched on demand. On the
    /// protocol so `WikiStoreModel` can STAGE the source into the agent's scratch
    /// dir (reading from SQLite, not the laggy mount) without downcasting. Throws
    /// `.notFound` if absent.
    func sourceContent(id: SourceID) async throws -> Data

    /// The verbatim bytes for one exact immutable source-content version.
    /// This never follows the live `source-content` ref and is therefore the
    /// only source-byte read permitted for a version-pinned renderer session.
    func sourceContent(versionID: SourceVersionID) async throws -> Data

    /// The byte count for the one exact renderer input version. This must not
    /// materialize its source or Markdown body.
    func rendererInputByteCount(_ input: RendererBridgeInput) async throws -> Int?

    /// Metadata for one exact immutable source-content version. This never
    /// resolves the active version for the source that owns it.
    func sourceVersion(id: SourceVersionID) async throws -> SourceVersion?

    /// Compatibility forwarder: deletes one source through the protected
    /// contract with the `.preserve` link policy (citations stay as ghost
    /// links, matching bookmarks are always removed). Provenance blockers
    /// still throw the typed deletion restriction before any write. Equivalent
    /// to `deleteResources(ResourceDeletionRequest(target: .source(id), linkPolicy: .preserve))`.
    func deleteSource(id: SourceID) async throws

    /// The page versions whose provenance cites `sourceID`, making the source
    /// undeletable (issue #219). Empty when the source is free to delete. The
    /// delete-confirmation dialog surfaces these so the user sees WHY a source
    /// can't be removed instead of a silent failure.
    func sourceProvenanceBlockers(sourceID: SourceID) async throws -> [ProvenanceDeletionBlocker]

    /// The origin provenance of a source: the provider agent + the activity that
    /// fetched/imported it, joined from the active content version to its activity
    /// to the agent. Returns `nil` when the source has no version rows (unknown id).
    /// `plan`/`externalRef` come from the per-ingest **activity** row (so two
    /// website sources with different URLs each return their own URL); `agentName`
    /// from the **agent** row.
    func sourceOrigin(sourceID: SourceID) async throws -> SourceOrigin?

    /// Find an active source whose URL provenance has the given canonical
    /// identity. The identity is produced by `URLFetchService.urlIdentity(_:)`.
    func sourceMatchingURLIdentity(_ identity: String) async throws -> SourceSummary?

    /// The full edit history for a source — every `source_versions` row joined
    /// to its `activities` → `agents` (the source-side mirror of
    /// `pageEditHistory`). Ordered NEWEST-FIRST. Read-only: emits nothing.
    func sourceEditHistory(sourceID: SourceID) async throws -> [SourceOrigin]

    /// The active content version for a source, resolved exactly like
    /// `sourceContent` (ref → version, else default-active `MAX(id)`). Returns
    /// nil when the source has no version rows at all. On the protocol (not only
    /// the concrete read helper) so callers — notably the website snapshot store
    /// and the refresh guard — can read it through `any WikiStore` without
    /// downcasting to a concrete backend. Both `GRDBWikiStore` and
    /// `GRDBWikiStore` implement this identically.
    func activeContentVersion(sourceID: SourceID) async throws -> SourceVersion?

    /// The immutable root content version created when a source is ingested.
    /// Returns nil when the source has no version rows.
    func initialContentVersion(sourceID: SourceID) async throws -> SourceVersion?

    /// Rename a source's display_name and rewrite every `[[source:<old>…]]` link
    /// that points at it. Transactional — source row + all affected pages + their
    /// link rows in one commit. Fragment and alias are preserved.
    func renameSource(id: SourceID, to newDisplayName: String) async throws
    /// Set display_name without the link-rewrite/FTS overhead of renameSource.
    func setSourceDisplayName(id: SourceID, displayName: String) async throws

    /// Stamp a source as summarized-into-the-wiki (`sources.ingested_at`).
    /// Two stampers set it: the host, at validated-successful pipeline
    /// ingestion-job completion (#1344), and the agent's ad-hoc chat path via
    /// `wikictl log append --kind ingest --source <id>`. The first completed
    /// ingest wins — see `markSourceIngested(id:)` for the no-rewrite rule.
    /// The UI reads it as the authoritative "Processed" status.
    func markSourceIngested(id: SourceID) async throws

    /// IDs of sources the agent has marked ingested — the deterministic
    /// source of truth for the "Processed" badge (no fuzzy log-title matching).
    func markedSourceIDs() async throws -> Set<String>

    // MARK: - Processed markdown versions (v8, renamed v10)

    /// Append a new content version for a source (the store-level refresh/
    /// re-ingest primitive). Hashes the bytes → CAS blob → new version row →
    /// UPSERT the active ref → refresh the denormalized `sources` mirror, all in
    /// one transaction. Used by the provider refresh path (Phase 3b).
    @discardableResult
    func appendContentVersion(
        sourceID: SourceID, data: Data,
        detectionHints: ContentTypeDetectionHints,
        provenance: SourceProvenance?
    ) async throws -> SourceVersion

    /// Attach acquired bytes to an existing (byteless) source — the
    /// attachment drain's one store write for any acquisition package. Creates
    /// the content version (blob, hash, declared MIME, ext derived from the
    /// MIME), refreshes the denormalized mirror (byte size, ext, MIME, the
    /// validated display filename when supplied), writes the neutral external
    /// provenance, and advances the typed fetch lifecycle to
    /// `formatJobPending` with its exact producer — all in ONE transaction.
    /// Re-syncing identical bytes updates the provenance columns but never
    /// creates a duplicate version (hash-diff, the normal versioning path).
    /// A returned parent identifier is NEVER copied into
    /// `source_versions.external_identity`: that column is the host-side
    /// acquisition identity, not returned metadata.
    @discardableResult
    func attachAcquiredBytes(
        sourceID: SourceID,
        bytes: Data,
        mimeType: String,
        originalFilename: String?,
        externalItemKey: String?,
        externalItemTitle: String?,
        producer: ExtractionInstalledPackageProducer?
    ) async throws -> SourceVersion

    /// Populate the neutral external-provenance columns (and optionally the
    /// display name) for a source whose product arrived as a Markdown
    /// version instead of a blob. Each non-nil argument replaces; nil keeps
    /// the stored value.
    func setAcquisitionProvenance(
        sourceID: SourceID,
        externalItemKey: String?,
        externalItemTitle: String?,
        displayName: String?
    ) async throws

    /// The fetcher markdown result's single-transaction write: the derived
    /// Markdown version, the neutral external provenance, and the
    /// `complete` fetch-state advance commit together.
    @discardableResult
    func appendFetchMarkdown(
        sourceID: SourceID, content: String,
        package: ExtractionInstalledPackageProducer,
        externalItemKey: String?, externalItemTitle: String?,
        sourceVersionID: SourceVersionID
    ) async throws -> SourceMarkdownVersion

    /// Marks one fetch source `complete` — the pipeline is done. Idempotent.
    func markFetchComplete(sourceID: SourceID) async throws

    /// The recovery-scan settle: version-aware variant that only advances
    /// `formatJobPending` → `complete` while `expectedContentVersionID` is
    /// still the source's active content version. Returns `false` when the
    /// active version moved on (a concurrent re-fetch owns the marker now).
    @discardableResult
    func markFetchComplete(
        sourceID: SourceID,
        expectedContentVersionID: SourceVersionID
    ) async throws -> Bool

    /// The typed fetch lifecycle state of one source (`nil` = never a fetch
    /// source).
    func fetchState(sourceID: SourceID) async throws -> SourceFetchState?

    /// Every source still holding a `formatJobPending` marker — the recovery
    /// scan set for the queue startup path.
    func sourcesWithPendingFormatJobs() async throws -> [SourceID]

    /// The latest (HEAD) version of the processed markdown for a source, or nil
    /// when no version exists yet (not yet seeded/extracted).
    func processedMarkdownHead(sourceID: SourceID) async throws -> SourceMarkdownVersion?

    /// True when at least one processed-markdown version exists for this source.
    func hasProcessedMarkdown(sourceID: SourceID) async throws -> Bool

    /// All versions for a source, newest first (HEAD → v1). Empty if none.
    func dedupProcessedMarkdown(sourceID: SourceID, dryRun: Bool) async throws -> ProcessedMarkdownDedupReport
    func processedMarkdownHistory(sourceID: SourceID) async throws -> [SourceMarkdownVersion]

    /// Read a single resolved-markdown version by its smv id (Phase 6). Returns
    /// the blob-decoded `SourceMarkdownVersion`, or `nil` when no row matches.
    /// Used by the pinned-extraction viewer to load the exact extraction a quote
    /// was written against.
    func processedMarkdownVersion(id: SourceMarkdownVersionID) async throws -> SourceMarkdownVersion?

    /// Every source's derived-markdown chain as `[sourceID: [smvID]]`, ULID-asc
    /// per source (chronological; index 0 = v1). Phase 6: the render precompute
    /// builds the `sourceID → [smvID]` map in one query so `linkified` can
    /// resolve `@vN` per occurrence.
    func sourceDerivedChains() async throws -> [SourceID: [SourceMarkdownVersionID]]

    /// Embed descriptors for every **byteless** source, batched in one query
    /// (`[sourceID: SourceEmbedDescriptor]`). Joins the active content version →
    /// activity (`plan`) → agent (`name`), restricted to `blob_hash IS NULL`.
    /// Byteful sources are excluded. Used by the page-reader precompute to feed
    /// `ExternalEmbed.target(for:)` for byteless external embeds.
    func embedDescriptors() async throws -> [SourceID: SourceEmbedDescriptor]

    /// Batched `sourceOrigin(sourceID:)` for ALL sources in one query —
    /// `[SourceID: SourceOrigin]`, same shared column list and `originFrom`
    /// mapper, refs-preferred + MAX(id) fallback, NO blob filter (origins are
    /// visible for fetched sources WITH bytes too, e.g. website snapshots).
    /// READ seam — no mutate/emit. Enumeration callers MUST use this map
    /// instead of per-source `sourceOrigin` calls (N+1).
    func sourceOriginsBySource() async throws -> [SourceID: SourceOrigin]

    // MARK: - Phase 4: website snapshot store primitives

    /// Create the shared fetch activity for a website snapshot. Commits the
    /// agent + activity FIRST (own transaction) so `source_versions.activity_id`
    /// FK is satisfied before any image version is written. Returns the id.
    @discardableResult
    func ensureFetchActivity(provenance: SourceProvenance) async throws -> String

    /// Store one snapshot image as a per-snapshot `.media` source — NO
    /// source-level content-hash dedup (each snapshot owns its image sources);
    /// the blob is still deduped (`INSERT OR IGNORE`). Used by `storeSnapshot`.
    @discardableResult
    func addSnapshotImage(
        filename: String,
        data: Data,
        detectionHints: ContentTypeDetectionHints,
        originalPath: String,
        sourceURL: URL,
        activityID: String,
        role: SourceRole
    ) async throws -> SourceSummary

    /// True when the source's active content version's `activity_id` has
    /// sibling versions with non-null `original_path` (a snapshot page with
    /// images). Used by the refresh guard.
    func hasImageSiblings(sourceID: SourceID) async throws -> Bool

    /// Batched sibling-image resolver maps: per source,
    /// `[original_path → sibling sourceID]`, joined on the source's active
    /// version's `activity_id`. First-wins per path in ULID order (§7).
    func siblingImageResolvers() async throws -> [SourceID: [String: SourceID]]

    /// The producing agent name for each of a source's markdown versions
    /// (smv.id → agents.name), for the alternatives UI labels.
    func processedMarkdownAgentNames(sourceID: SourceID) async throws -> [SourceMarkdownVersionID: String]

    /// All extraction alternatives for a source, newest first, each bundled
    /// with its recoverable provenance (backend display name, model version,
    /// char count) and whether it is the active HEAD. Consolidates
    /// `processedMarkdownHistory` + `processedMarkdownAgentNames` into one join
    /// (smv → activity → agent). For the track C compare/nominate UI.
    func processedMarkdownAlternatives(sourceID: SourceID) async throws -> [ExtractionAlternative]

    /// Append a new full-text markdown version to the chain. Reads the current
    /// head to set `parentID`. Returns the new version.
    @discardableResult
    func appendProcessedMarkdown(sourceID: SourceID, content: String,
                                 origin: SourceMarkdownOrigin, note: String?,
                                 technique: String?) async throws -> SourceMarkdownVersion

    /// Append a `.user` processed-markdown version with compare-and-swap on
    /// the active head: the write commits ONLY when the chain's current head
    /// still equals `expectedHead`; otherwise it throws
    /// `SourceMarkdownConflictError` before any row, ref, FTS, event, or
    /// embedding change. This is the CAS-protected write seam for user/agent
    /// processed-source rewrites (CLI `source edit-markdown`); the trusted
    /// extraction/transcript writers keep using `appendProcessedMarkdown` /
    /// `appendDerivedMarkdown`.
    @discardableResult
    func appendUserProcessedMarkdown(
        sourceID: SourceID, content: String, expectedHead: SourceMarkdownVersionID
    ) async throws -> SourceMarkdownVersion

    /// Append typed, non-user derived markdown and make it the active source
    /// markdown head. This is the canonical persistence seam for extraction and
    /// transcript writers.
    @discardableResult
    func appendDerivedMarkdown(
        sourceID: SourceID, content: String, origin: SourceMarkdownOrigin,
        producer: ExtractionProducer?, providerID: ProviderID?, modelID: ModelID?,
        toolVersion: String?, sourceVersionID: SourceVersionID?, note: String?
    ) async throws -> SourceMarkdownVersion

    /// Append one package-backed result with exact immutable package identity.
    /// The origin is derived: `.extraction` for document packages, `.transcript`
    /// for package transcripts (which REQUIRE `sourceVersionID` — the source's
    /// immutable initial version).
    @discardableResult
    func appendInstalledPackageMarkdown(
        sourceID: SourceID, content: String,
        package: ExtractionInstalledPackageProducer,
        origin: SourceMarkdownOrigin, toolVersion: String?,
        sourceVersionID: SourceVersionID?, note: String?
    ) async throws -> SourceMarkdownVersion

    /// Append one HOST-produced on-device speech transcript as ONE
    /// `.transcript` version with the typed host-speech producer and the
    /// REQUIRED initial source-version link (same lineage rule as a package
    /// transcript). Never attaches a blob and never claims agent cleanup.
    @discardableResult
    func appendHostSpeechTranscript(
        sourceID: SourceID, content: String,
        producer: ExtractionHostSpeechProducer,
        sourceVersionID: SourceVersionID
    ) async throws -> SourceMarkdownVersion

    /// Revert to an older version by appending a NEW version whose content
    /// copies the target. History is preserved; HEAD = the new revert version.
    @discardableResult
    func revertProcessedMarkdown(sourceID: SourceID, to versionID: SourceMarkdownVersionID) async throws -> SourceMarkdownVersion

    /// Record a provenance-carrying extraction alternative (§4.5, §4.7): create
    /// the backend's Agent + an `extract` Activity + a CAS'd markdown row in one
    /// transaction. Does NOT write the `source-derived` ref — alternatives
    /// coexist; the first becomes HEAD by the default-active rule, later ones are
    /// alternatives until nominated via `setActiveMarkdown`.
    @discardableResult
    func recordMarkdownExtraction(
        sourceID: SourceID, content: String, backend: ExtractionBackend,
        sourceVersionID: SourceVersionID?, note: String?, modelVersion: String?
    ) async throws -> SourceMarkdownVersion

    /// Nominate an existing processed-markdown row as the active HEAD for a
    /// source (UPSERT the `source-derived` ref). Used by the alternatives UI,
    /// `wikictl source set-active`, and revert.
    func setActiveMarkdown(sourceID: SourceID, to versionID: SourceMarkdownVersionID) async throws

    // MARK: - Page versions (W0, PR #312)

    /// Append a new page version with CAS (compare-and-swap) conflict
    /// detection. If `expectedHeadVersionID` is non-nil, the save is rejected
    /// with `PageConflictError` when the current head doesn't match (another
    /// writer committed since the editor loaded). When nil, the save is a
    /// blind write (backward-compatible with pre-versioning callers). Returns
    /// the new version's id.
    func appendPageVersion(
        pageID: PageID, title: String, body: String,
        expectedHeadVersionID: PageVersionID?,
        lastEditedBy: String?, provenance: [PageVersionSourceInput]
    ) async throws -> PageVersionID

    /// Immutable source evidence for one page version. Compatibility readers
    /// return an empty collection against v47 instead of attempting a schema
    /// migration.
    func pageVersionSources(versionID: PageVersionID) async throws -> [PageVersionSource]
    func pageHeadSources(pageID: PageID) async throws -> [PageVersionSource]
    func sourceReferencingPageVersions(sourceID: SourceID) async throws -> [PageVersionID]

    /// The distinct pages whose recorded page-version provenance cites any of
    /// `sourceIDs` — the inverse of `sourceReferencingPageVersions(sourceID:)`
    /// and the evidence seam for the queue Overview's "Outputs" section
    /// (pages appear only because a citation edge says so). Bounded by
    /// `limit` (a non-positive limit returns `[]`); when at least `limit`
    /// pages match, the result is truncated at exactly `limit` rows —
    /// callers must treat a full-page result as a floor (e.g. "200+"),
    /// never a verified total. Ordered by title (case-insensitive) then
    /// page id, with `nil`-title rows placed last, so the result is
    /// deterministic for a given store state. Titles resolve from the live
    /// `pages` row and are `nil` when the page row has vanished — callers
    /// degrade honestly. Read-only: routes through `dbWriter.read` (usable
    /// from read-only store handles) and emits no `ResourceChangeEvent`.
    func pagesCitingSources(sourceIDs: [SourceID], limit: Int) async throws -> [CitedPage]

    /// Typed read projections over existing source-markdown activity data.
    func extractionProvenance(markdownVersionID: SourceMarkdownVersionID) async throws -> ExtractionProvenance?
    func activeExtractionProvenance(sourceID: SourceID) async throws -> ExtractionProvenance?

    /// Resolve the active page-content version id (ref → version_id, or
    /// MAX(id) if no ref row exists — the default-active rule). Returns nil if
    /// the page has no versions (shouldn't happen post-migration).
    func pageHeadVersionID(pageID: PageID) async throws -> PageVersionID?

    /// The full version chain for a page, ordered by ULID (chain order).
    func pageVersionHistory(pageID: PageID) async throws -> [PageVersionSummary]

    /// The origin provenance of a page's active (HEAD) version: joins
    /// `refs → page_versions → activities → agents` (the PROV-DM read
    /// mirror of `sourceOrigin(sourceID:)`). Returns `nil` when the page has
    /// no version rows (unknown id). `agentName` is `chat:<id>` /
    /// `agent:<kind>` / `user` / a model id (the structured upgrade of the
    /// #131 flat `last_edited_by` string); `agentKind` is its PROV kind
    /// (chat / agent / human / model / software). Pre-v39 rows and unknown
    /// authors degrade to the shared `"legacy-import"` agent (no crash). On
    /// the protocol (not only the concrete read helper) so callers — notably
    /// `PageDetailView` and `wikictl page info` — can route through it via
    /// `any WikiStore`. No default implementation (mirrors `sourceOrigin`):
    /// `GRDBWikiStore` is the sole conformer; a future mock/test double must
    /// stub `nil`.
    func pageOrigin(pageID: PageID) async throws -> PageOrigin?

    /// The full edit history for a page — every `page_versions` row joined to
    /// its `activities` → `agents` (extending `pageVersionHistory` with the
    /// agent/activity join). Ordered OLDEST-FIRST (matches `pageVersionHistory`
    /// so `entry.last` is the HEAD). An empty page (`createPage`'s empty root)
    /// is included as one entry (kind 'import'); a fresh-then-edited page
    /// therefore returns exactly 2 entries (the empty root + the first real
    /// edit). NULL activity/agent columns degrade gracefully. New protocol
    /// requirement (no default — mirrors `pageOrigin`/`sourceOrigin`).
    func pageEditHistory(pageID: PageID) async throws -> [PageOrigin]

    /// Read the full blob-decoded body of an arbitrary page version by its id
    /// (the read-side counterpart of `revertPage`'s internal `page_versions →
    /// blobs` join). Returns `nil` when no row matches. READ-ONLY: routes
    /// through `dbWriter.read` and emits no `ResourceChangeEvent`. Used by the
    /// Versions window to view/diff a historical version without restoring it.
    func pageVersionBody(versionID: PageVersionID) async throws -> String?

    // MARK: - Exact-version OKF trust, lifecycle, and freshness (v52)

    func pageOKFMetadata(versionID: PageVersionID, includeCorrected: Bool) async throws -> PageOKFTrustMetadata?
    func sourceMarkdownOKFMetadata(
        versionID: SourceMarkdownVersionID, includeCorrected: Bool
    ) async throws -> SourceMarkdownOKFTrustMetadata?

    func setPageOKFStatus(versionID: PageVersionID, status: OKFConceptStatus?) async throws
    func setSourceMarkdownOKFStatus(
        versionID: SourceMarkdownVersionID, status: OKFConceptStatus?
    ) async throws
    func setPageOKFFreshness(
        versionID: PageVersionID, policy: OKFFreshnessPolicy?
    ) async throws
    func setSourceMarkdownOKFFreshness(
        versionID: SourceMarkdownVersionID, policy: OKFFreshnessPolicy?
    ) async throws

    @discardableResult
    func recordPageOKFVerification(
        versionID: PageVersionID, verifier: OKFVerifierIdentity,
        verifiedAt: Date, basis: OKFVerificationBasis,
        freshnessPolicy: OKFFreshnessPolicy?
    ) async throws -> OKFVerificationID
    @discardableResult
    func recordSourceMarkdownOKFVerification(
        versionID: SourceMarkdownVersionID, verifier: OKFVerifierIdentity,
        verifiedAt: Date, basis: OKFVerificationBasis,
        freshnessPolicy: OKFFreshnessPolicy?
    ) async throws -> OKFVerificationID

    func correctPageOKFVerification(
        versionID: PageVersionID, verificationID: OKFVerificationID,
        correctingVerifier: OKFVerifierIdentity, correctedAt: Date,
        reason: OKFVerificationCorrectionReason?
    ) async throws
    func correctSourceMarkdownOKFVerification(
        versionID: SourceMarkdownVersionID, verificationID: OKFVerificationID,
        correctingVerifier: OKFVerifierIdentity, correctedAt: Date,
        reason: OKFVerificationCorrectionReason?
    ) async throws

    /// Revert a page to a specific version: repoint the `page-content` ref to
    /// `versionID` and update the denormalized `pages.body_markdown` from the
    /// version's blob. Emits a `.page .updated` change event.
    func revertPage(pageID: PageID, to versionID: PageVersionID) async throws

    /// Restore a page to a previous version by **appending a new version node**
    /// (mirrors `revertProcessedMarkdown` for sources). The new row reuses the
    /// target's `blob_hash` (CAS dedup — zero new blob bytes), records a
    /// `'restore'` PROV activity so the restore is auditable in history, and
    /// becomes the new HEAD (ref repointed to the NEW node). History is never
    /// mutated. Returns the new version's id. Emits a `.page .updated` event.
    @discardableResult
    func restorePage(pageID: PageID, to versionID: PageVersionID) async throws -> PageVersionID

    // MARK: - Workspaces (W1, PR #312)

    /// Create a durable, named workspace for a speculative ingestion branch.
    /// Returns the new workspace's id. The workspace starts in `open` status.
    func createWorkspace(name: String?, activityID: String?) async throws -> WorkspaceID

    /// Read the workspace's current status + metadata.
    func workspaceSummary(id: WorkspaceID) async throws -> WorkspaceSummary?

    /// List all page-overlay refs in a workspace (the write set).
    func workspaceRefs(workspaceID: WorkspaceID) async throws -> [WorkspaceRef]

    /// Write a page version into the workspace's overlay: append a
    /// `page_versions` row + UPSERT the `workspace_refs` row (recording
    /// `base_version_id` = main head at first touch). Does NOT touch the
    /// `pages` mirror or main `refs` — main is untouched until merge.
    /// Returns the new version's id. `author` threads the provenance identity
    /// (#763: `agent:ingest` / `chat:<id>` / `user`) into the workspace
    /// version's activity — nil degrades to the shared `legacy-import` agent.
    func workspaceWritePage(
        workspaceID: WorkspaceID, pageID: PageID, title: String, body: String,
        author: String?, provenance: [PageVersionSourceInput]
    ) async throws -> PageVersionID?

    /// Resolve the workspace's current version id for a page (overlay read).
    /// Returns nil if the workspace hasn't touched this page.
    func workspacePageVersion(workspaceID: WorkspaceID, pageID: PageID) async throws -> PageVersionID?

    /// Overlay read for the workspace's staged page body (Phase 7). Returns the
    /// body the agent would see if it read the page from within this workspace —
    /// either the workspace's version blob (existing page) or the staged blob
    /// (created page). Returns nil if the workspace hasn't touched this page,
    /// so the caller falls through to the main version.
    func workspacePageBody(workspaceID: WorkspaceID, pageID: PageID) async throws -> String?

    /// Stage wiki-index changes into the workspace (`index_body` +
    /// `index_base_version`). Phase 7: routed from `index set --workspace`.
    func setWorkspaceIndexBody(
        workspaceID: WorkspaceID, indexBody: String, indexBaseVersion: String
    ) async throws

    /// Attempt a fast-forward-only merge. For each workspace_ref: if main head
    /// == base_version_id (or base is nil = page created in workspace), fast-
    /// forward (repoint main ref + update mirror + links/FTS). Any divergence
    /// → park the workspace as `conflicted` (durable, retryable). On success,
    /// set status to `merged`.
    ///
    /// Returns the page IDs that were merged (Phase 6). After the merge
    /// transaction commits, those pages are re-embedded and an ingest-
    /// completion log entry is appended — both best-effort.
    @discardableResult
    func workspaceMerge(workspaceID: WorkspaceID) async throws -> [String]

    /// Abandon a workspace: set status to `abandoned` + delete its
    /// `workspace_refs`. Orphaned versions/blobs fall to lazy GC.
    func abandonWorkspace(id: WorkspaceID) async throws

    /// Refresh (re-base) a workspace against current main: for each
    /// workspace_ref, run diff3 against the new main head. If clean, update
    /// `base_version_id` to current main_head. If conflict, park.
    func workspaceRefresh(workspaceID: WorkspaceID) async throws

    /// List persisted conflict details for a parked workspace (W3).
    func workspaceConflicts(workspaceID: WorkspaceID) async throws -> [WorkspaceConflict]

    /// Resolve a conflict: write the resolved body as a new workspace
    /// version for the page + delete the conflict row (W3). After resolving
    /// all conflicts, call `workspaceRetryMerge`.
    func workspaceResolveConflict(
        workspaceID: WorkspaceID, pageID: PageID, body: String
    ) async throws

    /// Set a conflicted workspace back to `open` and attempt merge again
    /// (W3). Resolves remaining conflicts (or parks again).
    func workspaceRetryMerge(workspaceID: WorkspaceID) async throws

    /// Reap stale open workspaces: mark any workspace with status `open`
    /// whose `updated_at` is older than the TTL as `abandoned` (W4, PR #312).
    /// Called on app launch or via `wikictl workspace reap` to clean up
    /// crashed/abandoned runs. Returns the number of workspaces reaped.
    func reapStaleWorkspaces(ttl: TimeInterval) async throws -> Int

    // MARK: - Log + wiki index (Phase B)
    //
    // The append-only `log` write and the singleton `wiki_index` read/write live
    // on the protocol so the `wikictl log append` / `index set` commands run
    // against `WikiStore` (testable against any conforming store), mirroring how
    // the `page` commands do. The `log.md` read-projection helper
    // (`listAllLogEntriesOrderedByID`) stays concrete on `GRDBWikiStore`, exactly
    // like `listAllPagesOrderedByID` / `listAllSourcesOrderedByID`.

    /// Append one row to the append-only chronological log, returning the inserted
    /// entry (so the caller can echo its id).
    @discardableResult
    func appendLog(kind: LogEntry.Kind, title: String, note: String?) async throws -> LogEntry

    /// The most recent `limit` log entries in chronological order (oldest-of-the-tail
    /// first), for the live state snapshot the operation prompts inject. On the
    /// protocol (not only the concrete read helper) so `WikiStoreModel` can gather
    /// the snapshot without downcasting. An empty/absent log yields `[]`.
    func recentLogEntries(limit: Int) async throws -> [LogEntry]

    /// Read the curated singleton index document (projected at the root as
    /// `index.md`). Returns the seeded default if absent.
    func getWikiIndex() async throws -> WikiIndex

    /// Replace the wiki-index body wholesale, bumping its version + `updated_at`.
    func updateWikiIndex(body: String) async throws

    // MARK: - Semantic search (v14 chunk embeddings)

    /// Store or replace ALL chunk embeddings for a page (one 512 × Float32 BLOB
    /// per text chunk). Replaces any existing chunks for the page atomically.
    func storePageChunks(id: PageID, chunks: [Data]) async throws

    /// Pages with no chunk embeddings yet, as `(id, embeddable text)`. Used by
    /// the background embedding backfill (read on the caller's thread; the
    /// embedding compute runs off it).
    func missingPageEmbeddingWork() async throws -> [(id: PageID, text: String)]

    /// Search pages semantically (cosine similarity via Swift-side
    /// `VectorCosine`, ranked by each page's best-matching chunk). The cosine
    /// leg runs only when `EmbeddingService.isAvailable` (bundled MiniLM) AND `EmbeddingService.embeddingBlob(for:)` both resolve —
    /// otherwise the BM25 leg alone is returned.
    ///
    /// - Parameter bm25Leg: The pre-computed, best-first BM25 leg from Tantivy
    ///   (Phase 2 / #649). This is the SOLE lexical path after #634 dropped
    ///   FTS5. nil/empty means no BM25 leg at all — the result is cosine-only
    ///   (empty under `swift test` where MiniLM is unavailable). Callers
    ///   (the model, `wikictl`) resolve the Tantivy leg before calling; the
    ///   store fuses both legs via `RankFusion.rrf` exactly as before.
    func searchSimilar(query: String, limit: Int, bm25Leg: [WikiPageSummary]?) async throws -> [WikiPageSummary]

    // MARK: - Semantic source search (v14 source chunk embeddings)

    /// Store or replace ALL chunk embeddings for a source. Mirrors
    /// `storePageChunks` for sources.
    func storeSourceChunks(id: SourceID, chunks: [Data]) async throws

    /// Sources with no chunk embeddings yet, as `(id, embeddable text)`. Mirrors
    /// `missingPageEmbeddingWork`.
    func missingSourceEmbeddingWork() async throws -> [(id: SourceID, text: String)]

    /// Search sources semantically (cosine similarity via Swift-side
    /// `VectorCosine`, ranked by each source's best-matching chunk). Mirrors
    /// `searchSimilar`.
    ///
    /// - Parameter bm25Leg: The pre-computed best-first BM25 leg from Tantivy
    ///   (post-#634, the sole lexical path). See `searchSimilar(query:limit:bm25Leg:)`.
    func searchSimilarSources(query: String, limit: Int, bm25Leg: [SourceSummary]?) async throws -> [SourceSummary]

    // MARK: - Bookmark nodes (Bookmarks sidebar tree)

    /// All bookmark nodes (flat), ordered so that parents precede children and
    /// siblings sort by position. The tree is assembled by `BookmarkTreeBuilder`.
    func listBookmarkNodes() async throws -> [BookmarkNode]

    /// Insert a new bookmark node, shifting sibling positions ≥ `position` up by 1.
    /// Returns the inserted node with its generated id.
    @discardableResult
    func createBookmarkNode(
        parentID: BookmarkID?,
        position: Int,
        content: BookmarkNode.Content
    ) async throws -> BookmarkNode

    /// Update the label of a bookmark node (folders only).
    func renameBookmarkFolder(id: BookmarkID, to label: String) async throws

    /// Retarget a bookmark reference to a new page/source/chat target.
    /// Folders cannot be retargeted.
    func retargetBookmarkNode(id: BookmarkID, to content: BookmarkNode.Content) async throws

    /// Delete a bookmark node by id. `ON DELETE CASCADE` removes descendants.
    func deleteBookmarkNode(id: BookmarkID) async throws

    /// Move a node to a new parent and/or position. Renumber siblings of both
    /// the old and new parent so positions stay contiguous (0, 1, 2, …).
    func moveBookmarkNode(id: BookmarkID, toParentID: BookmarkID?, position: Int) async throws

    // MARK: - Persisted chats (issue #119 phase 1)

    /// Create a new chat row. `id` is a fresh ULID; `createdAt`/`updatedAt` both
    /// start at "now"; `messageCount` starts at 0. Returns the inserted summary.
    @discardableResult
    func createChat(kind: ChatKind, title: String) async throws -> ChatSummary

    /// `createChat(kind:title:)`, atomically seeding the draft's provider,
    /// model, configured thinking intent, and resolved effective value.
    /// `modelProviderId == nil` means no model override.
    @discardableResult
    func createChat(
        kind: ChatKind, title: String,
        modelProviderId: ProviderID?, modelId: ModelID?,
        configuredThinkingOptionID: ChatConfigurationValueID?,
        effectiveThinkingOptionID: ChatConfigurationValueID?
    ) async throws -> ChatSummary

    /// `createChat(kind:title:)` composed with the chat's initial attachment
    /// targets: the chats row and the ordered `chat_attachments` rows persist
    /// in ONE transaction, so a failure leaves nothing behind.
    @discardableResult
    func createChat(
        kind: ChatKind, title: String, attachments: [ChatAttachmentTarget]
    ) async throws -> ChatSummary

    /// A chat's ordered attachment targets (kind + raw id; names resolve
    /// fresh at restore). Empty for a chat with no persisted chips.
    func chatAttachments(chatID: ChatID) async throws -> [ChatAttachmentTarget]

    /// Replaces a chat's whole attachment-target set, ordered, in one
    /// transaction. Throws `.chatNotFound` if the chat has no row.
    func setChatAttachments(chatID: ChatID, targets: [ChatAttachmentTarget]) async throws

    /// Append the given events as new `chat_messages` rows, in one transaction:
    /// each row gets the next dense `seq` (continuing from the chat's current
    /// max), `role` from `event.chatRole`, `event_json` from encoding `event`,
    /// and `text` from `event.plainText`. Bumps `chats.updated_at` to "now" —
    /// skipped entirely (including the `updated_at` bump) when `events` is
    /// empty. Throws `.notFound` if `chatID` has no row. Returns the inserted
    /// messages in `seq` order.
    @discardableResult
    func appendChatMessages(chatID: ChatID, events: [AgentEvent]) async throws -> [ChatMessage]

    /// All chat summaries, most-recently-updated first (ties broken by
    /// insertion order), for the history list.
    func listChats() async throws -> [ChatSummary]

    /// A chat's messages in `seq` order. Tolerant read: a row whose
    /// `event_json` fails to decode (e.g. a future event case) is skipped
    /// rather than failing the whole read.
    func chatMessages(chatID: ChatID) async throws -> [ChatMessage]

    /// Rename a chat's title, bumping `updated_at`. Throws `.notFound` if no
    /// chat has `id`.
    func renameChat(id: ChatID, to title: String) async throws

    /// Set a chat's title ONLY when its current title is empty, in one
    /// conditional `UPDATE` (`WHERE id = ? AND title = ''`). The first send
    /// titles an untouched empty chat through this without racing a concurrent
    /// manual rename into a stale overwrite. Bumps `updated_at` and refreshes
    /// the `chat_search` sidecar when the title is written.
    ///
    /// Returns `true` when the title was written (exactly one `.chat .updated`
    /// event is emitted) and `false` when the chat exists with a nonempty
    /// title (no event). Throws `.chatNotFound` when no chat has `id`.
    @discardableResult
    func setChatTitleIfEmpty(chatID: ChatID, title: String) async throws -> Bool

    /// Replace a chat's title ONLY when it still equals `expectedTitle`, in
    /// one conditional `UPDATE` (`WHERE id = ? AND title = ?`). The
    /// provisional→final upgrade: the first send writes a provisional title,
    /// and the summarizer's generated title replaces exactly that text — a
    /// manual rename (any other current title) makes the update match no row
    /// and the rename wins. Bumps `updated_at` and refreshes the
    /// `chat_search` sidecar when the title is written.
    ///
    /// Returns `true` when the title was written (exactly one `.chat .updated`
    /// event is emitted) and `false` when the current title differs (no
    /// event). Throws `.chatNotFound` when no chat has `id`.
    @discardableResult
    func setChatTitleIf(
        chatID: ChatID, expectedTitle: String, title: String
    ) async throws -> Bool

    /// Delete a chat. `ON DELETE CASCADE` removes its messages. No error if
    /// `id` doesn't exist.
    func deleteChat(id: ChatID) async throws

    /// Write the one-line summary of the model's first response (issue #411),
    /// bumping `updated_at`. Throws `.notFound` if no chat has `id`.
    /// Write or clear the ACP session ID for resume (#830). Pass `nil` to
    /// clear (terminal teardown / permanent resume failure). Bumps
    /// `updated_at`.
    func updateChatAcpSessionId(chatID: ChatID, acpSessionId: AcpSessionID?) async throws

    /// Write or clear the per-chat model override while preserving its thinking
    /// fields. Use the coherent mutation below for UI provider/model switches.
    func updateChatModelOverride(id: ChatID, providerId: ProviderID?, modelId: ModelID?) async throws

    /// Atomically write provider/model selection, configured thinking intent,
    /// and effective thinking value. Emits exactly one `.chat .updated` event.
    func updateChatModelAndThinkingSelection(
        chatID: ChatID,
        providerID: ProviderID?,
        modelID: ModelID?,
        configuredThinkingID: ChatConfigurationValueID?,
        effectiveThinkingID: ChatConfigurationValueID?
    ) async throws

    /// One chat summary by id. Throws `.notFound` if no chat has `id`.
    func getChat(id: ChatID) async throws -> ChatSummary

    /// Write the cached one-line summary for a single transcript item
    /// (chat-summary plan §3.5; v54, issue #1266 — the summary lives on the
    /// durable `chat_transcript_items` row, keyed by cursor). The chat row is
    /// the change-emission resource (there is no `.message` resource kind);
    /// emits `.chat .updated` with the chat's id. Idempotent at the SQL level;
    /// the caller short-circuits on a non-nil cached summary to enforce
    /// compute-once (AC.6).
    func updateMessageSummary(
        chatID: ChatID, cursor: ChatTranscriptCursor, summary: String, kind: ChatMessageSummaryKind
    ) async throws

    /// Upsert a streaming assistant row under a stable draft handle (#826).
    /// First call INSERTs (is_draft=1); subsequent calls UPDATE the same row's
    /// `event_json`/`text` in place. `isDraft=false` finalizes (is_draft=0,
    /// bumps `chats.updated_at` + refreshes chat_search). Draft checkpoints do
    /// NOT bump `updated_at` (C6). Throws `.notFound` if `chatID` has no row.
    func checkpointStreamingMessage(
        chatID: ChatID, handle: String, event: AgentEvent, isDraft: Bool
    ) async throws

    /// Finalize any stale draft rows for a chat (C8). Called on chat reopen
    /// so a draft left by an interrupted turn (hard kill) is no longer marked
    /// in-progress. Sets `is_draft=0` for all draft rows belonging to `chatID`.
    func finalizeStaleDrafts(forChat chatID: ChatID) async throws

    /// Persist durable Phase 2 turns for daemon-owned claiming/recovery. The
    /// `commandID` boundary is idempotent per chat: re-enqueueing the same
    /// submission returns the existing row rather than duplicating it.
    @discardableResult
    func enqueuePersistedChatTurn(chatID: ChatID, submission: ChatTurnSubmission) async throws -> PersistedChatTurn

    /// Durable turn rows in ordinal order for a chat.
    func listPersistedChatTurns(chatID: ChatID) async throws -> [PersistedChatTurn]

    /// Edit a queued durable turn in place, preserving `turnID` / `commandID`.
    @discardableResult
    func editPersistedChatTurn(
        chatID: ChatID,
        turnID: ChatTurnID,
        userText: String,
        contextReferences: [ChatContextReference],
        editedAt: Date
    ) async throws -> PersistedChatTurn

    /// Remove a durable queued turn before it is claimed. Returns whether a row
    /// was removed.
    @discardableResult
    func removePersistedQueuedChatTurn(chatID: ChatID, turnID: ChatTurnID) async throws -> Bool

    /// Atomically cancel one unclaimed queued turn in place. The row, ordinal,
    /// and submission identity are retained; the returned row has terminal
    /// `cancelled` state, a cancellation timestamp, and cancellation metadata.
    /// Returns nil when the matching row is absent or is no longer queued.
    @discardableResult
    func cancelUnclaimedPersistedChatTurn(chatID: ChatID, turnID: ChatTurnID) async throws -> PersistedChatTurn?

    /// Atomically claim the oldest currently-queued turn for provider
    /// submission. Returns nil when no queued turn remains.
    @discardableResult
    func claimNextPersistedChatTurn(
        chatID: ChatID,
        claimID: ChatTurnClaimID,
        claimedAt: Date
    ) async throws -> PersistedChatTurn?

    @discardableResult
    func claimNextPersistedChatTurn(
        chatID: ChatID,
        claimID: ChatTurnClaimID,
        claimedAt: Date,
        providerID: ProviderID?,
        modelID: ModelID?
    ) async throws -> PersistedChatTurn?

    /// Record the at-most-once boundary where a claimed turn is handed to the
    /// provider/runtime.
    @discardableResult
    func markPersistedChatTurnProviderSubmitted(
        chatID: ChatID,
        turnID: ChatTurnID,
        claimID: ChatTurnClaimID,
        providerSessionID: AcpSessionID?,
        submittedAt: Date
    ) async throws -> PersistedChatTurn

    /// Mark a claimed or submitted durable turn terminal.
    @discardableResult
    func finishPersistedChatTurn(
        chatID: ChatID,
        turnID: ChatTurnID,
        claimID: ChatTurnClaimID,
        state: ChatTurnPersistenceState,
        terminalMessage: String?
    ) async throws -> PersistedChatTurn

    @discardableResult
    func finishPersistedChatTurn(
        chatID: ChatID,
        turnID: ChatTurnID,
        claimID: ChatTurnClaimID,
        state: ChatTurnPersistenceState,
        terminalMessage: String?,
        finishedAt: Date,
        usage: ChatTurnUsageValues?
    ) async throws -> PersistedChatTurn

    func chatTurnUsage(chatID: ChatID, turnID: ChatTurnID) async throws -> ChatTurnUsage?
    func latestChatTurnUsage(chatID: ChatID) async throws -> ChatTurnUsage?
    func chatUsageSummary(chatID: ChatID) async throws -> ChatUsageSummary

    @discardableResult
    func updatePersistedChatTurnUsage(
        chatID: ChatID,
        turnID: ChatTurnID,
        claimID: ChatTurnClaimID,
        usage: ChatTurnUsageValues
    ) async throws -> PersistedChatTurn

    /// Persist typed transcript rows while also maintaining the current
    /// renderer compatibility projection.
    @discardableResult
    func appendChatTranscriptItems(
        chatID: ChatID,
        items: [ChatTranscriptItem]
    ) async throws -> [PersistedChatTranscriptItem]

    /// Cursor-page authoritative typed transcript history.
    func readChatTranscriptPage(
        chatID: ChatID,
        after cursor: ChatTranscriptCursor?,
        limit: Int
    ) async throws -> ChatTranscriptPage

    /// Current high-water transcript cursor for a chat (`0` when empty).
    func chatTranscriptCheckpoint(chatID: ChatID) async throws -> ChatTranscriptCursor

    /// All chat summaries ordered by ULID (creation order) — for the File
    /// Provider projection. Mirrors `listAllPagesOrderedByID()`.
    func listAllChatsOrderedByID() async throws -> [ChatSummary]

    /// Resolve a `[[chat:…]]` target to a chat id. Case-insensitive; lowest
    /// ULID wins on a duplicate-title collision.
    func resolveChatByTitle(_ title: String) async throws -> ChatID?

    // MARK: - Semantic chat search (v28 chat chunk embeddings)

    /// Store or replace ALL chunk embeddings for a chat. Mirrors
    /// `storePageChunks`/`storeSourceChunks` (used by the bulk search-index
    /// upgrade; incremental appends embed inline).
    func storeChatChunks(id: ChatID, chunks: [Data]) async throws

    /// Chats with no chunk embeddings yet, as `(id, embeddable text)`. Mirrors
    /// `missingPageEmbeddingWork`/`missingSourceEmbeddingWork`.
    func missingChatEmbeddingWork() async throws -> [(id: ChatID, text: String)]

    /// Search chats semantically + lexically (hybrid RRF, same as
    /// `searchSimilar`/`searchSimilarSources`). The semantic cosine leg runs
    /// when the embedder is loaded; the lexical leg is the supplied Tantivy
    /// BM25 leg (post-#634, the sole lexical path).
    ///
    /// - Parameter bm25Leg: The pre-computed best-first BM25 leg from Tantivy
    ///   (post-#634). See `searchSimilar(query:limit:bm25Leg:)`.
    func searchSimilarChats(query: String, limit: Int, bm25Leg: [ChatSummary]?) async throws -> [ChatSummary]

    // MARK: - Blob GC (#253)

    /// Sweep **orphaned** blob rows — blobs no version references (the leak left
    /// by `deleteSource`, which cascades version rows but not their blobs).
    /// `dryRun == true` reports the orphan count + reclaimable bytes WITHOUT
    /// deleting; `false` deletes them in one transaction, so the returned report
    /// matches exactly what was reclaimed. Classified NO_EMIT on the concrete
    /// store: vacuuming orphans changes no projected `ResourceKind`.
    @discardableResult
    func vacuumBlobs(dryRun: Bool) async throws -> BlobVacuumReport

    /// Detect canonical MIME values for active byte-bearing sources with a NULL mirror.
    @discardableResult
    func repairMIME(dryRun: Bool) async throws -> MIMERepairReport

    /// Sweep **orphaned** activity rows — activities no version references (the
    /// leak left by `deleteSource`, which cascades version rows but not their
    /// activities, issue #257). `dryRun == true` reports the orphan count
    /// WITHOUT deleting; `false` deletes them in one transaction. Classified
    /// NO_EMIT: vacuuming orphans changes no projected `ResourceKind` (the
    /// `activities` count folds into the changeToken but the token only needs
    /// to *change* on mutation, which a GC delete does).
    @discardableResult
    func vacuumActivities(dryRun: Bool) async throws -> ActivityVacuumReport

    /// Sweep **orphaned** `page_versions` rows — versions not reachable from
    /// any `page-content` ref target (by walking `parent_id`/`merge_parent_id`
    /// chains), and not referenced by any `workspace_refs` row. `dryRun == true`
    /// reports the orphan count WITHOUT deleting; `false` deletes them in one
    /// transaction. Classified NO_EMIT: vacuuming orphans changes no projected
    /// `ResourceKind` — the served tree is unaffected.
    @discardableResult
    func vacuumPageVersions(dryRun: Bool) async throws -> PageVersionVacuumReport

    // MARK: - Wiki metadata (v37, issue #477)

    /// Read a metadata value for `key`, or `nil` if the key doesn't exist.
    /// Used to persist one-time work flags (e.g. link-reconcile version) so
    /// they survive model recreation between launches.
    func getMetadata(_ key: String) async throws -> String?

    /// Set a metadata value for `key` (upsert). NO-EMIT: metadata flags don't
    /// change projected content — they only gate one-time maintenance work.
    func setMetadata(_ key: String, value: String) async throws
}

// MARK: - searchSimilar default-argument convenience (Phase 2 bm25Leg)
//
// Protocol requirements can't carry default arguments, so the 2-arg legacy
// entry points live here. As of #634 (FTS5 dropped), `bm25Leg == nil` has NO
// BM25 leg at all (the store's FTS5 fallback was removed — Tantivy is the sole
// lexical path now). The semantic cosine leg still runs; with no Tantivy leg
// AND no cosine query blob (MiniLM unavailable under `swift test`), the
// result is empty. Callers MUST resolve a Tantivy leg explicitly to get
// lexical matches. Migrate to `searchSimilar(query:limit:bm25Leg:)` (or the
// kind-specific equivalent) and resolve a Tantivy leg first.

extension WikiStore {
    func workspaceWritePage(
        workspaceID: WorkspaceID, pageID: PageID, title: String, body: String,
        author: String? = nil
    ) async throws -> PageVersionID? {
        try await workspaceWritePage(
            workspaceID: workspaceID, pageID: pageID, title: title, body: body,
            author: author, provenance: [])
    }
    func createPage(title: String, createdBy: String? = nil) async throws -> WikiPage {
        try await createPage(title: title, createdBy: createdBy, provenance: [])
    }

    func createPage(
        title: String, createdBy: String?, provenance: [PageVersionSourceInput]
    ) async throws -> WikiPage {
        try await createPage(title: title, body: "", createdBy: createdBy, provenance: provenance)
    }

    func updatePage(id: PageID, title: String, body: String, lastEditedBy: String? = nil) async throws {
        try await updatePage(id: id, title: title, body: body, lastEditedBy: lastEditedBy, provenance: [])
    }

    func appendPageVersion(
        pageID: PageID, title: String, body: String,
        expectedHeadVersionID: PageVersionID?, lastEditedBy: String? = nil
    ) async throws -> PageVersionID {
        try await appendPageVersion(
            pageID: pageID, title: title, body: body,
            expectedHeadVersionID: expectedHeadVersionID,
            lastEditedBy: lastEditedBy, provenance: [])
    }

    /// DOCUMENTED SEQUENTIAL DEFAULT — NOT ATOMIC. The protocol-extension
    /// fallback for ``WikiStore/upsertPage(id:title:rawBody:expectation:author:provenance:)``
    /// on non-GRDB conformers (test doubles): it runs the legacy multi-call
    /// sequence — resolve, write page, replace links — as SEPARATE store calls,
    /// each with its own transaction and event, exactly as `PageUpsert` did
    /// before the composed method existed. `GRDBWikiStore` overrides this
    /// requirement with the real one-transaction implementation; atomicity and
    /// single-event guarantees are only promised (and tested) on that store.
    @discardableResult
    func upsertPage(
        id: PageID?, title: String, rawBody: String,
        expectation: PageWriteExpectation,
        author: String? = nil,
        provenance: [PageVersionSourceInput] = []
    ) async throws -> PageUpsert.Outcome {
        try await PageUpsert.upsertSequential(
            in: self, id: id, title: title, rawBody: rawBody,
            expectation: expectation, author: author, provenance: provenance)
    }
    /// Legacy 2-arg entry point — `nil` bm25Leg means NO BM25 leg post-#634.
    /// See `searchSimilar(query:limit:bm25Leg:)`.
    ///
    /// Deprecated (#637 / #634): call `searchSimilar(query:limit:bm25Leg:)`
    /// and resolve a Tantivy leg via `WikiStoreModel.resolveTantivyLeg(...)` (app)
    /// or `CLITantivyLegResolver` (CLI). A `nil` leg yields cosine-only (empty
    /// under `swift test` where MiniLM is unavailable).
    @available(*, deprecated, message: "Pass an explicit `bm25Leg:` — resolve a Tantivy leg for the BM25 leg, or `nil` for cosine-only. See #637 / #634.")
    public func searchSimilar(query: String, limit: Int) async throws -> [WikiPageSummary] {
        try await searchSimilar(query: query, limit: limit, bm25Leg: nil)
    }

    /// Legacy 2-arg entry point for sources. See
    /// `searchSimilarSources(query:limit:bm25Leg:)`.
    ///
    /// Deprecated (#637 / #634): call `searchSimilarSources(query:limit:bm25Leg:)`
    /// and resolve a Tantivy leg. See ``searchSimilar(query:limit:)``.
    @available(*, deprecated, message: "Pass an explicit `bm25Leg:` — resolve a Tantivy leg for the BM25 leg, or `nil` for cosine-only. See #637 / #634.")
    public func searchSimilarSources(query: String, limit: Int) async throws -> [SourceSummary] {
        try await searchSimilarSources(query: query, limit: limit, bm25Leg: nil)
    }

    /// Legacy 2-arg entry point for chats. See
    /// `searchSimilarChats(query:limit:bm25Leg:)`.
    ///
    /// Deprecated (#637 / #634): call `searchSimilarChats(query:limit:bm25Leg:)`
    /// and resolve a Tantivy leg. See ``searchSimilar(query:limit:)``.
    @available(*, deprecated, message: "Pass an explicit `bm25Leg:` — resolve a Tantivy leg for the BM25 leg, or `nil` for cosine-only. See #637 / #634.")
    public func searchSimilarChats(query: String, limit: Int) async throws -> [ChatSummary] {
        try await searchSimilarChats(query: query, limit: limit, bm25Leg: nil)
    }
}

/// One consistent page read: the page row AND the active page-content
/// version id, taken from one store snapshot. `GetPage` publishes the pair
/// together (the version id on the page and on its content reference), so
/// the two facts must describe the same instant — a separate head read
/// after the metadata would let a concurrent edit pair older metadata with
/// a newer version id.
public struct PageHeadSnapshot: Sendable, Equatable {
    public let page: WikiPage
    public let headVersionID: PageVersionID?

    public init(page: WikiPage, headVersionID: PageVersionID?) {
        self.page = page
        self.headVersionID = headVersionID
    }
}

public extension WikiStore {
    /// The page and its active page-content version id (the same resolution
    /// rule `pageHeadVersionID` applies). The default composes the two
    /// single-fact reads for stores whose engine cannot join them — that
    /// composition is NOT one snapshot, so a concurrent write between the
    /// two reads can skew the pair. ``GRDBWikiStore`` overrides it with one
    /// snapshot-isolated read; consumers that publish the pair together
    /// (the daemon's `GetPage`) must use an implementation that does.
    func pageWithHeadVersion(id: PageID) async throws -> PageHeadSnapshot {
        PageHeadSnapshot(
            page: try await getPage(id: id),
            headVersionID: try await pageHeadVersionID(pageID: id))
    }
}
