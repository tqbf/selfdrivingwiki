import Foundation

// MARK: - Job identifiers

/// Stable identifier for one `JobRecord` — the durable ledger row for one
/// accepted submission's import work (plans/single-application-api.md,
/// decision D7). A queue item is execution detail under a `JobID`.
///
/// Typing it (rather than a bare `String`) means a typo cannot silently cross
/// wire a job id against every other id namespace the daemon carries (queue
/// item ids, page ids, wiki ids). Mirrors the `QueueItemID` template.
public struct JobID: Hashable, Codable, RawRepresentable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }
}

extension JobID: Identifiable {
    public var id: String { rawValue }
}

/// The caller half of a submission's idempotency key — the principal that
/// submitted the job, as the transport boundary resolved it.
public struct CallerID: Hashable, Codable, RawRepresentable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }
}

/// The client-generated half of a submission's idempotency key. The same
/// `(caller, wiki, submission)` key with the same recorded command returns
/// the same job; the key is the durable form of `wiki.api.v1`'s
/// `SubmissionId`.
public struct SubmissionID: Hashable, Codable, RawRepresentable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }
}

// MARK: - Job lifecycle

/// The lifecycle state of a job in the ledger. The raw values are the
/// `JobState` names of `wiki.api.v1`
/// (`Protocol/wiki-api/proto/wiki/api/v1/job.proto`), because the ledger's
/// `state` column is the durable record the wire `Job.state` is built from.
///
/// Phase 1 mirrors `QueueItemState` transitions onto jobs
/// (``init(_:)``); the queue item lifecycle never reaches `cancelling`,
/// `awaitingInput`, or `needsReview` — those arrive with Phase 2's job
/// operations, which own them from the job side.
public enum JobState: String, Codable, Sendable, CaseIterable {
    /// Waiting to run. Terminal: no.
    case queued = "QUEUED"
    /// Work is in progress. Terminal: no.
    case running = "RUNNING"
    /// A cancellation was recorded against a running job; no publication is
    /// attempted from here. Phase 2.
    case cancelling = "CANCELLING"
    /// A merge conflict blocks publication; the job continues after a
    /// resolution decision. Phase 2.
    case awaitingInput = "AWAITING_INPUT"
    /// The server cannot prove what an interrupted step did. Phase 2.
    case needsReview = "NEEDS_REVIEW"
    /// Finished successfully. Terminal.
    case succeeded = "SUCCEEDED"
    /// Finished with a recorded failure (retriable via the queue today;
    /// proper `RetryJob` semantics arrive in Phase 2). Terminal.
    case failed = "FAILED"
    /// Cancelled by the user or the engine. Terminal.
    case cancelled = "CANCELLED"
}

extension JobState {
    /// The job state mirroring a `QueueItemState` (single-application-api
    /// Phase 1): the queue item drives execution, and the job row mirrors its
    /// lifecycle. The queue's terminal success state `completed` maps to the
    /// wire's terminal success name `SUCCEEDED`.
    public init(_ itemState: QueueItemState) {
        switch itemState {
        case .queued: self = .queued
        case .running: self = .running
        case .completed: self = .succeeded
        case .failed: self = .failed
        case .cancelled: self = .cancelled
        }
    }
}

extension JobState {
    /// The legal transitions of `wiki.api.v1` (contract § Transitions,
    /// job.proto header): the FROM state names the TO states it permits.
    /// Terminal states permit none.
    private static let legalTransitions: [JobState: Set<JobState>] = [
        .queued: [.running, .cancelled],
        .running: [.succeeded, .failed, .awaitingInput, .needsReview, .cancelling],
        .cancelling: [.cancelled, .succeeded, .needsReview],
        .awaitingInput: [.queued, .cancelled],
        .needsReview: [.cancelled],
        .succeeded: [],
        .failed: [],
        .cancelled: [],
    ]

    /// Whether moving from this state to `target` is a legal transition.
    /// The queue mirror (and every job-side write) consults this before it
    /// updates a job row, so a queue lifecycle that cannot represent the
    /// job-owned states (`awaitingInput`, `needsReview`, `cancelling`)
    /// cannot overwrite them with a downgrade the contract forbids.
    public func canTransition(to target: JobState) -> Bool {
        Self.legalTransitions[self]?.contains(target) ?? false
    }

    /// Terminal states never reopen (contract § Transitions).
    public var isTerminal: Bool {
        self == .succeeded || self == .failed || self == .cancelled
    }
}

/// One appended row of the per-job change log (the `job_changes` table,
/// single-application-api Phase 2): every job state write appends one row in
/// the SAME store transaction as the state update, so the log cannot
/// disagree with the job. `detail` is present only on a publication commit
/// row, where it carries the committed targets as JSON (see
/// ``JobPublicationDetail``).
public struct JobChangeRecord: Hashable, Codable, Sendable {
    public let jobID: JobID
    public let sequence: Int
    public let state: JobState
    /// Epoch milliseconds of the transition.
    public let changedAt: Int64
    public let detail: String?

    public init(
        jobID: JobID, sequence: Int, state: JobState, changedAt: Int64, detail: String?
    ) {
        self.jobID = jobID
        self.sequence = sequence
        self.state = state
        self.changedAt = changedAt
        self.detail = detail
    }
}

/// One committed target of a publication, as recorded in a change row's
/// `detail` JSON and served by `ListJobChanges`. A `KeepCurrent`-resolved
/// target commits no version and is never recorded. `versionID` is nil when
/// this build cannot resolve the new head version id (absence is the
/// documented "not resolvable yet" signal, never a synthesized id).
public enum JobPublicationTarget: Hashable, Codable, Sendable {
    /// A page's committed version.
    case page(pageID: PageID, versionID: PageID?)
    /// The wiki index version the publication committed (a numbered
    /// `WikiIndexVersion`, read through ReadContent).
    case index(version: Int64)
}

/// The decoded `detail` JSON of a publication-commit change row.
public struct JobPublicationDetail: Hashable, Codable, Sendable {
    public let changes: [JobPublicationTarget]

    public init(changes: [JobPublicationTarget]) {
        self.changes = changes
    }
}

/// A notification of one committed job state write, delivered to an optional
/// observer AFTER the store transaction commits. The daemon's job event hub
/// consumes it to feed `WatchJobs` streams; the ledger itself never blocks
/// on a consumer.
public struct JobChangeNotification: Sendable {
    public let jobID: JobID
    public let wikiID: WikiID
    public let state: JobState
    /// Epoch milliseconds — the same stamp the wire `Job.revision` derives
    /// from, so a watch hint's revision matches the record it names.
    public let changedAt: Int64

    public init(jobID: JobID, wikiID: WikiID, state: JobState, changedAt: Int64) {
        self.jobID = jobID
        self.wikiID = wikiID
        self.state = state
        self.changedAt = changedAt
    }
}

/// One recorded merge conflict of one job (the `job_conflicts` table). The
/// conflict texts are copied into the row at recording time — the ledger
/// stays self-contained while the job is retained, even after the ingestion
/// workspace behind it is cleaned up — and the review token is recomputed
/// from them at every read and resolution, per the contract's recompute rule.
public struct JobConflictRecord: Hashable, Codable, Sendable {
    public enum Status: String, Codable, Sendable {
        /// Blocking publication; the job is `AWAITING_INPUT` for it.
        case unresolved
        /// A resolution committed for this instance.
        case resolved
        /// A newer conflict instance for the same target replaced it; the
        /// instance stays readable but no longer blocks.
        case superseded
    }

    public let jobID: JobID
    /// The page id, or the empty string for the wiki-index target.
    public let targetPageID: PageID?
    /// Per-target conflict generation: starts at 1, increases each time the
    /// target re-enters conflict after a republish. The token covers it, so
    /// a recurring conflict with identical text still gets a new token.
    public let generation: Int
    public let title: String?
    public let baseText: String?
    public let currentText: String?
    public let proposedText: String
    /// The opaque review token: SHA-256 over the canonical identity of the
    /// conflict (job, target, generation, and the three texts).
    public let revision: String
    public let status: Status
    /// The ingestion workspace whose publication raised this conflict — the
    /// resolve path applies its decision there.
    public let workspaceID: WorkspaceID?
    /// Epoch milliseconds of the last status change.
    public let updatedAt: Int64

    /// The wiki-index target's canonical form (the `target_page_id` NULL).
    public static let indexTargetPageID: PageID? = nil
}

/// The review token of one conflict instance (contract § Reading a
/// conflict): SHA-256 over the canonical identity covering everything the
/// user reviewed — job, target, the per-target conflict generation, and the
/// base/current/proposed texts. Recomputing it from the stored fields is the
/// resolve-time and read-time check; a mismatch is `REASON_CONFLICT_CHANGED`.
public enum JobConflictToken {
    /// The canonical token for the given conflict identity.
    public static func compute(
        jobID: JobID, targetPageID: PageID?, generation: Int,
        base: String?, current: String?, proposed: String
    ) -> String {
        let identity: [String?] = [
            jobID.rawValue,
            targetPageID?.rawValue,
            String(generation),
            base,
            current,
            proposed,
        ]
        let data: Data
        do {
            data = try JSONEncoder().encode(identity)
        } catch {
            // JSONEncoder over [String?] cannot fail in practice; a failure
            // would make every token collide with this fixed value, which is
            // detectable rather than silent.
            DebugLog.store("job conflict token encoding failed: \(error)")
            return "job-conflict-token-encoding-failed"
        }
        return portableSHA256(data).map { String(format: "%02x", $0) }.joined()
    }

    /// Recompute the token of a recorded conflict from its stored fields —
    /// the resolve-time check the contract requires before a decision
    /// commits.
    public static func recompute(for record: JobConflictRecord) -> String {
        compute(
            jobID: record.jobID, targetPageID: record.targetPageID,
            generation: record.generation, base: record.baseText,
            current: record.currentText, proposed: record.proposedText)
    }
}

/// The submission intent a job was accepted under — the `SubmitJobRequest`
/// intent arm names of `wiki.api.v1`. Both queue kinds are import work: an
/// extraction item converts a source, an ingestion item publishes the
/// converted markdown.
public enum JobIntent: String, Codable, Sendable, CaseIterable {
    /// `ConvertIntent` — source bytes → extracted markdown (queue
    /// `.extraction`).
    case convert
    /// `IngestIntent` — extracted markdown → wiki pages (queue
    /// `.ingestion`).
    case ingest
}

// MARK: - Ledger records

/// One accepted submission's durable ledger row (the `jobs` table). Phase 1
/// records what the queue can mirror today: identity, wiki, the mirrored
/// state, and the intent the enqueue maps to. The wire `Job`'s richer fields
/// (input digest, stages, outputs, conflicts) arrive with Phase 2's job
/// operations.
public struct JobRecord: Hashable, Codable, Sendable {
    public let id: JobID
    public let wikiID: WikiID
    public var state: JobState
    public let intent: JobIntent?
    /// The failed job this retry was created from (contract § Retry: a
    /// retry is a NEW job whose `retry_of.original_job_id` names it). nil
    /// for a direct submission.
    public let retryOf: JobID?
    /// Epoch milliseconds of acceptance.
    public let createdAt: Int64
    /// Epoch milliseconds of the last state mirror.
    public var updatedAt: Int64

    public init(
        id: JobID,
        wikiID: WikiID,
        state: JobState,
        intent: JobIntent?,
        retryOf: JobID? = nil,
        createdAt: Int64,
        updatedAt: Int64
    ) {
        self.id = id
        self.wikiID = wikiID
        self.state = state
        self.intent = intent
        self.retryOf = retryOf
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// The idempotency record of one submission acceptance, keyed by caller,
/// wiki, and submission id — the same key `wiki.api.v1`'s `SubmitJob` uses.
/// A replay under the same key returns this receipt's job instead of creating
/// a second one; receipts are kept for the wiki lifetime (contract §
/// Submissions).
public struct SubmissionReceipt: Hashable, Codable, Sendable {
    public let callerID: CallerID
    public let wikiID: WikiID
    public let submissionID: SubmissionID
    public let jobID: JobID
    /// Digest of the recorded command at acceptance (contract § Submissions:
    /// the command kind, the intent, the input identity, the options). A
    /// replay under the same key with a DIFFERENT digest fails
    /// `REASON_SUBMISSION_CONFLICT`; nil is a legacy Phase 1 receipt, whose
    /// replay still returns its job.
    public let commandDigest: String?
    /// Epoch milliseconds of acceptance.
    public let createdAt: Int64

    public init(
        callerID: CallerID,
        wikiID: WikiID,
        submissionID: SubmissionID,
        jobID: JobID,
        commandDigest: String? = nil,
        createdAt: Int64
    ) {
        self.callerID = callerID
        self.wikiID = wikiID
        self.submissionID = submissionID
        self.jobID = jobID
        self.commandDigest = commandDigest
        self.createdAt = createdAt
    }
}

/// One publication attempt record under a ``JobID`` (the `job_attempts`
/// table) — the ledger's durable form of the `QueueAttemptID(itemID, attempt)`
/// pairing. `outcome` records the attempt's settled status; the typed
/// workspace-status vocabulary arrives with Phase 2's publication records, so
/// Phase 1 stores it as an opaque recorded string.
public struct JobAttemptRecord: Hashable, Codable, Sendable {
    public let jobID: JobID
    public let attempt: Int
    /// The queue item executing this attempt, when the work runs through the
    /// queue.
    public let queueItemID: QueueItemID?
    public let startedAt: Int64?
    public let finishedAt: Int64?
    public let outcome: String?

    public init(
        jobID: JobID,
        attempt: Int,
        queueItemID: QueueItemID?,
        startedAt: Int64?,
        finishedAt: Int64?,
        outcome: String?
    ) {
        self.jobID = jobID
        self.attempt = attempt
        self.queueItemID = queueItemID
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.outcome = outcome
    }
}

/// One durable conflict-resolution decision (the `resolution_receipts`
/// table), keyed by job, target, and the reviewed revision token the caller
/// echoed — the durable form of `ResolveJobConflict`. `target` records the
/// conflict target (a page id or the wiki index) and `reviewedRevision` the
/// token from the conflict the caller reviewed; the typed `ConflictTarget`
/// vocabulary arrives with Phase 2's job operations, so Phase 1 records both
/// as strings.
public struct ResolutionReceipt: Hashable, Codable, Sendable {
    public let jobID: JobID
    public let target: String
    public let reviewedRevision: String
    /// Epoch milliseconds of the decision.
    public let resolvedAt: Int64

    public init(
        jobID: JobID,
        target: String,
        reviewedRevision: String,
        resolvedAt: Int64
    ) {
        self.jobID = jobID
        self.target = target
        self.reviewedRevision = reviewedRevision
        self.resolvedAt = resolvedAt
    }
}
