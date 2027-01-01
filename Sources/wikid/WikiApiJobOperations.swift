#if os(macOS)
import Foundation
import CryptoKit
import GRPCCore
import WikiAPIContract
import WikiCtlCore
import WikiDaemonContract
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiFSCore

// The QueueStore-backed implementation of the `wiki.api.v1` job operations
// on the daemon socket (plans/single-application-api.md Phase 2). The ledger
// is the source of truth: SubmitJob's idempotency key is the submission
// receipt, the queue item is created through the Phase 1 enqueue path (which
// creates the `QUEUED` job row and links `queue_items.job_id` in one store
// call), and Cancel/Retry drive the queue engine seams so the job state
// stays mirrored onto the item's live state.
//
// The engine paths sit behind ``WikiApiJobEngine`` so the adapter is
// testable without a live daemon: production wires them to the same
// app–daemon handler closures EnqueueItem/CancelItem/RetryItem run; tests
// simulate them against the same QueueStore.

/// The queue-engine paths the job operations drive, in the adapter's own
/// narrow vocabulary.
public struct WikiApiJobEngine: Sendable {
    /// Enqueue one import item; returns the item id the ledger linked its
    /// job to. The dedupe key makes a repeat insert converge on the SAME
    /// item (any state) — SubmitJob's crash-safety under a lost reply.
    public var enqueue:
        @Sendable (WikiApiServiceProvider.JobCaller, QueueItemRequest, QueueItemDedupeKey)
            async throws -> QueueItemID

    /// Cancel a queued or running item through the engine (the job mirrors
    /// to `CANCELLED` in the same write).
    public var cancel:
        @Sendable (WikiApiServiceProvider.JobCaller, QueueItemID) async throws -> Void

    /// Retry a failed or cancelled item through the engine (the job mirrors
    /// back to `QUEUED`).
    public var retry:
        @Sendable (WikiApiServiceProvider.JobCaller, QueueItemID) async throws -> Void

    /// Stage complete bytes through the session-scoped payload flow and
    /// create the source; returns the new source id. An inline or upload
    /// submission must become a stored source before the import queue can
    /// convert it — queue items reference stored sources.
    public struct CreateSourceCommand: Sendable {
        public let wikiID: String
        public let bytes: Data
        public let displayName: String
        public let mediaType: String

        public init(wikiID: String, bytes: Data, displayName: String, mediaType: String) {
            self.wikiID = wikiID
            self.bytes = bytes
            self.displayName = displayName
            self.mediaType = mediaType
        }
    }

    public var createSource:
        @Sendable (WikiApiServiceProvider.JobCaller, CreateSourceCommand) async throws
            -> SourceID

    /// Resolve one workspace conflict by writing the resolved body through
    /// the SAME code path `wikictl workspace resolve` uses
    /// (`GRDBWikiStore.workspaceResolveConflict`, which rechecks main's
    /// currency inside its own write). A resolution changes only the
    /// proposal set; main changes at the merge. `pageID` nil = the
    /// wiki-index target.
    public var resolveWorkspaceConflict:
        @Sendable (WikiApiServiceProvider.JobCaller, String, WorkspaceID, PageID?, String)
            async throws -> Void

    /// Withdraw one conflict target (the contract's KeepCurrent resolution):
    /// the proposal is dropped so the republish never touches that target —
    /// it commits no version and is absent from the publication.
    public var withdrawConflict:
        @Sendable (WikiApiServiceProvider.JobCaller, String, WorkspaceID, PageID?)
            async throws -> Void

    /// Re-merge a conflicted workspace after its resolutions — the contract's
    /// republish without a new agent run. Returns the merge's own commit
    /// record (``GRDBWikiStore.WorkspaceMergeOutcome``): the committed page
    /// versions and the committed index version, captured inside the merge
    /// transaction — never a later head read.
    public var retryMerge:
        @Sendable (WikiApiServiceProvider.JobCaller, String, WorkspaceID) async throws
            -> WorkspaceMergeOutcome

    /// Whether a page conflict's recorded main identity still matches main's
    /// current state — the wire's stale-review precheck (contract §
    /// Outcomes: a token mismatch "caused by an edit on main" between the
    /// client's review and the commit is `REASON_CONFLICT_CHANGED`). The
    /// resolve flow runs it BEFORE any resolution body is read or consumed,
    /// so a refused resolution commits nothing and consumes no upload.
    /// Optional: fixture engines whose scenarios never resolve against a
    /// moved main may leave it unwired; the flow then skips the precheck.
    public var conflictReviewIsCurrent:
        (@Sendable (WikiApiServiceProvider.JobCaller, String, WorkspaceID, PageID)
            async throws -> Bool?)?

    /// Whether the index conflict's recorded main index version still equals
    /// main's current `wiki_index.version` (fail closed: only NULL equals
    /// NULL) — the stale-review precheck for the wiki-index target. The
    /// resolve flow runs it BEFORE any resolution body is read or consumed.
    /// Optional for the same reason as `conflictReviewIsCurrent`.
    public var indexConflictReviewIsCurrent:
        (@Sendable (WikiApiServiceProvider.JobCaller, String, WorkspaceID)
            async throws -> Bool?)?

    public init(
        enqueue: @escaping @Sendable (WikiApiServiceProvider.JobCaller, QueueItemRequest,
                                      QueueItemDedupeKey) async throws -> QueueItemID,
        cancel: @escaping @Sendable (WikiApiServiceProvider.JobCaller, QueueItemID) async throws -> Void,
        retry: @escaping @Sendable (WikiApiServiceProvider.JobCaller, QueueItemID) async throws -> Void,
        createSource: @escaping @Sendable (WikiApiServiceProvider.JobCaller, CreateSourceCommand)
            async throws -> SourceID,
        resolveWorkspaceConflict: @escaping @Sendable (WikiApiServiceProvider.JobCaller, String, WorkspaceID, PageID?, String)
            async throws -> Void = { _, _, _, _, _ in
                throw WikiApiFailure(
                    code: .unavailable, reason: .unavailable,
                    message: "resolveWorkspaceConflict is not wired", retryable: true)
            },
        withdrawConflict: @escaping @Sendable (WikiApiServiceProvider.JobCaller, String, WorkspaceID, PageID?)
            async throws -> Void = { _, _, _, _ in
                throw WikiApiFailure(
                    code: .unavailable, reason: .unavailable,
                    message: "withdrawConflict is not wired", retryable: true)
            },
        retryMerge: @escaping @Sendable (WikiApiServiceProvider.JobCaller, String, WorkspaceID)
            async throws -> WorkspaceMergeOutcome = { _, _, _ in
                throw WikiApiFailure(
                    code: .unavailable, reason: .unavailable,
                    message: "retryMerge is not wired", retryable: true)
            },
        conflictReviewIsCurrent: (@Sendable (WikiApiServiceProvider.JobCaller, String, WorkspaceID, PageID)
            async throws -> Bool?)? = nil,
        indexConflictReviewIsCurrent: (@Sendable (WikiApiServiceProvider.JobCaller, String, WorkspaceID)
            async throws -> Bool?)? = nil
    ) {
        self.enqueue = enqueue
        self.cancel = cancel
        self.retry = retry
        self.createSource = createSource
        self.resolveWorkspaceConflict = resolveWorkspaceConflict
        self.withdrawConflict = withdrawConflict
        self.retryMerge = retryMerge
        self.conflictReviewIsCurrent = conflictReviewIsCurrent
        self.indexConflictReviewIsCurrent = indexConflictReviewIsCurrent
    }
}

/// The admitted caller's app–daemon handler vocabulary (P5 boundary). The
/// app–daemon Handlers closures the wiki.api.v1 job stack drives keep taking
/// `DaemonSessionStore.SessionContext` — the app–daemon service does not
/// change — and their daemon-side bodies read ONLY the connection identifier
/// (the scope every store dispatch and payload-staging operation keys on).
/// The conversion carries the admitted caller's connection identifier
/// through, so staging cleanup keys on the same identifier it did before the
/// migration. The credential field is absent: the wiki.api.v1 path carries
/// no bearer credential, and nothing invoked below this boundary reads the
/// field (stream registration — the one credentialHex consumer — is an
/// app–daemon-service-only path).
extension WikiApiServiceProvider.JobCaller {

    /// The `SessionContext` the app–daemon handler closures take for this
    /// caller: the caller's real connection identifier, no credential.
    var daemonScopeContext: DaemonSessionStore.SessionContext {
        DaemonSessionStore.SessionContext(credentialHex: "", connectionID: connectionID)
    }
}

public enum WikiApiJobOperations {

    /// The deterministic dedupe key of a submission enqueue. The raw value
    /// is a persistence contract value — namespaced, never renamed. The
    /// key type rejects values with NULs or newlines, so an identity that
    /// cannot form a key fails the submission instead of silently losing
    /// idempotency. `kind` namespaces SubmitJob vs RetryJob keys.
    static func submissionDedupeKey(
        kind: String, caller: WikiApiServiceProvider.JobCaller, wikiID: String,
        submissionID: String
    ) throws -> QueueItemDedupeKey {
        guard let key = QueueItemDedupeKey(rawValue:
            "wiki-api-\(kind)/\(caller.login)/\(wikiID)/\(submissionID)") else {
            throw WikiApiFailure.invalidRequest(
                "The submission identity cannot form a dedupe key")
        }
        return key
    }

    /// The digest of a submission's RECORDED COMMAND (contract §
    /// Submissions): the command kind, the intent, and the input identity —
    /// the SHA-256 of the content bytes for inline and upload arms (the same
    /// identity inline and by upload), the source id + content version for a
    /// stored source, the lint selection for a lint submission. Additive
    /// import options that change what the job executes (extra sources, the
    /// lint selection) fold into the identity, so a replay under the same
    /// key with a DIFFERENT command fails `REASON_SUBMISSION_CONFLICT`
    /// instead of silently returning the original job.
    static func submissionCommandDigest(
        kind: String, intent: WikiApiServiceProvider.Jobs.Intent,
        input: WikiApiServiceProvider.Jobs.Input?,
        options: WikiApiServiceProvider.Jobs.ImportOptions?
    ) throws -> String {
        var identity: String
        switch input {
        case .inline(let data, _, _):
            identity = "sha256:" + Self.hexString(SHA256.hash(data: data))
        case .upload(_, let sha256):
            identity = "sha256:" + sha256.map { String(format: "%02x", $0) }.joined()
        case .source(let sourceID, let contentVersionID):
            identity = "source:\(sourceID)@\(contentVersionID ?? "head")"
        case nil:
            // A lint selection submission: the selection IS the input.
            let pages = (options?.lint?.pageIDs ?? []).sorted().joined(separator: ",")
            identity = "lint:\(pages.isEmpty ? "wiki" : pages)"
        }
        if let extra = options?.extraSources, !extra.isEmpty {
            let refs = extra.map { ref in
                "\(ref.sourceID)@\(ref.contentVersionID ?? "head")"
            }.sorted().joined(separator: ",")
            identity += "+sources:\(refs)"
        }
        let intentName = intent == .convert ? "convert" : "ingest"
        let command = "\(kind)|\(intentName)|\(identity)"
        return Self.hexString(SHA256.hash(data: Data(command.utf8)))
    }

    /// The digest of a resolution arm — the same-command replay check for
    /// `ResolveJobConflict`: identical arm (and, for a merged body, identical
    /// body bytes or declared digest) = identical digest. A different choice
    /// or body under the same revision is `REASON_INVALID_REQUEST`. The
    /// digest never reads staged upload bytes, so a replay answers even after
    /// its upload was consumed or expired.
    static func resolutionChoiceDigest(
        _ arm: WikiApiServiceProvider.Jobs.ResolutionArm
    ) -> String {
        let choice: String
        switch arm {
        case .keepCurrent:
            choice = "keepCurrent"
        case .acceptProposed:
            choice = "acceptProposed"
        case .mergedBody(let inline):
            choice = "merged:" + Self.hexString(SHA256.hash(data: inline))
        case .mergedBodyUpload(let uploadID, let sha256):
            choice = "merged-upload:\(uploadID):"
                + sha256.map { String(format: "%02x", $0) }.joined()
        }
        return Self.hexString(SHA256.hash(data: Data(choice.utf8)))
    }

    static func hexString(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    /// The `Jobs` seam backed by one QueueStore and one engine wiring. When
    /// `eventHub` is given, the store's post-commit job-change notifications
    /// feed it (the `WatchJobs` stream) and the mount advertises `job_watch`.
    ///
    /// `listMessageBudget` is the byte budget a ListJobs / ListJobChanges
    /// page's rows may consume (contract § Lists and reads: a page ends
    /// before the row that would exceed the message bound). The default
    /// arms the bound at the listener's message size minus the reply's
    /// non-row envelope, so a server never emits an oversized list reply;
    /// `nil` disables the ender.
    public static func jobs(
        queueStore: QueueStore,
        uploadSessions: WikiApiUploadSessions,
        engine: WikiApiJobEngine,
        eventHub: WikiApiJobEventHub? = nil,
        listMessageBudget: UInt64? =
            WikiApiServiceProvider.maxMessageBytes - Self.listReplyEnvelopeReserveBytes
    ) -> WikiApiServiceProvider.Jobs {
        if let eventHub {
            // ONE observer per store: a mount that feeds a hub owns the
            // notification channel. The notification is delivered strictly
            // after the write committed, so the hub never sees an unrolled
            // state.
            queueStore.jobChangeObserver = { [weak eventHub] notification in
                guard let eventHub else { return }
                eventHub.append(
                    wikiID: notification.wikiID.rawValue,
                    jobID: notification.jobID.rawValue,
                    revision: UInt64(max(0, notification.changedAt)))
            }
        }
        return WikiApiServiceProvider.Jobs(
            submit: { caller, command in
                try await submit(caller, command, queueStore: queueStore,
                                 uploadSessions: uploadSessions, engine: engine)
            },
            find: { _, command in
                try await find(command, queueStore: queueStore)
            },
            list: { _, command in
                try list(command, queueStore: queueStore, eventHub: eventHub,
                         messageBudget: listMessageBudget)
            },
            get: { _, command in
                try get(command, queueStore: queueStore)
            },
            cancel: { caller, command in
                try await cancel(caller, command, queueStore: queueStore, engine: engine)
            },
            retry: { caller, command in
                try await retry(caller, command, queueStore: queueStore, engine: engine)
            },
            listChanges: { _, command in
                try listChanges(command, queueStore: queueStore,
                                messageBudget: listMessageBudget)
            },
            listConflicts: { _, command in
                try listConflicts(command, queueStore: queueStore)
            },
            resolve: { caller, command in
                try await resolve(caller, command, queueStore: queueStore,
                                  uploadSessions: uploadSessions, engine: engine)
            },
            conflictText: { _, command in
                try conflictText(command, queueStore: queueStore)
            },
            eventHub: eventHub)
    }

    // MARK: - SubmitJob

    /// Accept one submission. Receipt first (a replay returns the original
    /// job before ANY eligibility or existence work — the contract's rule
    /// that an expired upload never blocks a replay), then the enqueue that
    /// creates the job row and its queue item, then the receipt write
    /// (first-wins). The dedupe key makes racing repeats converge on one
    /// queue item and therefore one job.
    static func submit(
        _ caller: WikiApiServiceProvider.JobCaller,
        _ command: WikiApiServiceProvider.Jobs.SubmitCommand,
        queueStore: QueueStore,
        uploadSessions: WikiApiUploadSessions,
        engine: WikiApiJobEngine
    ) async throws -> WikiApiServiceProvider.JobRecord {
        let callerID = CallerID(rawValue: command.caller.login)
        let wiki = WikiID(rawValue: command.wikiID)
        let submission = SubmissionID(rawValue: command.submissionID)
        // The recorded-command digest rides the replay check BEFORE any
        // eligibility or existence work: the same key with the SAME command
        // returns the original job, a DIFFERENT command fails
        // REASON_SUBMISSION_CONFLICT naming it (contract § Submissions), and
        // a legacy (Phase 1) receipt keeps its original behavior.
        let digest = try Self.submissionCommandDigest(
            kind: "submit", intent: command.intent, input: command.input,
            options: command.options)
        if let receipt = try queueStore.submissionReceipt(
            callerID: callerID, wikiID: wiki, submissionID: submission) {
            if let recorded = receipt.commandDigest, recorded != digest {
                throw Self.submissionConflict(receipt.jobID)
            }
            return try record(
                try requireJob(receipt.jobID, queueStore: queueStore),
                receipt: receipt, queueStore: queueStore)
        }

        // Crash recovery BEFORE any input work: a previous attempt may have
        // gotten as far as the enqueue (item + linked job) without the
        // receipt — a crash between source creation and enqueue must not
        // repeat the input work. The dedupe key resolves that item in any
        // state; the linked job is the answer, and the receipt heals here
        // (first-wins) so later replays short-circuit at the receipt.
        let dedupeKey = try submissionDedupeKey(
            kind: "submission", caller: command.caller, wikiID: command.wikiID,
            submissionID: command.submissionID)
        if let existing = try queueStore.item(forDedupeKey: dedupeKey),
           let job = try queueStore.job(forQueueItemID: existing.id) {
            let receipt = try queueStore.recordSubmissionReceipt(
                callerID: callerID, wikiID: wiki, submissionID: submission, jobID: job.id,
                commandDigest: digest)
            return try record(job, receipt: receipt, queueStore: queueStore)
        }

        // Resolve the input to the stored source(s) the queue item names.
        let sourceIDs: [SourceID]
        var displayName: String?
        switch command.input {
        case .source(let sourceID, _):
            sourceIDs = [SourceID(rawValue: sourceID)]
        case .inline(let data, let name, let mediaType):
            let source = try await engine.createSource(caller, .init(
                wikiID: command.wikiID, bytes: data,
                displayName: name, mediaType: mediaType))
            sourceIDs = [source]
            displayName = name.isEmpty ? nil : name
        case .upload(let uploadID, let sha256):
            let staged = try uploadSessions.sealedBytes(
                caller: command.caller.login, wikiID: command.wikiID, uploadID: uploadID)
            guard staged.sha256 == sha256 else {
                throw WikiApiFailure(
                    code: .failedPrecondition, reason: .uploadDigestMismatch,
                    message: "The request digest does not match the sealed upload \(uploadID)")
            }
            let source = try await engine.createSource(caller, .init(
                wikiID: command.wikiID, bytes: staged.bytes,
                displayName: "", mediaType: ""))
            sourceIDs = [source]
        case nil:
            // A lint selection submission: no input arm; the lint selection
            // in the options names the targets (the provider validated the
            // ingest intent and the arm's absence).
            sourceIDs = []
        }

        let queue: QueueKind = command.intent == .convert ? .extraction : .ingestion
        var payload = QueueItemPayload(sourceIDs: sourceIDs)
        if let displayName { payload.recordedNames = [sourceIDs[0].rawValue: displayName] }
        // Fold the additive import options (D8) into the queue payload —
        // the same fields the app–daemon enqueue wire carried, so a
        // submission through SubmitJob executes identically.
        if let options = command.options {
            let extraIDs = options.extraSources.map { SourceID(rawValue: $0.sourceID) }
            if !extraIDs.isEmpty { payload.sourceIDs += extraIDs }
            if let lint = options.lint {
                payload.lintPageIDs = lint.pageIDs.map { PageID(rawValue: $0) }
            }
            if !options.stageRouting.isEmpty { payload.stageRouting = options.stageRouting }
            if let transcription = options.transcriptionIntent {
                payload.transcriptionIntent = QueueItemPayload.TranscriptionIntent(
                    rawValue: transcription.rawValue)
            }
            if let workload = options.workloadIntent {
                payload.workloadIntent = QueueItemPayload.WorkloadIntent(
                    rawValue: workload.rawValue)
            }
            if !options.recordedNames.isEmpty {
                payload.recordedNames = (payload.recordedNames ?? [:])
                    .merging(options.recordedNames) { recorded, _ in recorded }
            }
        }
        let itemID = try await engine.enqueue(
            caller, QueueItemRequest(queue: queue, wikiID: wiki, payload: payload),
            dedupeKey)
        guard let job = try queueStore.job(forQueueItemID: itemID) else {
            throw WikiApiFailure(
                code: .internalError, reason: .unavailable,
                message: "The enqueue produced no linked job")
        }
        let receipt = try queueStore.recordSubmissionReceipt(
            callerID: callerID, wikiID: wiki, submissionID: submission, jobID: job.id,
            commandDigest: digest)
        return try record(job, receipt: receipt, queueStore: queueStore)
    }

    /// The changed-command replay failure: FAILED_PRECONDITION with
    /// `REASON_SUBMISSION_CONFLICT` naming the job the existing receipt
    /// holds (contract § Submissions).
    static func submissionConflict(_ existingJobID: JobID) -> WikiApiFailure {
        WikiApiFailure(
            code: .failedPrecondition, reason: .submissionConflict,
            message: "The submission id names an accepted command that differs from this request",
            context: .submissionConflict(existingJobID: existingJobID.rawValue))
    }

    // MARK: - FindSubmission

    static func find(
        _ command: WikiApiServiceProvider.Jobs.FindCommand,
        queueStore: QueueStore
    ) async throws -> WikiApiServiceProvider.JobRecord? {
        let receipt = try queueStore.submissionReceipt(
            callerID: CallerID(rawValue: command.caller.login),
            wikiID: WikiID(rawValue: command.wikiID),
            submissionID: SubmissionID(rawValue: command.submissionID))
        guard let receipt else { return nil }
        return try record(
            try requireJob(receipt.jobID, queueStore: queueStore),
            receipt: receipt, queueStore: queueStore)
    }

    // MARK: - ListJobs

    /// The reply's non-row envelope (page cursor string, snapshot cursor,
    /// field headers) a page's row budget must leave free. Rows are tens of
    /// bytes and the bound is MiB, so a fixed generous reserve never bites
    /// in production; it keeps a page honest even if row shapes grow.
    public static let listReplyEnvelopeReserveBytes: UInt64 = 512

    static func list(
        _ command: WikiApiServiceProvider.Jobs.ListCommand,
        queueStore: QueueStore,
        eventHub: WikiApiJobEventHub?,
        messageBudget: UInt64?
    ) throws -> (jobs: [WikiApiServiceProvider.JobRecord], nextCursor: String?) {
        // The listing's snapshot (contract § Events): the server takes it
        // immediately before it reads the FIRST page — once per listing —
        // and the list cursor binds it, so every page reports the identical
        // cursor. A continuation page reuses the binding riding its
        // incoming cursor; the first page takes the position and then runs
        // the test seam, which reproduces a change landing inside the
        // snapshot→first-page window the binding must not lose.
        let boundary = try command.cursor.map(Self.Cursor.parse)
        let snapshot: (epoch: UInt64, sequence: UInt64)?
        if let epoch = boundary?.snapshotEpoch, let sequence = boundary?.snapshotSequence {
            snapshot = (epoch, sequence)
        } else {
            let taken = eventHub?.currentPosition(wikiID: command.wikiID)
            eventHub?.runListSnapshotHook()
            snapshot = taken.map { ($0.epoch, $0.sequence) }
        }
        var all = try queueStore.jobs(wikiID: WikiID(rawValue: command.wikiID))
        if !command.states.isEmpty {
            all = all.filter { command.states.contains($0.state.rawValue) }
        }
        if let boundary {
            all = all.filter { row in
                row.createdAt < boundary.createdAtMs
                    || (row.createdAt == boundary.createdAtMs
                        && row.id.rawValue < boundary.jobID)
            }
        }
        let pageSize = Int(command.pageSize)
        var page = Array(all.prefix(pageSize))
        // The size-bound page ender (contract § Lists and reads): a page
        // ends before the row whose encoded size would exceed the message
        // budget; if even the first row cannot fit, the list fails
        // REASON_TOO_LARGE — it never returns a page that makes no
        // progress, and it never emits an oversized message.
        if let budget = messageBudget.map(Int.init) {
            var fitting: [JobRecord] = []
            var used = 0
            for row in page {
                let size = Self.jobRowSizeBound(row)
                guard used + size <= budget else {
                    guard !fitting.isEmpty else {
                        throw WikiApiFailure(
                            code: .resourceExhausted, reason: .tooLarge,
                            message: "A ListJobs row of \(size) bytes exceeds the "
                                + "\(budget)-byte page budget")
                    }
                    break
                }
                used += size
                fitting.append(row)
            }
            page = fitting
        }
        let records = try page.map { row -> WikiApiServiceProvider.JobRecord in
            try record(row, receipt: try queueStore.submissionReceipt(forJobID: row.id),
                       queueStore: queueStore)
        }
        // A short page is not the end; only an absent cursor is. The cursor
        // is the acceptance boundary of the last row SERVED — exactly the
        // rows the page returned — carrying the listing's snapshot.
        let nextCursor: String? = page.count < all.count
            ? Self.Cursor(
                createdAtMs: page.last?.createdAt ?? 0,
                jobID: page.last?.id.rawValue ?? "",
                snapshotEpoch: snapshot?.epoch, snapshotSequence: snapshot?.sequence
            ).encoded
            : nil
        return (records, nextCursor)
    }

    /// A conservative UPPER bound on one job row's encoded size, for the
    /// page ender. It measures the ledger row BEFORE its receipt join, so
    /// the base covers the receipt's submission id too. The bound never
    /// under-measures the wire encoding, so a page that fits the budget can
    /// never exceed the message bound; ending a page a few bytes early is
    /// contract-legal.
    static func jobRowSizeBound(_ row: JobRecord) -> Int {
        var size = 144
        size += row.id.rawValue.utf8.count + 16
        size += row.wikiID.rawValue.utf8.count + 16
        if row.intent != nil {
            size += 24
        }
        if let retryOf = row.retryOf {
            size += retryOf.rawValue.utf8.count + 16
        }
        return size
    }

    /// The opaque keyset continuation: the acceptance boundary of the last
    /// row served. It is bound to one wiki and sort by construction (the
    /// listing is per-wiki, newest first). With `snapshotEpoch` present the
    /// encoding is `v2` and carries the listing's snapshot cursor (contract
    /// § Events: "the list cursor binds it").
    struct Cursor: Equatable {
        let createdAtMs: Int64
        let jobID: String
        let snapshotEpoch: UInt64?
        let snapshotSequence: UInt64?

        init(
            createdAtMs: Int64, jobID: String,
            snapshotEpoch: UInt64? = nil, snapshotSequence: UInt64? = nil
        ) {
            self.createdAtMs = createdAtMs
            self.jobID = jobID
            self.snapshotEpoch = snapshotEpoch
            self.snapshotSequence = snapshotSequence
        }

        /// Parse a client-supplied cursor. Anything that is not this
        /// build's encoding — wrong shape, wrong version tag, an unreadable
        /// boundary, or a v2 cursor missing its snapshot tail — is
        /// REASON_INVALID_REQUEST (the contract's rule for an invalid or
        /// expired cursor), never a silent restart of the listing. The v1
        /// encoding (no snapshot tail) stays parseable.
        static func parse(_ encoded: String) throws -> Cursor {
            let parts = encoded.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 3 || parts.count == 5,
                  parts[0] == "v1" || parts[0] == "v2",
                  let ms = Int64(parts[1])
            else {
                throw WikiApiFailure.invalidRequest("The page cursor is invalid or expired")
            }
            if parts.count == 5 {
                guard let epoch = UInt64(parts[3]), let sequence = UInt64(parts[4]) else {
                    throw WikiApiFailure.invalidRequest("The page cursor is invalid or expired")
                }
                return Cursor(
                    createdAtMs: ms, jobID: String(parts[2]),
                    snapshotEpoch: epoch, snapshotSequence: sequence)
            }
            guard parts[0] == "v1" else {
                throw WikiApiFailure.invalidRequest("The page cursor is invalid or expired")
            }
            return Cursor(createdAtMs: ms, jobID: String(parts[2]))
        }

        var encoded: String {
            if let epoch = snapshotEpoch, let sequence = snapshotSequence {
                return "v2:\(createdAtMs):\(jobID):\(epoch):\(sequence)"
            }
            return "v1:\(createdAtMs):\(jobID)"
        }
    }

    // MARK: - GetJob

    static func get(
        _ command: WikiApiServiceProvider.Jobs.JobRefCommand,
        queueStore: QueueStore
    ) throws -> WikiApiServiceProvider.JobRecord {
        try resolveJob(command, queueStore: queueStore)
    }

    // MARK: - CancelJob

    static func cancel(
        _ caller: WikiApiServiceProvider.JobCaller,
        _ command: WikiApiServiceProvider.Jobs.JobRefCommand,
        queueStore: QueueStore,
        engine: WikiApiJobEngine
    ) async throws -> WikiApiServiceProvider.JobRecord {
        let job = try resolveJob(command, queueStore: queueStore)
        guard let state = JobState(rawValue: job.state) else { return job }
        switch state {
        case .queued, .running:
            // Drive the queue item's cancel seam ONLY when the item can take
            // the cancel. An item in any other state — e.g. FAILED under the
            // resolve republish's forced-RUNNING job — has no cancellable
            // worker: the seam's compare-and-set would refuse it and throw
            // out of CancelJob, violating "always safe to call". There the
            // job is returned as it is: the republish that forced RUNNING
            // settles the job itself (§ Publication: if publication wins,
            // the job is SUCCEEDED), and no CANCELLING is recorded that no
            // settle driver would close. Otherwise the mirror in the same
            // store write records the job's transition: straight CANCELLED
            // for a QUEUED job, CANCELLING for a RUNNING one (contract §
            // Cancellation); a RUNNING job settles later, at the worker's
            // settlement close.
            let jobID = JobID(rawValue: job.id)
            if let item = try queueStore.item(forJobID: jobID),
                item.state == .queued || item.state == .running {
                try await engine.cancel(caller, item.id)
            }
            // reRead re-resolves the receipt, so the record is complete.
            return try reRead(jobID, queueStore: queueStore)
        case .awaitingInput:
            // Contract § Cancellation: a cancel from AWAITING_INPUT discards
            // the proposals. The item behind an awaiting job is typically
            // `failed` (the conflict hook), so the queue cancel seam cannot
            // transition it — the ledger's ONE-TRANSACTION write carries the
            // CANCELLED transition and the superseding of the unresolved
            // proposals together, after which nothing further publishes for
            // this job. The staged workspace itself is left to the daemon's
            // stale-workspace reap.
            let jobID = JobID(rawValue: job.id)
            _ = try queueStore.cancelJobAwaitingInput(jobID)
            return try reRead(jobID, queueStore: queueStore)
        case .cancelling:
            // Contract § Permitted actions: CANCELLING permits none. A
            // second cancel is refused with the contract's typed refusal;
            // the recorded cancellation still settles when the attempt's
            // worker settles (the engine's CANCELLING close), so the refusal
            // changes nothing on the ledger.
            throw notPermitted(job, action: "cancel")
        case .needsReview:
            // Contract § Cancellation: a cancel from NEEDS_REVIEW ends
            // CANCELLED and keeps `review_required` as a persistent warning.
            // The ledger's ONE-TRANSACTION write carries the CANCELLED
            // transition and keeps `jobs.review_detail` — the warning the
            // no-proof close recorded — so the cancelled job still says what
            // could not be proven. It makes no claim about what the
            // uncertain step did.
            let jobID = JobID(rawValue: job.id)
            _ = try queueStore.cancelJobNeedsReview(jobID)
            return try reRead(jobID, queueStore: queueStore)
        case .succeeded, .failed, .cancelled:
            // A cancel on a finished job returns that finished job and is
            // not an error (contract § Cancellation).
            return job
        }
    }
    // MARK: - RetryJob

    static func retry(
        _ caller: WikiApiServiceProvider.JobCaller,
        _ command: WikiApiServiceProvider.Jobs.RetryCommand,
        queueStore: QueueStore,
        engine: WikiApiJobEngine
    ) async throws -> WikiApiServiceProvider.JobRecord {
        // Idempotent by caller, wiki, and THIS retry's submission id: a
        // replay that matches a recorded receipt returns that job before
        // eligibility is checked (contract § Retry). The recorded-command
        // digest names the intent of the ORIGINAL job's command, so a
        // retried convert-intent job hashes differently from an ingested one.
        let retrySubmission = SubmissionID(rawValue: command.submissionID)
        let retryCaller = CallerID(rawValue: command.caller.login)
        let retryWiki = WikiID(rawValue: command.wikiID)
        let original = try resolveJob(
            .init(caller: command.caller, wikiID: command.wikiID, jobID: command.jobID),
            queueStore: queueStore)
        let digest = try Self.submissionCommandDigest(
            kind: "retry",
            intent: original.intent == JobIntent.convert.rawValue
                ? .convert : .ingest,
            input: .source(
                sourceID: command.jobID, contentVersionID: command.submissionID),
            options: nil)
        if let receipt = try queueStore.submissionReceipt(
            callerID: retryCaller, wikiID: retryWiki, submissionID: retrySubmission) {
            if let recorded = receipt.commandDigest, recorded != digest {
                throw Self.submissionConflict(receipt.jobID)
            }
            return try record(
                try requireJob(receipt.jobID, queueStore: queueStore),
                receipt: receipt, queueStore: queueStore)
        }

        guard let state = JobState(rawValue: original.state) else {
            throw Self.notPermitted(original)
        }
        // The contract's Retry section: only FAILED with RETRY permitted is
        // retriable. The queue's own retryItem seam also accepts cancelled
        // items (the Activity window's affordance, #635), but this surface
        // must not — permitted_actions for CANCELLED is none, so a
        // cancelled job is refused with the same typed failure as every
        // other refused state.
        guard state == .failed else {
            throw Self.notPermitted(original)
        }
        let originalJobID = JobID(rawValue: original.id)
        // RETRY is permitted on a FAILED job only until its rework exists:
        // the FIRST retry's creation is the original job's eligibility
        // transition (contract § Retry: a retry "reuses proven outputs and
        // never repeats an uncertain write" — a second retry job from the
        // same original would repeat that rework). A fresh retry under a NEW
        // submission id is refused from here on; the receipt-first replay
        // above is unaffected and still returns the first retry's job.
        if try queueStore.hasRetryChild(jobID: originalJobID) {
            throw Self.notPermitted(original)
        }
        guard let item = try queueStore.item(forJobID: originalJobID) else {
            throw WikiApiFailure(
                code: .internalError, reason: .unavailable,
                message: "The job has no queue item to retry")
        }
        // A retry is a NEW job: a fresh item (dedupe-keyed by THIS retry's
        // submission id, so a lost reply converges on one retry job) whose
        // ledger row carries retry_of = the failed job. The item reuses the
        // original payload — the retained stored source version, so no
        // proven output repeats an uncertain write.
        let dedupeKey = try submissionDedupeKey(
            kind: "retry", caller: command.caller, wikiID: command.wikiID,
            submissionID: command.submissionID)
        if let existing = try queueStore.item(forDedupeKey: dedupeKey),
           let retryJob = try queueStore.job(forQueueItemID: existing.id) {
            let receipt = try queueStore.recordSubmissionReceipt(
                callerID: retryCaller, wikiID: retryWiki,
                submissionID: retrySubmission, jobID: retryJob.id,
                commandDigest: digest)
            return try record(retryJob, receipt: receipt, queueStore: queueStore)
        }
        var request = QueueItemRequest(
            queue: item.queue, wikiID: retryWiki, payload: item.payload)
        request.retryOfJobID = originalJobID
        let itemID = try await engine.enqueue(caller, request, dedupeKey)
        guard let retryJob = try queueStore.job(forQueueItemID: itemID) else {
            throw WikiApiFailure(
                code: .internalError, reason: .unavailable,
                message: "The retry enqueue produced no linked job")
        }
        // Record THIS retry's receipt (idempotent), then re-read: reRead
        // resolves the receipt so the record carries the submission id.
        _ = try queueStore.recordSubmissionReceipt(
            callerID: retryCaller, wikiID: retryWiki,
            submissionID: retrySubmission, jobID: retryJob.id,
            commandDigest: digest)
        return try reRead(retryJob.id, queueStore: queueStore)
    }

    // MARK: - ListJobChanges

    /// The publication commits of one job (contract § Publication), paged
    /// from the change log's publication rows. Cursor: the last served log
    /// sequence; anything this build did not encode is
    /// `REASON_INVALID_REQUEST` (the contract's invalid-cursor rule, same as
    /// the ListJobs cursor).
    static func listChanges(
        _ command: WikiApiServiceProvider.Jobs.ChangesCommand,
        queueStore: QueueStore,
        messageBudget: UInt64? = nil
    ) throws -> (
        changes: [WikiApiServiceProvider.Jobs.CommittedChange], nextCursor: String?
    ) {
        try resolveJob(
            .init(caller: command.caller, wikiID: command.wikiID, jobID: command.jobID),
            queueStore: queueStore)
        let allRows = try queueStore.jobChanges(jobID: JobID(rawValue: command.jobID))
        var afterSequence = -1
        if let cursor = command.cursor {
            afterSequence = try Self.changesCursor(cursor)
        }
        // The page unit is one publication-commit ROW (one publication's
        // whole committed set); the row's decoded targets are the reply's
        // changes. The keyset cursor is the last served row's sequence, so
        // paging never splits a publication across pages.
        var served: [(sequence: Int, changes: [WikiApiServiceProvider.Jobs.CommittedChange])] = []
        for row in allRows where row.sequence > afterSequence {
            guard let detail = row.detail, let data = detail.data(using: .utf8) else {
                continue
            }
            do {
                let publication = try JSONDecoder().decode(
                    JobPublicationDetail.self, from: data)
                let committed = publication.changes.map { change -> WikiApiServiceProvider.Jobs.CommittedChange in
                    switch change {
                    case .page(let pageID, let versionID):
                        return .init(
                            pageID: pageID.rawValue, pageVersionID: versionID?.rawValue,
                            indexVersion: nil)
                    case .index(let version):
                        return .init(pageID: nil, pageVersionID: nil, indexVersion: version)
                    }
                }
                guard !committed.isEmpty else { continue }
                served.append((row.sequence, committed))
            } catch {
                throw WikiApiFailure(
                    code: .internalError, reason: .unavailable,
                    message: "A publication change row could not be decoded")
            }
        }
        let pageSize = max(Int(command.pageSize), 1)
        // The size-bound page ender (contract § Lists and reads): the page
        // unit is one publication-commit ROW, so a page ends before the
        // whole row whose changes would exceed the message budget — a
        // publication is never split across pages; if even the first row
        // cannot fit, the list fails REASON_TOO_LARGE.
        var page: [(sequence: Int, changes: [WikiApiServiceProvider.Jobs.CommittedChange])] = []
        var used = 0
        for row in served.prefix(pageSize) {
            let size = row.changes.reduce(0) { $0 + Self.changeRowSizeBound($1) }
            guard messageBudget.map(Int.init).map({ used + size <= $0 }) ?? true else {
                guard !page.isEmpty else {
                    throw WikiApiFailure(
                        code: .resourceExhausted, reason: .tooLarge,
                        message: "A ListJobChanges row of \(size) bytes exceeds the page budget")
                }
                break
            }
            used += size
            page.append(row)
        }
        // A short page is not the end; only an absent cursor is.
        let nextCursor: String? = page.count < served.count
            ? "c1:\(page.last?.sequence ?? 0)"
            : nil
        return (page.flatMap(\.changes), nextCursor)
    }

    /// A conservative UPPER bound on one committed change's encoded size,
    /// for the ListJobChanges page ender (see ``jobRowSizeBound``).
    static func changeRowSizeBound(_ change: WikiApiServiceProvider.Jobs.CommittedChange) -> Int {
        var size = 32
        if let pageID = change.pageID {
            size += pageID.utf8.count + 16
        }
        if let versionID = change.pageVersionID {
            size += versionID.utf8.count + 16
        }
        return size
    }

    /// Parse a ListJobChanges cursor. Only this build's encoding is valid.
    private static func changesCursor(_ encoded: String) throws -> Int {
        let parts = encoded.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, parts[0] == "c1", let sequence = Int(parts[1]) else {
            throw WikiApiFailure.invalidRequest("The page cursor is invalid or expired")
        }
        return sequence
    }

    // MARK: - ListJobConflicts

    /// The unresolved conflicts of one job (contract § Conflict resolution),
    /// paged by target. Cursor: the last served page id ("" = index last).
    static func listConflicts(
        _ command: WikiApiServiceProvider.Jobs.ConflictsCommand,
        queueStore: QueueStore
    ) throws -> (
        conflicts: [WikiApiServiceProvider.Jobs.ConflictRow], nextCursor: String?
    ) {
        try resolveJob(
            .init(caller: command.caller, wikiID: command.wikiID, jobID: command.jobID),
            queueStore: queueStore)
        let rows = try queueStore.jobConflicts(
            jobID: JobID(rawValue: command.jobID),
            status: .unresolved)
        var conflicts = rows.map { row in
            WikiApiServiceProvider.Jobs.ConflictRow(
                target: row.targetPageID.map { .page($0.rawValue) } ?? .index,
                title: row.title,
                revisionHex: row.revision,
                baseText: row.baseText,
                currentText: row.currentText,
                proposedText: row.proposedText)
        }
        // Contract order: pages by PageId ascending, then the index.
        conflicts.sort { left, right in
            switch (left.target, right.target) {
            case (.page(let a), .page(let b)): return a < b
            case (.page, .index): return true
            case (.index, .page): return false
            case (.index, .index): return false
            }
        }
        if let cursor = command.cursor {
            // Keyset: strictly after the last served target.
            conflicts = conflicts.filter { row in
                switch (row.target, Self.conflictCursor(cursor)) {
                case (.page(let id), .page(let boundary)): return id > boundary
                case (.index, .page): return true
                default: return false
                }
            }
        }
        let pageSize = max(Int(command.pageSize), 1)
        let page = Array(conflicts.prefix(pageSize))
        let nextCursor: String? = page.count < conflicts.count
            ? Self.encodedConflictCursor(page.last?.target)
            : nil
        return (page, nextCursor)
    }

    private enum ConflictCursor { case page(String); case index }

    private static func conflictCursor(_ encoded: String) -> ConflictCursor {
        if encoded.hasPrefix("p1:") {
            let value = String(encoded.dropFirst(3))
            if !value.isEmpty { return .page(value) }
        }
        return .index
    }

    private static func encodedConflictCursor(
        _ target: WikiApiServiceProvider.Jobs.ConflictTarget?
    ) -> String {
        switch target {
        case .page(let id): return "p1:\(id)"
        case .index, .none: return "p1:"
        }
    }

    // MARK: - ResolveJobConflict

    /// The resolution decision gate: record lookup, the state and token
    /// checks, the workspace commit, the receipt write, and the requeue are
    /// ONE serialized operation, so two concurrent resolutions of the same
    /// target cannot both commit (contract § Flow and guarantees #7). The
    /// wiki store's own write transaction serializes against edits on main.
    /// The gate is an async-safe mutex: waiting callers SUSPEND (never a
    /// cooperative-pool block) and are resumed one at a time.
    // The invariant that makes `@unchecked Sendable` safe: `held` and
    // `waiters` are only touched under `lock`.
    // swiftlint:disable:next unchecked_sendable
    private final class DecisionGate: @unchecked Sendable {
        private let lock = NSLock()
        private var held = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        private func tryAcquire() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if held { return false }
            held = true
            return true
        }

        func acquire() async {
            if tryAcquire() { return }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if !held {
                    // Released between the failed tryAcquire and here.
                    held = true
                    lock.unlock()
                    continuation.resume()
                    return
                }
                waiters.append(continuation)
                lock.unlock()
            }
        }

        func release() {
            lock.lock()
            if let next = waiters.first {
                waiters.removeFirst()
                lock.unlock()
                next.resume()
            } else {
                held = false
                lock.unlock()
            }
        }
    }

    private static let decisionGate = DecisionGate()

    static func resolve(
        _ caller: WikiApiServiceProvider.JobCaller,
        _ command: WikiApiServiceProvider.Jobs.ResolveCommand,
        queueStore: QueueStore,
        uploadSessions: WikiApiUploadSessions,
        engine: WikiApiJobEngine
    ) async throws -> WikiApiServiceProvider.JobRecord {
        let jobID = JobID(rawValue: command.jobID)
        try resolveJob(
            .init(caller: command.caller, wikiID: command.wikiID, jobID: command.jobID),
            queueStore: queueStore)
        let targetPageID = command.target.targetPageID.map { PageID(rawValue: $0) }
        let targetKey = command.target.targetPageID ?? ""
        let echoedRevision = Self.hexStringDigest(command.revision)

        await Self.decisionGate.acquire()
        defer { Self.decisionGate.release() }

        // Replay path FIRST (contract § Outcomes): a receipt that matches
        // this (job, target, revision) returns the current Job and changes
        // nothing, even after the job left AWAITING_INPUT — before any state
        // or upload check. The same target+revision with a DIFFERENT choice
        // or body is REASON_INVALID_REQUEST.
        if let recorded = try queueStore.resolutionReceipt(
            jobID: jobID, target: targetKey, reviewedRevision: echoedRevision) {
            if let recordedDigest = recorded.choiceDigest,
               recordedDigest != Self.resolutionChoiceDigest(command.resolution) {
                throw WikiApiFailure.invalidRequest(
                    "A different resolution was already recorded for this target and revision")
            }
            return try reRead(jobID, queueStore: queueStore)
        }

        // State check BEFORE the token check (contract § Outcomes).
        guard let job = try queueStore.job(for: jobID),
              job.state == .awaitingInput else {
            let record = try reRead(jobID, queueStore: queueStore)
            throw notPermitted(record, action: "resolve")
        }
        // Token recompute: a mismatch (an edit on main, a competing
        // resolution, or a superseded instance) changes nothing (contract §
        // Resolving).
        guard let conflict = try queueStore.unresolvedJobConflict(
            jobID: jobID, targetPageID: targetPageID) else {
            throw WikiApiFailure(
                code: .failedPrecondition, reason: .conflictChanged,
                message: "The target has no unresolved conflict to resolve")
        }
        let recomputed = JobConflictToken.recompute(for: conflict)
        guard recomputed == echoedRevision else {
            throw WikiApiFailure(
                code: .failedPrecondition, reason: .conflictChanged,
                message: "The conflict changed; list it again and review the new revision")
        }
        guard let workspaceID = conflict.workspaceID else {
            throw WikiApiFailure(
                code: .internalError, reason: .unavailable,
                message: "The conflict does not name its ingestion workspace")
        }

        // The resolution: a KeepCurrent decision WITHDRAWS the proposal (§
        // Publication: "A target resolved with KeepCurrent commits no
        // version and is absent" — the republish never touches that target);
        // every other decision writes the resolved body through the SAME
        // code path `wikictl workspace resolve` uses. Either way only the
        // proposal set changes; main changes at the merge. The store write
        // revalidates the review token, so an edit on main between review
        // and commit fails instead of committing.
        switch command.resolution {
        case .keepCurrent:
            try await engine.withdrawConflict(
                caller, command.wikiID, workspaceID, targetPageID)
        case .acceptProposed, .mergedBody, .mergedBodyUpload:
            // The wire's stale-review precheck (contract § Outcomes: a
            // mismatch "caused by an edit on main" between the client's
            // review and the commit is REASON_CONFLICT_CHANGED). The
            // ledger's conflict row freezes what the client reviewed; the
            // workspace's own review token is always recomputed against
            // CURRENT main, so only this recorded-identity check can see
            // the drift. It runs BEFORE the body is read or consumed, so a
            // refused resolution commits nothing and consumes no upload.
            // The KeepCurrent arm skips it: dropping the proposal is safe
            // however main moved, and keep_current holds when current is
            // absent because the page does not exist on main (§ Resolving).
            if let pageID = targetPageID,
               let conflictReviewIsCurrent = engine.conflictReviewIsCurrent,
               try await conflictReviewIsCurrent(caller, command.wikiID, workspaceID, pageID)
                   == false {
                throw WikiApiFailure(
                    code: .failedPrecondition, reason: .conflictChanged,
                    message: "The conflict changed; list it again and review the new revision")
            }
            if targetPageID == nil,
               let indexConflictReviewIsCurrent = engine.indexConflictReviewIsCurrent,
               try await indexConflictReviewIsCurrent(caller, command.wikiID, workspaceID)
                   == false {
                throw WikiApiFailure(
                    code: .failedPrecondition, reason: .conflictChanged,
                    message: "The conflict changed; list it again and review the new revision")
            }
            let body = try await resolutionBody(
                command, conflict: conflict, uploadSessions: uploadSessions)
            try await engine.resolveWorkspaceConflict(
                caller, command.wikiID, workspaceID, targetPageID, body)
        }

        // The durable decision: receipt keyed by job, target, and the
        // reviewed revision; the conflict instance resolved.
        _ = try queueStore.recordResolutionReceipt(
            jobID: jobID, target: targetKey, reviewedRevision: echoedRevision,
            choiceDigest: Self.resolutionChoiceDigest(command.resolution))
        _ = try queueStore.resolveJobConflicts(
            jobID: jobID, targetPageID: targetPageID)

        // Resolving the LAST outstanding conflict requeues the job and
        // republishes without a new agent run. A republish that finds new
        // conflicts returns the job to AWAITING_INPUT with a fresh list; the
        // cleanly merged targets keep their resolutions.
        let remaining = try queueStore.jobConflicts(jobID: jobID, status: .unresolved)
        if remaining.isEmpty {
            _ = try queueStore.setJobState(jobID, to: .queued)
            do {
                _ = try queueStore.setJobState(jobID, to: .running)
                let merged = try await engine.retryMerge(
                    caller, command.wikiID, workspaceID)
                if !merged.reConflicts.isEmpty {
                    // The republish conflicted again: record the fresh
                    // generation per target (a new token even for identical
                    // texts) and return the job to AWAITING_INPUT (contract
                    // § Flow and guarantees #6). The triggering resolution's
                    // receipt is already durable, so an old-token replay
                    // still answers with the current job; the cleanly
                    // resolved targets keep their decisions and publish at
                    // the next republish.
                    _ = try queueStore.recordJobConflicts(
                        jobID: jobID, workspaceID: workspaceID,
                        conflicts: merged.reConflicts.map { review in
                            .init(
                                targetPageID: review.pageID, title: nil,
                                baseText: review.base, currentText: review.main,
                                proposedText: review.proposed)
                        })
                    _ = try queueStore.setJobState(jobID, to: .awaitingInput)
                    return try reRead(jobID, queueStore: queueStore)
                }
                try Self.recordPublication(
                    jobID: jobID, merged: merged, queueStore: queueStore)
                _ = try queueStore.setJobState(jobID, to: .succeeded)
            } catch let failure as WikiApiFailure {
                throw failure
            } catch {
                // The republish failed for a non-conflict reason: the job is
                // FAILED (a stage failed with a reason — data in Job, never
                // an RPC error, but the resolution RPC itself did commit).
                do { _ = try queueStore.setJobState(jobID, to: .failed) } catch {
                    DebugLog.store("resolve: post-failure state write failed: \(error)")
                }
                throw WikiApiFailure(
                    code: .internalError, reason: .unavailable,
                    message: "The republish failed after the resolution committed")
            }
        }
        return try reRead(jobID, queueStore: queueStore)
    }

    /// Record what the publication committed (contract § Publication): one
    /// change row whose targets are the merge's own commit record — the
    /// committed page versions and the committed index version, captured
    /// inside the merge transaction (never a later head read, which a
    /// concurrent publication could skew). `page_version` is nil for NO
    /// publication target: every `.page` target here names the version the
    /// merge committed, and the index target names the version the merge
    /// wrote. A KeepCurrent resolution never appears: it withdraws the
    /// proposal, so the republish never touches that target and it commits
    /// no version (§ Publication: "commits no version and is absent").
    static func recordPublication(
        jobID: JobID, merged: WorkspaceMergeOutcome, queueStore: QueueStore
    ) throws {
        // The merge's committed version IS the page-version id. The ledger's
        // JSON record carries it as a page id string until the ledger grows
        // its own page-version namespace (the raw ULID is the compatibility
        // contract).
        var targets: [JobPublicationTarget] = merged.pageCommits.map {
            .page(
                pageID: $0.pageID,
                versionID: PageID(rawValue: $0.versionID.rawValue))
        }
        if let indexVersion = merged.indexVersion {
            targets.append(.index(version: indexVersion))
        }
        try queueStore.recordJobPublication(jobID: jobID, changes: targets)
    }

    /// The resolved body for one resolution arm. Fresh decisions only — the
    /// replay path answers from the receipt's digest and never touches
    /// staged bytes. A KeepCurrent decision never reaches here: it withdraws
    /// the proposal instead of staging a body.
    static func resolutionBody(
        _ command: WikiApiServiceProvider.Jobs.ResolveCommand,
        conflict: JobConflictRecord,
        uploadSessions: WikiApiUploadSessions
    ) async throws -> String {
        switch command.resolution {
        case .keepCurrent:
            // Unreachable through the resolve path (KeepCurrent withdraws);
            // refuse loudly rather than stage a body nobody asked for.
            throw WikiApiFailure(
                code: .internalError, reason: .unavailable,
                message: "A KeepCurrent resolution withdraws the proposal; no body is staged")
        case .acceptProposed:
            return conflict.proposedText
        case .mergedBody(let inline):
            guard let text = String(data: inline, encoding: .utf8) else {
                throw WikiApiFailure.invalidRequest("merged_body must be UTF-8 Markdown")
            }
            return text
        case .mergedBodyUpload(let uploadID, let sha256):
            let staged = try uploadSessions.sealedBytes(
                caller: command.caller.login, wikiID: command.wikiID, uploadID: uploadID)
            guard staged.sha256 == sha256 else {
                throw WikiApiFailure(
                    code: .failedPrecondition, reason: .uploadDigestMismatch,
                    message: "The request digest does not match the sealed upload \(uploadID)")
            }
            guard let text = String(data: staged.bytes, encoding: .utf8) else {
                throw WikiApiFailure.invalidRequest("The merged-body upload must be UTF-8 Markdown")
            }
            // The commit revalidates and consumes the upload (contract
            // § Flow and guarantees rule 7): same caller and wiki, sealed,
            // unexpired, digest matching, not already consumed — one sealed
            // upload backs exactly one resolution, and the consume happens
            // only after every earlier check passed, so a losing resolution
            // consumes nothing (§ Outcomes). An upload that expired between
            // staging and this commit fails here with
            // `REASON_UPLOAD_EXPIRED`, before anything is written; an upload
            // another resolution consumed fails `REASON_UPLOAD_NOT_FOUND`.
            _ = try uploadSessions.consumeSealedBytes(
                caller: command.caller.login, wikiID: command.wikiID,
                uploadID: uploadID, expectedSHA256: sha256)
            return text
        }
    }

    // MARK: - Conflict text reads

    /// One conflict text for a `ReadContent` ConflictText reference: the
    /// token is recomputed from the recorded conflict; a stale token fails
    /// `REASON_CONFLICT_CHANGED` so a read can never mix two versions of a
    /// conflict (contract § Reading a conflict).
    static func conflictText(
        _ command: WikiApiServiceProvider.Jobs.ConflictTextCommand,
        queueStore: QueueStore
    ) throws -> WikiApiServiceProvider.ContentBytes {
        try resolveJob(
            .init(caller: command.caller, wikiID: command.wikiID, jobID: command.jobID),
            queueStore: queueStore)
        let jobID = JobID(rawValue: command.jobID)
        let targetPageID = command.target.targetPageID.map { PageID(rawValue: $0) }
        guard let conflict = try queueStore.unresolvedJobConflict(
            jobID: jobID, targetPageID: targetPageID) else {
            throw WikiApiFailure.notFound(
                reason: .contentNotFound,
                message: "No unresolved conflict text for job \(command.jobID) at that target")
        }
        let recomputed = JobConflictToken.recompute(for: conflict)
        guard recomputed == Self.hexStringDigest(command.revision) else {
            throw WikiApiFailure(
                code: .failedPrecondition, reason: .conflictChanged,
                message: "The conflict changed; list it again and read the new revision")
        }
        let text: String
        switch command.role {
        case .base: text = conflict.baseText ?? ""
        case .current: text = conflict.currentText ?? ""
        case .proposed: text = conflict.proposedText
        }
        return .init(data: Data(text.utf8), totalSize: UInt64(Data(text.utf8).count))
    }

    /// The echoed revision bytes in their ledger hex form.
    static func hexStringDigest(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Shared

    /// Resolve one job for a caller: unknown or another wiki's job is
    /// `REASON_JOB_NOT_FOUND`, and so is a job another caller submitted
    /// (the probing rule — the caller cannot tell it exists).
    @discardableResult
    static func resolveJob(
        _ command: WikiApiServiceProvider.Jobs.JobRefCommand,
        queueStore: QueueStore
    ) throws -> WikiApiServiceProvider.JobRecord {
        let id = JobID(rawValue: command.jobID)
        guard let job = try queueStore.job(for: id),
              job.wikiID == WikiID(rawValue: command.wikiID) else {
            throw notFound(command.jobID)
        }
        if let receipt = try queueStore.submissionReceipt(forJobID: id),
           receipt.callerID != CallerID(rawValue: command.caller.login) {
            throw notFound(command.jobID)
        }
        return try record(job, receipt: try queueStore.submissionReceipt(forJobID: id),
                          queueStore: queueStore)
    }

    static func requireJob(_ id: JobID, queueStore: QueueStore) throws -> JobRecord {
        guard let job = try queueStore.job(for: id) else {
            throw WikiApiFailure(
                code: .internalError, reason: .unavailable,
                message: "The receipt names a job that no longer exists")
        }
        return job
    }

    static func reRead(
        _ id: JobID, queueStore: QueueStore
    ) throws -> WikiApiServiceProvider.JobRecord {
        try record(try requireJob(id, queueStore: queueStore),
                   receipt: try queueStore.submissionReceipt(forJobID: id),
                   queueStore: queueStore)
    }

    static func record(
        _ job: JobRecord, receipt: SubmissionReceipt?, queueStore: QueueStore
    ) throws -> WikiApiServiceProvider.JobRecord {
        // The NEEDS_REVIEW persistent warning rides every read: non-nil in
        // NEEDS_REVIEW and kept on the CANCELLED job after a cancel from it
        // (contract § Cancellation).
        let reviewSummary = try queueStore.reviewDetail(for: job.id)
        // A FAILED job whose rework already exists (a retry_of child names
        // it) no longer permits RETRY — contract § Permitted actions: "RETRY
        // only when the server permits it" — so the job serves no permitted
        // actions instead of advertising a refused action.
        let permittedActionsOverride: [WikiAPIJobAction]?
        if job.state == .failed, try queueStore.hasRetryChild(jobID: job.id) {
            permittedActionsOverride = []
        } else {
            permittedActionsOverride = nil
        }
        return WikiApiServiceProvider.JobRecord(
            id: job.id.rawValue,
            wikiID: job.wikiID.rawValue,
            submissionID: receipt?.submissionID.rawValue,
            state: job.state.rawValue,
            intent: job.intent?.rawValue,
            retryOf: job.retryOf?.rawValue,
            reviewSummary: reviewSummary,
            permittedActionsOverride: permittedActionsOverride,
            createdAtMs: job.createdAt,
            updatedAtMs: job.updatedAt)
    }

    static func notFound(_ jobID: String) -> WikiApiFailure {
        .notFound(reason: .jobNotFound, message: "No job \(jobID) for this caller and wiki")
    }

    static func notPermitted(
        _ job: WikiApiServiceProvider.JobRecord, action: String = "this action"
    ) -> WikiApiFailure {
        let state = WikiApiServiceProvider.jobStateByName[job.state] ?? .unspecified
        return WikiApiFailure(
            code: .failedPrecondition, reason: .actionNotPermitted,
            message: "The job state \(job.state) does not permit \(action)",
            context: .notPermitted(
                state: state,
                permitted: job.permittedActionsOverride
                    ?? WikiApiServiceProvider.permittedActions(for: state)))
    }
}

#if os(macOS)
extension WikiApiJobOperations {

    /// The production engine: the app–daemon handler FUNCTIONS for
    /// cancel/retry, and `enqueueRequest` — the daemon's OWN queue engine —
    /// for enqueues. The enqueue seam runs the full `QueueItemRequest`
    /// (including the ledger-only `retryOfJobID`, which the wire-shaped
    /// `enqueueItem` handler cannot carry) through `performQueueOperation`,
    /// so a `RetryJob` creates its new job with `retry_of` and a SubmitJob's
    /// dedupe key converges on one item. Plus the staged-payload + addSource
    /// path for byte inputs. `storeResolver` wires the conflict operations
    /// to the daemon's OWN per-wiki store — the SAME `GRDBWikiStore`
    /// workspace paths `wikictl workspace resolve` drives
    /// (`workspaceResolveConflict`, `workspaceRetryMergeRecordingVersions`).
    public static func productionEngine(
        handlers: AppDaemonServiceProvider.Handlers,
        storeResolver: (@Sendable (WikiID) -> GRDBWikiStore?)? = nil,
        enqueueRequest: @escaping @Sendable (
            WikiApiServiceProvider.JobCaller, QueueItemRequest, QueueItemDedupeKey
        ) async throws -> QueueItemID
    ) -> WikiApiJobEngine {
        WikiApiJobEngine(
            enqueue: enqueueRequest,
            cancel: { caller, itemID in
                _ = try await handlers.cancelItem(caller.daemonScopeContext, .with {
                    $0.itemID.value = itemID.rawValue
                })
            },
            retry: { caller, itemID in
                _ = try await handlers.retryItem(caller.daemonScopeContext, .with {
                    $0.itemID.value = itemID.rawValue
                })
            },
            createSource: { caller, command in
                try await stageAndCreateSource(
                    caller, wikiID: command.wikiID, bytes: command.bytes,
                    displayName: command.displayName, mediaType: command.mediaType,
                    handlers: handlers)
            },
            resolveWorkspaceConflict: { _, wikiID, workspaceID, pageID, body in
                guard let store = storeResolver?(WikiID(rawValue: wikiID)) else {
                    throw WikiApiFailure(
                        code: .unavailable, reason: .unavailable,
                        message: "The wiki's store is not open for conflict resolution",
                        retryable: true)
                }
                // The SAME public seam `wikictl workspace resolve` drives:
                // the workspace's own review token revalidates inside the
                // write, so an edit on main between review and commit fails
                // instead of committing. pageID nil is the wiki-index target.
                let reviews = try store.workspaceConflictReviews(workspaceID: workspaceID)
                guard let review = reviews.first(where: { $0.pageID == pageID }) else {
                    throw WikiApiFailure(
                        code: .failedPrecondition, reason: .conflictChanged,
                        message: "The workspace conflict no longer exists; list again")
                }
                try store.resolveWorkspaceConflict(
                    workspaceID: workspaceID, pageID: pageID, body: body,
                    revision: review.revision)
            },
            withdrawConflict: { _, wikiID, workspaceID, pageID in
                guard let store = storeResolver?(WikiID(rawValue: wikiID)) else {
                    throw WikiApiFailure(
                        code: .unavailable, reason: .unavailable,
                        message: "The wiki's store is not open for conflict resolution",
                        retryable: true)
                }
                // The KeepCurrent arm: withdraw the proposal. The SAME
                // review-token revalidation the resolve write runs — an
                // edit on main between review and withdraw fails instead of
                // withdrawing. pageID nil is the wiki-index target.
                let reviews = try store.workspaceConflictReviews(workspaceID: workspaceID)
                guard let review = reviews.first(where: { $0.pageID == pageID }) else {
                    throw WikiApiFailure(
                        code: .failedPrecondition, reason: .conflictChanged,
                        message: "The workspace conflict no longer exists; list again")
                }
                try store.workspaceWithdrawConflict(
                    workspaceID: workspaceID, pageID: pageID,
                    revision: review.revision)
            },
            retryMerge: { _, wikiID, workspaceID in
                guard let store = storeResolver?(WikiID(rawValue: wikiID)) else {
                    throw WikiApiFailure(
                        code: .unavailable, reason: .unavailable,
                        message: "The wiki's store is not open for the republish",
                        retryable: true)
                }
                // The merge's own commit record: committed page versions and
                // the committed index version, read inside the merge
                // transaction (§ Publication).
                return try store.workspaceRetryMergeRecordingVersions(workspaceID: workspaceID)
            },
            conflictReviewIsCurrent: { _, wikiID, workspaceID, pageID in
                guard let store = storeResolver?(WikiID(rawValue: wikiID)) else {
                    throw WikiApiFailure(
                        code: .unavailable, reason: .unavailable,
                        message: "The wiki's store is not open for conflict resolution",
                        retryable: true)
                }
                // The stale-review precheck: main must still be the version
                // the conflict was recorded against. The wiki-index target
                // never reaches this seam (the flow checks page targets
                // only); its reviewed texts ride the ledger's own token
                // check.
                return try store.workspacePageConflictMatchesRecordedMain(
                    workspaceID: workspaceID, pageID: pageID)
            },
            indexConflictReviewIsCurrent: { _, wikiID, workspaceID in
                guard let store = storeResolver?(WikiID(rawValue: wikiID)) else {
                    throw WikiApiFailure(
                        code: .unavailable, reason: .unavailable,
                        message: "The wiki's store is not open for conflict resolution",
                        retryable: true)
                }
                // The index target's stale-review precheck: the recorded
                // main index version must still equal main's current index
                // version (fail closed: only NULL equals NULL).
                return try store.workspaceIndexConflictMatchesRecordedMain(
                    workspaceID: workspaceID)
            })
    }

    /// Hex-decode the 64-character lowercase hex digest the staging flow
    /// expects as bytes on the wire.
    static func hexData(_ hex: String) -> Data {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex,
              let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex),
              let byte = UInt8(hex[index ..< next], radix: 16) {
            bytes.append(byte)
            index = next
        }
        return Data(bytes)
    }

    /// Stage the bytes through the session-scoped payload flow (the same
    /// begin/chunk/commit handlers the app drives), then create the source
    /// from the committed handle through StoreBlob's addSource.
    ///
    /// The media type is recorded, not threaded into detection hints: the
    /// executor classifies from the filename, and the contract makes media
    /// types non-identity facts the server may refine.
    static func stageAndCreateSource(
        _ caller: WikiApiServiceProvider.JobCaller,
        wikiID: String, bytes: Data, displayName: String, mediaType: String,
        handlers: AppDaemonServiceProvider.Handlers
    ) async throws -> SourceID {
        let digest = SHA256.hash(data: bytes)
            .map { String(format: "%02x", $0) }.joined()
        let begin = try await handlers.beginPayloadUpload(caller.daemonScopeContext, .with {
            $0.wikiID = .with { $0.value = wikiID }
            $0.purpose = "wiki-api-submit"
            $0.totalBytes = UInt64(bytes.count)
            $0.sha256 = Self.hexData(digest)
        })
        let uploadID = begin.uploadID
        let chunkLimit = DaemonStoreLimits.maxChunkBytes
        var offset = 0
        var index: UInt64 = 0
        var running = SHA256()
        while offset < bytes.count {
            let end = min(offset + chunkLimit, bytes.count)
            let chunk = bytes.subdata(in: offset ..< end)
            // SHA256 is a struct: finalize a copy so the running state
            // keeps chaining (the daemon staging store's pattern).
            var copy = running
            copy.update(data: chunk)
            let runningHex = copy.finalize()
                .map { String(format: "%02x", $0) }.joined()
            _ = try await handlers.appendPayloadChunk(caller.daemonScopeContext, .with {
                $0.uploadID = uploadID
                $0.chunkIndex = index
                $0.chunk = chunk
                $0.runningSha256 = Self.hexData(runningHex)
            })
            running.update(data: chunk)
            offset = end
            index += 1
        }
        let commit = try await handlers.commitPayloadUpload(caller.daemonScopeContext, .with {
            $0.uploadID = uploadID
        })
        let blob = try await handlers.storeBlob(caller.daemonScopeContext, .with {
            $0.wikiID = .with { $0.value = wikiID }
            $0.operation = .addSource(.with {
                $0.filename = displayName.isEmpty ? "submission-upload" : displayName
                $0.data = .with { $0.id = commit.handle.id }
                $0.role = .primary
            })
        })
        guard case .addSource(let reply) = blob.operation, reply.hasSource else {
            throw WikiApiFailure(
                code: .internalError, reason: .unavailable,
                message: "addSource produced no source")
        }
        return SourceID(rawValue: reply.source.id.value)
    }
}
#endif
#endif
