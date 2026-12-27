#if os(macOS)
import Foundation
import CryptoKit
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
        @Sendable (DaemonSessionStore.SessionContext, QueueItemRequest, QueueItemDedupeKey)
            async throws -> QueueItemID

    /// Cancel a queued or running item through the engine (the job mirrors
    /// to `CANCELLED` in the same write).
    public var cancel:
        @Sendable (DaemonSessionStore.SessionContext, QueueItemID) async throws -> Void

    /// Retry a failed or cancelled item through the engine (the job mirrors
    /// back to `QUEUED`).
    public var retry:
        @Sendable (DaemonSessionStore.SessionContext, QueueItemID) async throws -> Void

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
        @Sendable (DaemonSessionStore.SessionContext, CreateSourceCommand) async throws
            -> SourceID

    public init(
        enqueue: @escaping @Sendable (DaemonSessionStore.SessionContext, QueueItemRequest,
                                      QueueItemDedupeKey) async throws -> QueueItemID,
        cancel: @escaping @Sendable (DaemonSessionStore.SessionContext, QueueItemID) async throws -> Void,
        retry: @escaping @Sendable (DaemonSessionStore.SessionContext, QueueItemID) async throws -> Void,
        createSource: @escaping @Sendable (DaemonSessionStore.SessionContext, CreateSourceCommand)
            async throws -> SourceID
    ) {
        self.enqueue = enqueue
        self.cancel = cancel
        self.retry = retry
        self.createSource = createSource
    }
}

public enum WikiApiJobOperations {

    /// The deterministic dedupe key of a submission enqueue. The raw value
    /// is a persistence contract value — namespaced, never renamed. The
    /// key type rejects values with NULs or newlines, so an identity that
    /// cannot form a key fails the submission instead of silently losing
    /// idempotency.
    static func submissionDedupeKey(
        caller: WikiApiServiceProvider.JobCaller, wikiID: String, submissionID: String
    ) throws -> QueueItemDedupeKey {
        guard let key = QueueItemDedupeKey(rawValue:
            "wiki-api-submission/\(caller.login)/\(wikiID)/\(submissionID)") else {
            throw WikiApiFailure.invalidRequest(
                "The submission identity cannot form a dedupe key")
        }
        return key
    }

    /// The `Jobs` seam backed by one QueueStore and one engine wiring.
    public static func jobs(
        queueStore: QueueStore,
        uploadSessions: WikiApiUploadSessions,
        engine: WikiApiJobEngine
    ) -> WikiApiServiceProvider.Jobs {
        WikiApiServiceProvider.Jobs(
            submit: { session, command in
                try await submit(session, command, queueStore: queueStore,
                                 uploadSessions: uploadSessions, engine: engine)
            },
            find: { _, command in
                try await find(command, queueStore: queueStore)
            },
            list: { _, command in
                try list(command, queueStore: queueStore)
            },
            get: { _, command in
                try get(command, queueStore: queueStore)
            },
            cancel: { session, command in
                try await cancel(session, command, queueStore: queueStore, engine: engine)
            },
            retry: { session, command in
                try await retry(session, command, queueStore: queueStore, engine: engine)
            })
    }

    // MARK: - SubmitJob

    /// Accept one submission. Receipt first (a replay returns the original
    /// job before ANY eligibility or existence work — the contract's rule
    /// that an expired upload never blocks a replay), then the enqueue that
    /// creates the job row and its queue item, then the receipt write
    /// (first-wins). The dedupe key makes racing repeats converge on one
    /// queue item and therefore one job.
    static func submit(
        _ session: DaemonSessionStore.SessionContext,
        _ command: WikiApiServiceProvider.Jobs.SubmitCommand,
        queueStore: QueueStore,
        uploadSessions: WikiApiUploadSessions,
        engine: WikiApiJobEngine
    ) async throws -> WikiApiServiceProvider.JobRecord {
        let caller = CallerID(rawValue: command.caller.login)
        let wiki = WikiID(rawValue: command.wikiID)
        let submission = SubmissionID(rawValue: command.submissionID)
        if let receipt = try queueStore.submissionReceipt(
            callerID: caller, wikiID: wiki, submissionID: submission) {
            return record(
                try requireJob(receipt.jobID, queueStore: queueStore),
                receipt: receipt)
        }

        // Crash recovery BEFORE any input work: a previous attempt may have
        // gotten as far as the enqueue (item + linked job) without the
        // receipt — a crash between source creation and enqueue must not
        // repeat the input work. The dedupe key resolves that item in any
        // state; the linked job is the answer, and the receipt heals here
        // (first-wins) so later replays short-circuit at the receipt.
        let dedupeKey = try submissionDedupeKey(
            caller: command.caller, wikiID: command.wikiID,
            submissionID: command.submissionID)
        if let existing = try queueStore.item(forDedupeKey: dedupeKey),
           let job = try queueStore.job(forQueueItemID: existing.id) {
            let receipt = try queueStore.recordSubmissionReceipt(
                callerID: caller, wikiID: wiki, submissionID: submission, jobID: job.id)
            return record(job, receipt: receipt)
        }

        // Resolve the input to the stored source(s) the queue item names.
        let sourceIDs: [SourceID]
        var displayName: String?
        switch command.input {
        case .source(let sourceID, _):
            sourceIDs = [SourceID(rawValue: sourceID)]
        case .inline(let data, let name, let mediaType):
            let source = try await engine.createSource(session, .init(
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
            let source = try await engine.createSource(session, .init(
                wikiID: command.wikiID, bytes: staged.bytes,
                displayName: "", mediaType: ""))
            sourceIDs = [source]
        }

        let queue: QueueKind = command.intent == .convert ? .extraction : .ingestion
        var payload = QueueItemPayload(sourceIDs: sourceIDs)
        if let displayName { payload.recordedNames = [sourceIDs[0].rawValue: displayName] }
        let itemID = try await engine.enqueue(
            session, QueueItemRequest(queue: queue, wikiID: wiki, payload: payload),
            dedupeKey)
        guard let job = try queueStore.job(forQueueItemID: itemID) else {
            throw WikiApiFailure(
                code: .internalError, reason: .unavailable,
                message: "The enqueue produced no linked job")
        }
        let receipt = try queueStore.recordSubmissionReceipt(
            callerID: caller, wikiID: wiki, submissionID: submission, jobID: job.id)
        return record(job, receipt: receipt)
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
        return record(
            try requireJob(receipt.jobID, queueStore: queueStore), receipt: receipt)
    }

    // MARK: - ListJobs

    static func list(
        _ command: WikiApiServiceProvider.Jobs.ListCommand,
        queueStore: QueueStore
    ) throws -> (jobs: [WikiApiServiceProvider.JobRecord], nextCursor: String?) {
        var all = try queueStore.jobs(wikiID: WikiID(rawValue: command.wikiID))
        if !command.states.isEmpty {
            all = all.filter { command.states.contains($0.state.rawValue) }
        }
        if let cursor = command.cursor {
            let boundary = try Self.Cursor.parse(cursor)
            all = all.filter { row in
                row.createdAt < boundary.createdAtMs
                    || (row.createdAt == boundary.createdAtMs
                        && row.id.rawValue < boundary.jobID)
            }
        }
        let pageSize = Int(command.pageSize)
        let page = Array(all.prefix(pageSize))
        let records = try page.map { row -> WikiApiServiceProvider.JobRecord in
            record(row, receipt: try queueStore.submissionReceipt(forJobID: row.id))
        }
        // A short page is not the end; only an absent cursor is.
        let nextCursor: String? = page.count < all.count
            ? Self.Cursor(createdAtMs: page.last?.createdAt ?? 0,
                          jobID: page.last?.id.rawValue ?? "").encoded
            : nil
        return (records, nextCursor)
    }

    /// The opaque keyset continuation: the acceptance boundary of the last
    /// row served. It is bound to one wiki and sort by construction (the
    /// listing is per-wiki, newest first).
    struct Cursor: Equatable {
        let createdAtMs: Int64
        let jobID: String

        init(createdAtMs: Int64, jobID: String) {
            self.createdAtMs = createdAtMs
            self.jobID = jobID
        }

        /// Parse a client-supplied cursor. Anything that is not this
        /// build's exact encoding — wrong shape, wrong version tag, or an
        /// unreadable boundary — is REASON_INVALID_REQUEST (the contract's
        /// rule for an invalid or expired cursor), never a silent restart
        /// of the listing.
        static func parse(_ encoded: String) throws -> Cursor {
            let parts = encoded.split(separator: ":", maxSplits: 2)
            guard parts.count == 3, parts[0] == "v1", let ms = Int64(parts[1]) else {
                throw WikiApiFailure.invalidRequest("The page cursor is invalid or expired")
            }
            return Cursor(createdAtMs: ms, jobID: String(parts[2]))
        }

        var encoded: String {
            "v1:\(createdAtMs):\(jobID)"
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
        _ session: DaemonSessionStore.SessionContext,
        _ command: WikiApiServiceProvider.Jobs.JobRefCommand,
        queueStore: QueueStore,
        engine: WikiApiJobEngine
    ) async throws -> WikiApiServiceProvider.JobRecord {
        let job = try resolveJob(command, queueStore: queueStore)
        guard let state = JobState(rawValue: job.state) else { return job }
        switch state {
        case .queued, .running:
            // Drive the queue item's cancel seam; the mirror in the same
            // store write records the job's transition. The contract's
            // CANCELLING state arrives with the publication slice — the
            // queue's cancel writes the terminal state directly today.
            let jobID = JobID(rawValue: job.id)
            if let item = try queueStore.item(forJobID: jobID) {
                try await engine.cancel(session, item.id)
            }
            // reRead re-resolves the receipt, so the record is complete.
            return try reRead(jobID, queueStore: queueStore)
        case .cancelling, .awaitingInput, .needsReview:
            // Nothing the engine can transition; the current state is the
            // honest answer (idempotent, no error).
            return job
        case .succeeded, .failed, .cancelled:
            // A cancel on a finished job returns that finished job and is
            // not an error (contract § Cancellation).
            return job
        }
    }

    // MARK: - RetryJob

    static func retry(
        _ session: DaemonSessionStore.SessionContext,
        _ command: WikiApiServiceProvider.Jobs.RetryCommand,
        queueStore: QueueStore,
        engine: WikiApiJobEngine
    ) async throws -> WikiApiServiceProvider.JobRecord {
        // Idempotent by caller, wiki, and THIS retry's submission id: a
        // replay that matches a recorded receipt returns that job before
        // eligibility is checked (contract § Retry).
        let retrySubmission = SubmissionID(rawValue: command.submissionID)
        let retryCaller = CallerID(rawValue: command.caller.login)
        let retryWiki = WikiID(rawValue: command.wikiID)
        if let receipt = try queueStore.submissionReceipt(
            callerID: retryCaller, wikiID: retryWiki, submissionID: retrySubmission) {
            return record(
                try requireJob(receipt.jobID, queueStore: queueStore), receipt: receipt)
        }

        let job = try resolveJob(
            .init(caller: command.caller, wikiID: command.wikiID, jobID: command.jobID),
            queueStore: queueStore)
        guard let state = JobState(rawValue: job.state) else {
            throw Self.notPermitted(job)
        }
        // The contract's Retry section: only FAILED with RETRY permitted is
        // retriable. The queue's own retryItem seam also accepts cancelled
        // items (the Activity window's affordance, #635), but this surface
        // must not — permitted_actions for CANCELLED is none, so a
        // cancelled job is refused with the same typed failure as every
        // other refused state.
        guard state == .failed else {
            throw Self.notPermitted(job)
        }
        let jobID = JobID(rawValue: job.id)
        guard let item = try queueStore.item(forJobID: jobID) else {
            throw WikiApiFailure(
                code: .internalError, reason: .unavailable,
                message: "The job has no queue item to retry")
        }
        try await engine.retry(session, item.id)
        // Record THIS retry's receipt (idempotent), then re-read: reRead
        // resolves the receipt so the record carries the submission id.
        _ = try queueStore.recordSubmissionReceipt(
            callerID: retryCaller, wikiID: retryWiki,
            submissionID: retrySubmission, jobID: jobID)
        return try reRead(jobID, queueStore: queueStore)
    }

    // MARK: - Shared

    /// Resolve one job for a caller: unknown or another wiki's job is
    /// `REASON_JOB_NOT_FOUND`, and so is a job another caller submitted
    /// (the probing rule — the caller cannot tell it exists).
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
        return record(job, receipt: try queueStore.submissionReceipt(forJobID: id))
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
        record(try requireJob(id, queueStore: queueStore),
               receipt: try queueStore.submissionReceipt(forJobID: id))
    }

    static func record(
        _ job: JobRecord, receipt: SubmissionReceipt?
    ) -> WikiApiServiceProvider.JobRecord {
        WikiApiServiceProvider.JobRecord(
            id: job.id.rawValue,
            wikiID: job.wikiID.rawValue,
            submissionID: receipt?.submissionID.rawValue,
            state: job.state.rawValue,
            intent: job.intent?.rawValue,
            createdAtMs: job.createdAt,
            updatedAtMs: job.updatedAt)
    }

    static func notFound(_ jobID: String) -> WikiApiFailure {
        .notFound(reason: .jobNotFound, message: "No job \(jobID) for this caller and wiki")
    }

    static func notPermitted(_ job: WikiApiServiceProvider.JobRecord) -> WikiApiFailure {
        let state = WikiApiServiceProvider.jobStateByName[job.state] ?? .unspecified
        return WikiApiFailure(
            code: .failedPrecondition, reason: .actionNotPermitted,
            message: "The job state \(job.state) does not permit retry",
            context: .notPermitted(
                state: state,
                permitted: WikiApiServiceProvider.permittedActions(for: state)))
    }
}

#if os(macOS)
extension WikiApiJobOperations {

    /// The production engine: the same app–daemon handler closures the
    /// EnqueueItem/CancelItem/RetryItem RPCs run, plus the staged-payload
    /// + addSource path for byte inputs.
    public static func productionEngine(
        handlers: AppDaemonServiceProvider.Handlers
    ) -> WikiApiJobEngine {
        WikiApiJobEngine(
            enqueue: { session, request, dedupeKey in
                let wire = AppDaemonEnqueueItemRequest.with {
                    $0.wikiID = .with { $0.value = request.wikiID.rawValue }
                    $0.workKind = GRPCQueuePayload.encodeKind(request.queue)
                    $0.itemPayload = GRPCQueuePayload.encode(request.payload)
                    $0.dedupeKey = dedupeKey.rawValue
                }
                let reply = try await handlers.enqueueItem(session, wire)
                return QueueItemID(rawValue: reply.itemID.value)
            },
            cancel: { session, itemID in
                _ = try await handlers.cancelItem(session, .with {
                    $0.itemID.value = itemID.rawValue
                })
            },
            retry: { session, itemID in
                _ = try await handlers.retryItem(session, .with {
                    $0.itemID.value = itemID.rawValue
                })
            },
            createSource: { session, command in
                try await stageAndCreateSource(
                    session, wikiID: command.wikiID, bytes: command.bytes,
                    displayName: command.displayName, mediaType: command.mediaType,
                    handlers: handlers)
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
        _ session: DaemonSessionStore.SessionContext,
        wikiID: String, bytes: Data, displayName: String, mediaType: String,
        handlers: AppDaemonServiceProvider.Handlers
    ) async throws -> SourceID {
        let digest = SHA256.hash(data: bytes)
            .map { String(format: "%02x", $0) }.joined()
        let begin = try await handlers.beginPayloadUpload(session, .with {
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
            _ = try await handlers.appendPayloadChunk(session, .with {
                $0.uploadID = uploadID
                $0.chunkIndex = index
                $0.chunk = chunk
                $0.runningSha256 = Self.hexData(runningHex)
            })
            running.update(data: chunk)
            offset = end
            index += 1
        }
        let commit = try await handlers.commitPayloadUpload(session, .with {
            $0.uploadID = uploadID
        })
        let blob = try await handlers.storeBlob(session, .with {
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
