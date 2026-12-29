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
    /// submission receipt names this job, `retryOf` when RetryJob created it.
    public struct JobRecord: Sendable, Equatable {
        public let id: String
        public let wikiID: String
        public let submissionID: String?
        public let state: String
        public let intent: String?
        public let retryOf: String?
        /// The NEEDS_REVIEW persistent warning (the wire's
        /// `review_required.safe_summary`): set in NEEDS_REVIEW and kept on
        /// the CANCELLED job after a cancel from it. nil otherwise.
        public let reviewSummary: String?
        /// Served `permitted_actions` when the server's answer differs from
        /// the state's default (a FAILED job whose RETRY is no longer
        /// permitted serves none — contract § Permitted actions: "RETRY only
        /// when the server permits it"). nil = derive from the state.
        public let permittedActionsOverride: [WikiAPIJobAction]?
        public let createdAtMs: Int64
        public let updatedAtMs: Int64

        public init(
            id: String,
            wikiID: String,
            submissionID: String? = nil,
            state: String,
            intent: String?,
            retryOf: String? = nil,
            reviewSummary: String? = nil,
            permittedActionsOverride: [WikiAPIJobAction]? = nil,
            createdAtMs: Int64,
            updatedAtMs: Int64
        ) {
            self.id = id
            self.wikiID = wikiID
            self.submissionID = submissionID
            self.state = state
            self.intent = intent
            self.retryOf = retryOf
            self.reviewSummary = reviewSummary
            self.permittedActionsOverride = permittedActionsOverride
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

            /// Whether the arm names stored sources (the only arm
            /// `import_options.extra_sources` may ride).
            public var isSourceArm: Bool {
                if case .source = self { return true }
                return false
            }
        }

        /// One `SubmitJob` intent arm. Both arms are empty in v1; the arm
        /// choice is the recorded intent.
        public enum Intent: Sendable {
            case convert
            case ingest
        }

        /// The transcription engine an extraction item runs. Raw values are
        /// the `QueueItemPayload.TranscriptionIntent` persistence contract.
        public enum TranscriptionIntent: String, Sendable, Equatable {
            case captions
            case onDeviceSpeech = "on-device-speech"
        }

        /// The workload an extraction item runs. Raw values are the
        /// `QueueItemPayload.WorkloadIntent` persistence contract.
        public enum WorkloadIntent: String, Sendable, Equatable {
            case importConversion = "import-conversion"
            case refreshSource = "refresh-source"
        }

        /// The additive `SubmitJobRequest.import_options` (D8): the queue
        /// execution options the app's import surface sets beyond the input
        /// and intent arms. The adapter (`WikiApiJobOperations.submit`)
        /// folds them into the accepted job's queue payload; the provider
        /// validates that every option names an arm the request carries.
        public struct ImportOptions: Sendable, Equatable {
            /// One additional stored source of a multi-source ingest.
            public struct SourceRef: Sendable, Equatable {
                public let sourceID: String
                public let contentVersionID: String?

                public init(sourceID: String, contentVersionID: String?) {
                    self.sourceID = sourceID
                    self.contentVersionID = contentVersionID
                }
            }

            /// A lint selection. An empty `pageIDs` means whole-wiki lint.
            public struct LintSelection: Sendable, Equatable {
                public let pageIDs: [String]

                public init(pageIDs: [String]) {
                    self.pageIDs = pageIDs
                }
            }

            /// Additional stored sources, after the `source` input arm's.
            public let extraSources: [SourceRef]
            /// The lint selection; nil means normal ingestion.
            public let lint: LintSelection?
            /// Stage-specific provider routing overrides, keyed by routing
            /// key (`backend`, `htmlBackend`).
            public let stageRouting: [String: String]
            /// The transcription engine an extraction item runs; nil is the
            /// caption-route default.
            public let transcriptionIntent: TranscriptionIntent?
            /// The workload an extraction item runs; nil is the ordinary
            /// manual conversion.
            public let workloadIntent: WorkloadIntent?
            /// Enqueue-time display names keyed by target id raw value.
            public let recordedNames: [String: String]

            public init(
                extraSources: [SourceRef] = [],
                lint: LintSelection? = nil,
                stageRouting: [String: String] = [:],
                transcriptionIntent: TranscriptionIntent? = nil,
                workloadIntent: WorkloadIntent? = nil,
                recordedNames: [String: String] = [:]
            ) {
                self.extraSources = extraSources
                self.lint = lint
                self.stageRouting = stageRouting
                self.transcriptionIntent = transcriptionIntent
                self.workloadIntent = workloadIntent
                self.recordedNames = recordedNames
            }

            /// True when no field carries a value — an empty options
            /// message is accepted and behaves like an absent one.
            public var isEmpty: Bool {
                self == ImportOptions()
            }
        }

        public struct SubmitCommand: Sendable {
            public let caller: JobCaller
            public let wikiID: String
            public let submissionID: String
            /// The request's input arm. nil only for a lint selection
            /// submission, which processes pages, not sources.
            public let input: Input?
            public let intent: Intent
            /// The additive import options; nil means the request carried
            /// none.
            public let options: ImportOptions?

            public init(
                caller: JobCaller, wikiID: String, submissionID: String,
                input: Input?, intent: Intent, options: ImportOptions? = nil
            ) {
                self.caller = caller
                self.wikiID = wikiID
                self.submissionID = submissionID
                self.input = input
                self.intent = intent
                self.options = options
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

        /// One `ListJobChanges` page request (contract § Publication).
        public struct ChangesCommand: Sendable {
            public let caller: JobCaller
            public let wikiID: String
            public let jobID: String
            /// 0 means the server default; above the max the provider clamps.
            public let pageSize: UInt32
            public let cursor: String?

            public init(
                caller: JobCaller, wikiID: String, jobID: String,
                pageSize: UInt32, cursor: String?
            ) {
                self.caller = caller
                self.wikiID = wikiID
                self.jobID = jobID
                self.pageSize = pageSize
                self.cursor = cursor
            }
        }

        /// One committed publication target, in the seam's own vocabulary
        /// (the provider maps it onto the wire `JobChange`).
        public struct CommittedChange: Sendable, Equatable {
            /// The page id, or nil for the wiki-index target.
            public let pageID: String?
            /// The committed page version; nil for the index target.
            public let pageVersionID: String?
            /// The numbered wiki index version the publication committed.
            public let indexVersion: Int64?

            public init(pageID: String?, pageVersionID: String?, indexVersion: Int64?) {
                self.pageID = pageID
                self.pageVersionID = pageVersionID
                self.indexVersion = indexVersion
            }
        }

        /// The conflict target of a `ListJobConflicts` row, a
        /// `ResolveJobConflict` request, or a `ReadContent` conflict text.
        public enum ConflictTarget: Sendable, Equatable {
            case page(String)
            case index

            /// The ledger's canonical target form (nil page id = index).
            public var targetPageID: String? {
                switch self {
                case .page(let id): return id
                case .index: return nil
                }
            }
        }

        /// One unresolved conflict row, in the seam's own vocabulary. The
        /// `revision` is the opaque review token as the ledger computed it
        /// (hex); the three texts ride along for the provider's byte sizes
        /// and the `ReadContent` conflict-text seam.
        public struct ConflictRow: Sendable {
            public let target: ConflictTarget
            public let title: String?
            public let revisionHex: String
            public let baseText: String?
            public let currentText: String?
            public let proposedText: String

            public init(
                target: ConflictTarget, title: String?, revisionHex: String,
                baseText: String?, currentText: String?, proposedText: String
            ) {
                self.target = target
                self.title = title
                self.revisionHex = revisionHex
                self.baseText = baseText
                self.currentText = currentText
                self.proposedText = proposedText
            }
        }

        /// One `ListJobConflicts` page request.
        public struct ConflictsCommand: Sendable {
            public let caller: JobCaller
            public let wikiID: String
            public let jobID: String
            public let pageSize: UInt32
            public let cursor: String?

            public init(
                caller: JobCaller, wikiID: String, jobID: String,
                pageSize: UInt32, cursor: String?
            ) {
                self.caller = caller
                self.wikiID = wikiID
                self.jobID = jobID
                self.pageSize = pageSize
                self.cursor = cursor
            }
        }

        /// One `ResolveJobConflict` resolution arm after the provider's
        /// validation.
        public enum ResolutionArm: Sendable {
            case keepCurrent
            case acceptProposed
            case mergedBody(inline: Data)
            case mergedBodyUpload(uploadID: String, sha256: Data)
        }

        public struct ResolveCommand: Sendable {
            public let caller: JobCaller
            public let wikiID: String
            public let jobID: String
            public let target: ConflictTarget
            /// The token from the Conflict the client reviewed (raw bytes).
            public let revision: Data
            public let resolution: ResolutionArm

            public init(
                caller: JobCaller, wikiID: String, jobID: String,
                target: ConflictTarget, revision: Data, resolution: ResolutionArm
            ) {
                self.caller = caller
                self.wikiID = wikiID
                self.jobID = jobID
                self.target = target
                self.revision = revision
                self.resolution = resolution
            }
        }

        /// Which text of a conflict a `ReadContent` ConflictText reference
        /// names.
        public enum ConflictTextRole: String, Sendable {
            case base
            case current
            case proposed
        }

        public struct ConflictTextCommand: Sendable {
            public let caller: JobCaller
            public let wikiID: String
            public let jobID: String
            public let target: ConflictTarget
            public let role: ConflictTextRole
            /// The token embedded in the reference (raw bytes).
            public let revision: Data

            public init(
                caller: JobCaller, wikiID: String, jobID: String,
                target: ConflictTarget, role: ConflictTextRole, revision: Data
            ) {
                self.caller = caller
                self.wikiID = wikiID
                self.jobID = jobID
                self.target = target
                self.role = role
                self.revision = revision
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

        /// Retry a failed job: a NEW job whose `retry_of` names the failed
        /// one (contract § Retry), created only from a `FAILED` job.
        /// Idempotent by caller, wiki, and the retry's own submission id.
        public var retry:
            @Sendable (DaemonSessionStore.SessionContext, RetryCommand) async throws
                -> JobRecord

        /// One keyset page of a job's publication commits (contract §
        /// Publication): pages by PageId ascending, then the index.
        public var listChanges:
            @Sendable (DaemonSessionStore.SessionContext, ChangesCommand) async throws
                -> (changes: [CommittedChange], nextCursor: String?)

        /// One keyset page of a job's unresolved conflicts (contract §
        /// Conflict resolution): pages by PageId ascending, then the index.
        public var listConflicts:
            @Sendable (DaemonSessionStore.SessionContext, ConflictsCommand) async throws
                -> (conflicts: [ConflictRow], nextCursor: String?)

        /// One serialized resolution decision (contract § Resolving and §
        /// Flow and guarantees): recompute the token, apply the resolution
        /// through the workspace resolve path, record the receipt, and
        /// requeue/republish when the last conflict resolved.
        public var resolve:
            @Sendable (DaemonSessionStore.SessionContext, ResolveCommand) async throws
                -> JobRecord

        /// One conflict text for a `ReadContent` ConflictText reference:
        /// recompute the token, fail `REASON_CONFLICT_CHANGED` on a stale
        /// one, and return the stored text.
        public var conflictText:
            @Sendable (DaemonSessionStore.SessionContext, ConflictTextCommand) async throws
                -> ContentBytes

        /// The job event hub backing `WatchJobs` and the `job_watch`
        /// capability (contract § Events). nil = the mount does not serve
        /// the stream (the operation fails REASON_NOT_IMPLEMENTED and
        /// `features` stays empty).
        public var eventHub: WikiApiJobEventHub?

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
                -> JobRecord,
            listChanges: @escaping @Sendable (DaemonSessionStore.SessionContext, ChangesCommand) async throws
                -> (changes: [CommittedChange], nextCursor: String?),
            listConflicts: @escaping @Sendable (DaemonSessionStore.SessionContext, ConflictsCommand) async throws
                -> (conflicts: [ConflictRow], nextCursor: String?),
            resolve: @escaping @Sendable (DaemonSessionStore.SessionContext, ResolveCommand) async throws
                -> JobRecord,
            conflictText: @escaping @Sendable (DaemonSessionStore.SessionContext, ConflictTextCommand) async throws
                -> ContentBytes,
            eventHub: WikiApiJobEventHub? = nil
        ) {
            self.submit = submit
            self.find = find
            self.list = list
            self.get = get
            self.cancel = cancel
            self.retry = retry
            self.listChanges = listChanges
            self.listConflicts = listConflicts
            self.resolve = resolve
            self.conflictText = conflictText
            self.eventHub = eventHub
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
                retry: { _, _ in throw failure },
                listChanges: { _, _ in throw failure },
                listConflicts: { _, _ in throw failure },
                resolve: { _, _ in throw failure },
                conflictText: { _, _ in throw failure },
                eventHub: nil)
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
            if let retryOf = record.retryOf {
                $0.retryOf = .with { $0.originalJobID = .with { $0.value = retryOf } }
            }
            // The NEEDS_REVIEW persistent warning: set in NEEDS_REVIEW and
            // kept on the CANCELLED job after a cancel from it (contract §
            // Cancellation). The stage names the job's own work kind — the
            // step whose outcome could not be proven.
            if let reviewSummary = record.reviewSummary {
                $0.reviewRequired = .with {
                    // The ledger's intent raw value (no WikiFSCore import
                    // here): the conversion intent names the conversion
                    // stage, everything else the ingestion stage.
                    $0.stage = record.intent == "convert" ? .conversion : .ingestion
                    $0.safeSummary = reviewSummary
                }
            }
            $0.permittedActions = record.permittedActionsOverride
                ?? Self.permittedActions(for: state)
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
    /// actions). `FAILED` keeps `RETRY` (RetryJob creates a new job from it),
    /// `AWAITING_INPUT` carries `RESOLVE_CONFLICT` + `CANCEL` (both conflict
    /// operations and the one-transaction cancel are served), and
    /// `NEEDS_REVIEW` keeps `CANCEL`.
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
