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
    /// Epoch milliseconds of acceptance.
    public let createdAt: Int64
    /// Epoch milliseconds of the last state mirror.
    public var updatedAt: Int64

    public init(
        id: JobID,
        wikiID: WikiID,
        state: JobState,
        intent: JobIntent?,
        createdAt: Int64,
        updatedAt: Int64
    ) {
        self.id = id
        self.wikiID = wikiID
        self.state = state
        self.intent = intent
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
    /// Epoch milliseconds of acceptance.
    public let createdAt: Int64

    public init(
        callerID: CallerID,
        wikiID: WikiID,
        submissionID: SubmissionID,
        jobID: JobID,
        createdAt: Int64
    ) {
        self.callerID = callerID
        self.wikiID = wikiID
        self.submissionID = submissionID
        self.jobID = jobID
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
