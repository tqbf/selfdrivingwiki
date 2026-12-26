#if os(macOS)
import Foundation
import GRPCCore
import WikiAPIContract
import WikiAPIGRPC

// The job-operation seams of `wiki.api.v1` (contract § Submissions and § The
// job lifecycle). The provider never sees the ledger: the seams speak in the
// JobRecord shape below, and the mount maps them onto the Phase 1 job ledger
// (`QueueStore`) and the queue engine. The caller identity always arrives in
// the command — resolved by the transport boundary from the authenticated
// session (D9/D10), never read from a request message, which carries none.

extension WikiApiServiceProvider {

    /// The caller of one upload or job operation, as the transport boundary
    /// resolved it. `login` is the ledger's `CallerID` raw value; on the
    /// socket it is the local account that runs the daemon (D9).
    public struct JobCaller: Sendable, Equatable {
        public let login: String
        public let connectionID: String

        public init(login: String, connectionID: String) {
            self.login = login
            self.connectionID = connectionID
        }
    }

    /// One job as the ledger records it. `state` and `intent` carry the
    /// raw `JobState`/`JobIntent` values of the Phase 1 ledger; the provider
    /// maps them onto the wire enums. `submissionID` is present when a
    /// submission receipt names this job.
    public struct JobRecord: Sendable, Equatable {
        public let id: String
        public let wikiID: String
        public let submissionID: String?
        public let state: String
        public let intent: String?
        public let createdAtMs: Int64
        public let updatedAtMs: Int64

        public init(
            id: String,
            wikiID: String,
            submissionID: String? = nil,
            state: String,
            intent: String?,
            createdAtMs: Int64,
            updatedAtMs: Int64
        ) {
            self.id = id
            self.wikiID = wikiID
            self.submissionID = submissionID
            self.state = state
            self.intent = intent
            self.createdAtMs = createdAtMs
            self.updatedAtMs = updatedAtMs
        }
    }

    /// The process-specific job operations, in the seam style of ``Reads``:
    /// every closure receives the authenticated session context first.
    /// Throwing failures are typed `WikiApiFailure` (translated app–daemon
    /// failures would lose the job reasons), so the adapter throws the
    /// contract's reasons directly.
    public struct Jobs: Sendable {
        /// One `SubmitJob` input arm after the provider's validation.
        public enum Input: Sendable {
            /// Content in the request, at most `max_inline_bytes`.
            case inline(data: Data, displayName: String, mediaType: String)
            /// A sealed upload owned by this caller and wiki.
            case upload(uploadID: String, sha256: Data)
            /// A stored source content version, re-read instead of
            /// re-uploaded.
            case source(sourceID: String, contentVersionID: String?)
        }

        /// One `SubmitJob` intent arm. Both arms are empty in v1; the arm
        /// choice is the recorded intent.
        public enum Intent: Sendable {
            case convert
            case ingest
        }

        public struct SubmitCommand: Sendable {
            public let caller: JobCaller
            public let wikiID: String
            public let submissionID: String
            public let input: Input
            public let intent: Intent

            public init(
                caller: JobCaller, wikiID: String, submissionID: String,
                input: Input, intent: Intent
            ) {
                self.caller = caller
                self.wikiID = wikiID
                self.submissionID = submissionID
                self.input = input
                self.intent = intent
            }
        }

        public struct FindCommand: Sendable {
            public let caller: JobCaller
            public let wikiID: String
            public let submissionID: String

            public init(caller: JobCaller, wikiID: String, submissionID: String) {
                self.caller = caller
                self.wikiID = wikiID
                self.submissionID = submissionID
            }
        }

        public struct ListCommand: Sendable {
            /// The `JobState` raw names to include; empty means every state.
            public let states: [String]
            public let caller: JobCaller
            public let wikiID: String
            /// 0 means the server default; above the max the provider clamps.
            public let pageSize: UInt32
            public let cursor: String?

            public init(
                caller: JobCaller, wikiID: String,
                states: [String], pageSize: UInt32, cursor: String?
            ) {
                self.caller = caller
                self.wikiID = wikiID
                self.states = states
                self.pageSize = pageSize
                self.cursor = cursor
            }
        }

        public struct JobRefCommand: Sendable {
            public let caller: JobCaller
            public let wikiID: String
            public let jobID: String

            public init(caller: JobCaller, wikiID: String, jobID: String) {
                self.caller = caller
                self.wikiID = wikiID
                self.jobID = jobID
            }
        }

        public struct RetryCommand: Sendable {
            public let caller: JobCaller
            public let wikiID: String
            public let jobID: String
            /// The client-generated idempotency key of THIS retry.
            public let submissionID: String

            public init(
                caller: JobCaller, wikiID: String, jobID: String, submissionID: String
            ) {
                self.caller = caller
                self.wikiID = wikiID
                self.jobID = jobID
                self.submissionID = submissionID
            }
        }

        /// Accept one submission: idempotent on (caller, wiki,
        /// submission id). The first call creates the job and enqueues the
        /// import queue item linked by its `JobId`; a repeat under the same
        /// key returns the original job and writes no second receipt.
        public var submit:
            @Sendable (DaemonSessionStore.SessionContext, SubmitCommand) async throws
                -> JobRecord

        /// The job of one submission, or nil when this caller has no
        /// submission under that id (never an error — FindSubmission is a
        /// read-only lookup that a client may call freely after a lost
        /// reply).
        public var find:
            @Sendable (DaemonSessionStore.SessionContext, FindCommand) async throws
                -> JobRecord?

        /// One keyset page of a wiki's jobs, acceptance newest first.
        public var list:
            @Sendable (DaemonSessionStore.SessionContext, ListCommand) async throws
                -> (jobs: [JobRecord], nextCursor: String?)

        /// One job. Unknown or foreign jobs fail `REASON_JOB_NOT_FOUND`.
        public var get:
            @Sendable (DaemonSessionStore.SessionContext, JobRefCommand) async throws
                -> JobRecord

        /// Record a cancellation. Idempotent: a cancel on a finished job
        /// returns that finished job and is not an error.
        public var cancel:
            @Sendable (DaemonSessionStore.SessionContext, JobRefCommand) async throws
                -> JobRecord

        /// Retry a failed job. This build maps onto the queue item's retry
        /// seam: the SAME job returns to `QUEUED` (the queue mirrors it),
        /// not a new `retry_of` job — proper new-job retry semantics arrive
        /// with the publication slice. States the queue does not allow fail
        /// `REASON_ACTION_NOT_PERMITTED`.
        public var retry:
            @Sendable (DaemonSessionStore.SessionContext, RetryCommand) async throws
                -> JobRecord

        public init(
            submit: @escaping @Sendable (DaemonSessionStore.SessionContext, SubmitCommand) async throws
                -> JobRecord,
            find: @escaping @Sendable (DaemonSessionStore.SessionContext, FindCommand) async throws
                -> JobRecord?,
            list: @escaping @Sendable (DaemonSessionStore.SessionContext, ListCommand) async throws
                -> (jobs: [JobRecord], nextCursor: String?),
            get: @escaping @Sendable (DaemonSessionStore.SessionContext, JobRefCommand) async throws
                -> JobRecord,
            cancel: @escaping @Sendable (DaemonSessionStore.SessionContext, JobRefCommand) async throws
                -> JobRecord,
            retry: @escaping @Sendable (DaemonSessionStore.SessionContext, RetryCommand) async throws
                -> JobRecord
        ) {
            self.submit = submit
            self.find = find
            self.list = list
            self.get = get
            self.cancel = cancel
            self.retry = retry
        }

        /// The unwired default: the operation fails UNAVAILABLE so a mount
        /// that forgot its wiring fails honestly instead of lying.
        public static func unwired(_ operation: String) -> Jobs {
            let failure = WikiApiFailure(
                code: .unavailable, reason: .unavailable,
                message: "\(operation) is not wired", retryable: true)
            return Jobs(
                submit: { _, _ in throw failure },
                find: { _, _ in throw failure },
                list: { _, _ in throw failure },
                get: { _, _ in throw failure },
                cancel: { _, _ in throw failure },
                retry: { _, _ in throw failure })
        }
    }

    // MARK: - Wire mapping

    /// The ledger's `JobState` raw values ARE the wire enum names (Phase 1's
    /// design), so the mapping is this one table; an unknown name degrades
    /// to UNSPECIFIED, which the contract tells clients to treat as unknown.
    public static let jobStateByName: [String: WikiAPIJobState] = [
        "QUEUED": .queued,
        "RUNNING": .running,
        "CANCELLING": .cancelling,
        "AWAITING_INPUT": .awaitingInput,
        "NEEDS_REVIEW": .needsReview,
        "SUCCEEDED": .succeeded,
        "FAILED": .failed,
        "CANCELLED": .cancelled,
    ]

    /// The inverse of ``jobStateByName``: a concrete wire filter value names
    /// the ledger raw value it filters on.
    static let jobStateRawByWire: [WikiAPIJobState: String] = {
        Dictionary(uniqueKeysWithValues: jobStateByName.map { ($1, $0) })
    }()

    /// The wire `Job` for one ledger record. The ledger's Phase 1 shape
    /// carries identity, wiki, state, intent, and timestamps; the richer
    /// `Job` fields (input digest, stages, outputs, conflicts) stay unset
    /// until their recording slice lands — absence is the documented
    /// "not recorded yet" signal, never a synthesized value.
    static func wireJob(_ record: JobRecord) -> WikiAPIJob {
        let state = Self.jobStateByName[record.state] ?? .unspecified
        return .with {
            $0.jobID = .with { $0.value = record.id }
            $0.wikiID = .with { $0.value = record.wikiID }
            if let submissionID = record.submissionID {
                $0.submissionID = .with { $0.value = submissionID }
            }
            $0.acceptedAt = .init(date: Date(timeIntervalSince1970: 0)
                .addingTimeInterval(TimeInterval(record.createdAtMs) / 1000))
            if Self.isTerminal(state) {
                $0.finishedAt = .init(date: Date(timeIntervalSince1970: 0)
                    .addingTimeInterval(TimeInterval(record.updatedAtMs) / 1000))
            }
            // The revision rides the ledger's last-mirror millisecond stamp:
            // every mirrored change writes it, so it increases on every
            // change this build makes.
            $0.revision = UInt64(max(0, record.updatedAtMs))
            $0.state = state
            $0.permittedActions = Self.permittedActions(for: state)
        }
    }

    /// Terminal states set `finished_at` on entry (contract § Transitions).
    static func isTerminal(_ state: WikiAPIJobState) -> Bool {
        switch state {
        case .succeeded, .failed, .cancelled: return true
        default: return false
        }
    }

    /// The actions that can still change a job (contract § Permitted
    /// actions). `FAILED` keeps `RETRY` while the queue's retry seam
    /// accepts it; `AWAITING_INPUT` and `NEEDS_REVIEW` arrive with the
    /// publication slice, whose operations this build does not serve yet.
    public static func permittedActions(for state: WikiAPIJobState) -> [WikiAPIJobAction] {
        switch state {
        case .queued, .running, .needsReview: return [.cancel]
        case .cancelling: return []
        case .awaitingInput: return [.resolveConflict, .cancel]
        case .failed: return [.retry]
        case .succeeded, .cancelled, .unspecified, .UNRECOGNIZED: return []
        }
    }
}
#endif
