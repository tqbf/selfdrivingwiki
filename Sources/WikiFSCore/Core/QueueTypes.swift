import Foundation

// MARK: - Queue kinds

/// Compile-time-checked keys for `QueueItemPayload.stageRouting` — the dict
/// that threads stage-specific overrides (e.g. re-extraction backend choice)
/// from the UI to the queue workers. Using the enum's `rawValue` instead of a
/// bare string literal prevents typos that silently produce `nil` lookups.
public enum StageRoutingKey: String, Sendable {
    /// Backend override for re-extraction (value is an `ExtractionBackend.rawValue`).
    case backend
    /// Backend override for an HTML format-route conversion (value is an
    /// `HtmlExtractionBackend.rawValue`) — the "Re-extract with" menu's HTML
    /// branch. Distinct from `backend` because the two backend enums are
    /// separate namespaces; an explicit key keeps a future rawValue collision
    /// from silently misrouting.
    case htmlBackend
}

/// The persistent processing queues. Each `QueueItem` belongs to exactly
/// one queue, and each queue has its own independent run state (running /
/// paused) and ordering-key sequence.
public enum QueueKind: String, Hashable, Codable, Sendable {
    /// Extraction (source → extracted markdown). Covers PDF/document
    /// extraction AND transcript fetching (YouTube captions, podcast feeds) —
    /// transcript sources resolve to a `.transcript(TranscriptExtractionResolution)`
    /// in the tagged `ExtractionResolution` instead of bytes-based extraction.
    case extraction
    /// Legacy persisted raw value for transcript jobs from before
    /// transcription merged into `.extraction`. Kept so older `queue.sqlite`
    /// rows still decode in every linked target; runtime code should
    /// canonicalize it back to `.extraction`.
    case transcription
    /// Content ingestion (extracted markdown → wiki pages). Also covers
    /// lint operations — a `.ingestion` item with `lintPageIDs` in its
    /// payload runs lint instead of ingestion.
    case ingestion

    /// Canonical live queue kind used by current runtime code.
    public var canonical: QueueKind {
        self == .transcription ? .extraction : self
    }
}

// MARK: - Item lifecycle states

/// The lifecycle state of a single `QueueItem`. State transitions are guarded
/// by `QueueStore` — only valid transitions are allowed; all others throw
/// `QueueStoreError.invalidStateTransition`.
public enum QueueItemState: String, Codable, Sendable {
    /// Waiting to be picked up by a worker. Terminal: no.
    case queued
    /// A worker has claimed the item and is actively processing it. Terminal: no.
    case running
    /// Processing finished successfully. Terminal: yes.
    case completed
    /// Processing failed (error recorded). Terminal: yes (but retriable via
    /// `retryItem`).
    case failed
    /// Cancelled by the user / engine. Terminal: yes.
    case cancelled
}

// MARK: - Queue run state

/// Whether a whole queue (extraction or ingestion) is running or paused.
/// Persisted in `queue_state`; the engine reads this at launch to honour
/// a user-initiated pause across app restarts.
public enum QueueRunState: String, Codable, Sendable {
    /// Namespaced rawValue (`"queue-running"`) so it cannot collide with
    /// `QueueItemState.running` (`"running"`) — issue #508.
    case running = "queue-running"
    case paused
}

/// Immutable identity for one claimed queue-item attempt. A queue retry creates
/// a new attempt, so callbacks from an earlier worker cannot target current
/// transcript rows by item ID alone.
public struct QueueAttemptID: Hashable, Codable, Sendable {
    public let itemID: QueueItem.ID
    public let attempt: Int

    public init(itemID: QueueItem.ID, attempt: Int) {
        self.itemID = itemID
        self.attempt = attempt
    }

    /// Stable transcript turn namespace for this immutable queue attempt.
    /// Keep the compatibility encoding here so callers never interpolate it.
    public var chatTurnID: ChatTurnID {
        ChatTurnID(rawValue: "queue:\(itemID.rawValue):attempt:\(attempt)")
    }
}

// MARK: - Payload

/// The work description for a queue item — what the worker should process.
/// Encoded as JSON text in the `payload` column of `queue_items`.
public struct QueueItemPayload: Codable, Sendable {
    /// The source IDs this item operates on. For extraction, the sources to
    /// extract; for ingestion, the extracted-markdown sources to ingest.
    public var sourceIDs: [SourceID]

    /// Ingest-stage → provider ID routing (Phase 5 refinement). `nil` means
    /// the engine uses its default provider selection.
    public var stageRouting: [String: String]?

    /// The linked `QueueItem.ID` when one item chains into another (e.g. PDF
    /// extraction completes → enqueues an ingestion item referencing this ID).
    /// `nil` for standalone items.
    public var chainedItemID: QueueItemID?

    /// For `.ingestion` queue items: when non-nil, this item is a lint
    /// operation (not a regular ingestion). An empty array means whole-wiki
    /// lint; a non-empty array means page-level lint for those pages.
    /// `nil` means normal ingestion. Ignored for extraction items.
    public var lintPageIDs: [PageID]?

    /// Display names captured at enqueue time for the payload's targets,
    /// keyed by the target ID's raw string. Lint payloads record page titles
    /// (parallel to `lintPageIDs`); ingestion payloads record source
    /// effective names (parallel to `sourceIDs`). The names let the queue
    /// workspace keep human-readable target rows after the job's wiki window
    /// closes (closed-wiki name resolution): the live session index is the
    /// first choice, this record the fallback, and the deletion fallback
    /// text only when neither resolves.
    ///
    /// Purely additive + optional: payloads persisted before this field
    /// decode unchanged (`nil`), and decoders without the field ignore it.
    /// Keys are raw ID strings because the field crosses the persistence
    /// boundary, where raw strings are the compatibility contract; use the
    /// `recorded*Name` accessors to restore the typed namespace.
    public var recordedNames: [String: String]?

    /// ACP session ID for crash-resume. Set after session start, cleared on completion.
    public var acpSessionId: AcpSessionID?

    /// The transcription engine a `.extraction` item must run. `nil` (the
    /// decoded default for payloads persisted before this field) means the
    /// caption route — the cheap, registration-claimed path that may also
    /// run automatically at import. `.onDeviceSpeech` selects the
    /// audio-acquire + on-device speech pipeline, which downloads media and
    /// burns minutes of compute: it is enqueued ONLY by an explicit user
    /// action and has no import path.
    public var transcriptionIntent: TranscriptionIntent?

    /// The workload intent a `.extraction` item carries. `nil` (the decoded
    /// default for payloads persisted before this field) is the ordinary
    /// manual conversion. `.importConversion` marks the import auto-extract
    /// enqueue: the HTML arm nominates the new version active when a head
    /// already exists (issue #1380 — the route selection, not the snapshot
    /// sidecar, is the readable text). `.refreshSource` selects the daemon
    /// refresh arm (re-fetch the recorded URL, append a content version).
    public var workloadIntent: WorkloadIntent?

    public init(
        sourceIDs: [SourceID],
        stageRouting: [String: String]? = nil,
        chainedItemID: QueueItemID? = nil,
        lintPageIDs: [PageID]? = nil,
        acpSessionId: AcpSessionID? = nil,
        recordedNames: [String: String]? = nil,
        transcriptionIntent: TranscriptionIntent? = nil,
        workloadIntent: WorkloadIntent? = nil
    ) {
        self.sourceIDs = sourceIDs
        self.stageRouting = stageRouting
        self.chainedItemID = chainedItemID
        self.lintPageIDs = lintPageIDs
        self.acpSessionId = acpSessionId
        self.recordedNames = recordedNames
        self.transcriptionIntent = transcriptionIntent
        self.workloadIntent = workloadIntent
    }

    /// The workload an extraction item must run. Pure value type; the raw
    /// values are the persistence contract. Purely additive + optional:
    /// payloads persisted before this field decode unchanged (`nil`).
    public enum WorkloadIntent: String, Codable, Sendable {
        /// Import-time auto-extraction (the durable format-job path's
        /// import arm). Only enqueued by the client-side registration gate.
        case importConversion = "import-conversion"
        /// Daemon-side URL re-acquisition for one source (the refresh arm).
        case refreshSource = "refresh-source"
    }

    /// The transcription engine an extraction item must run. Pure value
    /// type; the raw values are the persistence contract.
    public enum TranscriptionIntent: String, Codable, Sendable {
        /// The caption routes (podcast, Apple Podcasts, YouTube). Default
        /// for intent-less payloads.
        case captions
        /// On-device speech transcription of the source's audio — explicit
        /// user action only.
        case onDeviceSpeech = "on-device-speech"
    }

    /// The enqueue-time recorded title for `pageID` (lint payloads), or
    /// `nil`. An empty recorded string counts as unrecorded — it can never
    /// resolve to a display name.
    public func recordedPageTitle(for pageID: PageID) -> String? {
        recordedName(forRawID: pageID.rawValue)
    }

    /// The enqueue-time recorded name for `sourceID` (ingestion payloads),
    /// or `nil`. An empty recorded string counts as unrecorded.
    public func recordedSourceName(for sourceID: SourceID) -> String? {
        recordedName(forRawID: sourceID.rawValue)
    }

    private func recordedName(forRawID rawID: String) -> String? {
        guard let name = recordedNames?[rawID], !name.isEmpty else { return nil }
        return name
    }
}

// MARK: - Queue item

/// A single unit of work in the persistent queue. Durable across app restarts;
/// state transitions are written through immediately by `QueueStore`.
///
/// `Identifiable` + `Sendable` so it can cross actor boundaries (the
/// `QueueEngine` actor in Phase 2) and drive SwiftUI lists in later phases.
public struct QueueItem: Codable, Sendable, Identifiable {
    /// ULID-based string identifier (see ``ULID``).
    public typealias ID = QueueItemID

    public let id: ID
    public let queue: QueueKind
    public let wikiID: WikiID
    public let payload: QueueItemPayload
    public var state: QueueItemState
    /// Monotonically increasing within a queue kind, spaced by 1000. Determines
    /// processing order; lower keys are picked up first.
    public var orderingKey: Int64
    public var providerID: ProviderID?
    /// Number of times this item has been retried (incremented by `retryItem`).
    public var attempt: Int
    public var error: String?
    /// Epoch milliseconds when the item was enqueued.
    public var createdAt: Int64
    /// Epoch milliseconds when processing started (set by `markRunning`).
    public var startedAt: Int64?
    /// Epoch milliseconds when processing finished (set by terminal transitions).
    public var finishedAt: Int64?
    /// Durable admission status: why a queued item is not yet dispatched
    /// (e.g. `no-extractor-route` — no provider route resolved for it).
    /// `nil` means no admission blocker is recorded. Cleared by lane resume
    /// and retry. Additive + optional: rows and wire payloads from before
    /// this field decode with `nil` (XPC payload compatibility).
    public var admissionReason: String?
    /// Epoch milliseconds of the last admission check that recorded
    /// `admissionReason`. `nil` together with a `nil` reason.
    public var admissionCheckedAt: Int64?
    /// The job this item is execution detail under (single-application-api
    /// Phase 1, decision D7). Set for every import enqueue — both live queue
    /// kinds are import work; `nil` for a future non-import kind and for
    /// rows persisted before the ledger migration. Additive + optional:
    /// rows and wire payloads from before this field decode with `nil`
    /// (XPC payload compatibility).
    public var jobID: JobID?

    public init(
        id: ID,
        queue: QueueKind,
        wikiID: WikiID,
        payload: QueueItemPayload,
        state: QueueItemState,
        orderingKey: Int64,
        providerID: ProviderID? = nil,
        attempt: Int,
        error: String? = nil,
        createdAt: Int64,
        startedAt: Int64? = nil,
        finishedAt: Int64? = nil,
        admissionReason: String? = nil,
        admissionCheckedAt: Int64? = nil,
        jobID: JobID? = nil
    ) {
        self.id = id
        self.queue = queue
        self.wikiID = wikiID
        self.payload = payload
        self.state = state
        self.orderingKey = orderingKey
        self.providerID = providerID
        self.attempt = attempt
        self.error = error
        self.createdAt = createdAt
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.admissionReason = admissionReason
        self.admissionCheckedAt = admissionCheckedAt
        self.jobID = jobID
    }
}

// MARK: - QueueAdmissionReason

/// Named durable admission reasons stored on queued items (queue hardening
/// Phase 5). The raw strings are the persisted + surfaced contract
/// (`wikictl job` prints them; the Activity window matches them for the
/// "Waiting for route" chip) — never rename a value, only add.
public enum QueueAdmissionReason: Sendable {
    /// `QueueWorkerFactory.providerID(for:)` returned nil: no extractor route
    /// resolved for the item. Re-checked on lane resume and retry.
    public static let noExtractorRoute = "no-extractor-route"

    /// Human-facing progress-trail line for ``noExtractorRoute``.
    public static let noExtractorRouteProgressLine =
        "Waiting for route — no extractor route"
}

// MARK: - Enqueue request

/// The caller-facing request to enqueue a new item. The store assigns the `id`,
/// `orderingKey`, `state`, `attempt`, and timestamps; the caller only specifies
/// what to do and for which wiki.
public struct QueueItemRequest: Codable, Sendable {
    public var queue: QueueKind
    public var wikiID: WikiID
    public var payload: QueueItemPayload
    /// Optional typed dedupe key (fetcher follow-on format jobs). Absent
    /// for plain enqueues; present, the store insert is idempotent — a
    /// repeat insert returns the SAME item (any state). Rides the XPC
    /// payload as an additive optional field, so app and daemon requests
    /// carry the key without a protocol change.
    public var dedupeKey: QueueItemDedupeKey?
    /// The failed job this enqueue's new job row is created for
    /// (`RetryJob` → a NEW job with `retry_of`; nil for direct submissions).
    /// Ledger-only: it never rides the wire payload.
    public var retryOfJobID: JobID?

    public init(
        queue: QueueKind,
        wikiID: WikiID,
        payload: QueueItemPayload,
        dedupeKey: QueueItemDedupeKey? = nil,
        retryOfJobID: JobID? = nil
    ) {
        self.queue = queue
        self.wikiID = wikiID
        self.payload = payload
        self.dedupeKey = dedupeKey
        self.retryOfJobID = retryOfJobID
    }
}
