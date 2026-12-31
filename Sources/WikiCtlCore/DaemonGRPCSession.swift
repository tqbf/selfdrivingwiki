#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiAPIContract
import WikiFSCore
import WikiFSEngine

/// The app-side gRPC session over the XPC-admitted endpoint.
///
/// Composition (plans/app-daemon-wire-contract.md): one XPC connection →
/// one admission (endpoint + bootstrap) → one gRPC session client. The
/// bootstrap exchange and capabilities check happen at session start; a
/// failed handshake leaves the session closed and the caller on XPC. On XPC
/// interruption the app closes this session and reconnects from a fresh
/// baseline — the daemon revoked the old session when the connection died.
///
/// This is the registry family's typed adapter. Later families add their
/// own adapters against the same session client; none of them go through
/// `RemoteWikiStoreTransport.call`.
// `client` is written once at the end of start() and read-only after; the
// class is used from the app's session bootstrap path (single caller).
// swiftlint:disable:next unchecked_sendable
public final class DaemonGRPCSession: @unchecked Sendable {

    /// Why a session could not start. Typed: callers branch, never parse.
    public enum StartFailure: Error, Equatable, Sendable {
        /// The daemon answered `endpointAvailable == false` (listener not
        /// serving). XPC remains the route.
        case endpointUnavailable
        /// The XPC admission call failed (daemon unreachable / unexpected
        /// reply).
        case admissionFailed
        /// The gRPC bootstrap or capabilities gate failed. Carries the typed
        /// contract failure when it came from the wire.
        case bootstrapFailed(AppDaemonFailure?)
    }

    /// The XPC connection backing admission (and revocation signaling).
    private let connection: WikiDaemonConnection
    /// The gRPC session client (nil until admitted + bootstrapped).
    private var client: AppDaemonSessionClient?

    public init(connection: WikiDaemonConnection) {
        self.connection = connection
    }

    /// Admit + bootstrap. Throws ``StartFailure`` — typed, never a string
    /// match. On success the session is ready for workload calls.
    public func start() async throws {
        client = try await Self.bootstrap(connection: connection)
    }

    /// Returns the bootstrapped client for typed workload adapters to share.
    /// The caller owns its lifetime and closes it when the XPC session ends.
    public static func bootstrap(
        connection: WikiDaemonConnection
    ) async throws(StartFailure) -> AppDaemonSessionClient {
        let admissionReply: DaemonGRPCAdmissionReply
        do {
            admissionReply = try await connection.grpcAdmission()
        } catch {
            throw StartFailure.admissionFailed
        }
        guard admissionReply.endpointAvailable,
              let socketPath = admissionReply.socketPath,
              let bootstrap = admissionReply.bootstrapCredentialHex,
              let instanceID = admissionReply.daemonInstanceID else {
            throw StartFailure.endpointUnavailable
        }
        let validFor = admissionReply.bootstrapValidForSeconds ?? 30
        let admission = AppDaemonAdmission(
            socketPath: socketPath,
            bootstrapCredentialHex: bootstrap,
            daemonInstanceID: instanceID,
            expiresAt: Date().addingTimeInterval(validFor))
        do {
            let sessionClient = try AppDaemonSessionClient(admission: admission)
            do {
                try await sessionClient.bootstrap()
                return sessionClient
            } catch {
                sessionClient.close()
                throw error
            }
        } catch {
            throw StartFailure.bootstrapFailed(error as? AppDaemonFailure)
        }
    }

    /// The wiki registry, MRU-ordered — typed domain values. Adopted read
    /// (D4): the listing serves through `wiki.api.v1` `ListWikis`, which
    /// carries the same registry data the app–daemon copy served (MRU
    /// order included, the daemon serves it); the registry mutations stay
    /// on their own invoker sessions, so mutation-then-read consistency
    /// is unchanged (each read opens the registry fresh).
    public func listWikis() async throws -> [WikiDescriptor] {
        guard let client else {
            throw StartFailure.bootstrapFailed(nil)
        }
        let reply = try await WikiApiSessionClient(session: client).listWikis()
        return try reply.wikis.map(GRPCRegistryWireMapping.descriptor)
    }

    /// Live registry events. Ends or fails typed (resyncRequired on
    /// overflow/epoch); the caller re-lists (``listWikis``) and
    /// re-subscribes. Cancel by cancelling the consumer task.
    public func subscribeRegistryEvents()
        -> AsyncThrowingStream<AppDaemonRegistryEvent, Error>
    {
        guard let client else {
            return AsyncThrowingStream { $0.finish(throwing: StartFailure.bootstrapFailed(nil)) }
        }
        return client.subscribeRegistryEvents()
    }

    /// Close the session client-side (XPC interruption, app shutdown). The
    /// daemon revokes server-side when the XPC connection dies.
    public func close() {
        client?.close()
        client = nil
    }

    deinit {
        close()
    }
}

/// Reads queue ownership without exposing protobuf state to the app.
public struct GRPCQueueOwnershipClient: Sendable {
    private let session: AppDaemonSessionClient

    public init(session: AppDaemonSessionClient) {
        self.session = session
    }

    public func servingEpoch() async throws -> QueueOwnershipEpoch? {
        let reply = try await session.getQueueOwnershipStatus()
        guard reply.hasOwnership, reply.ownership.hasEpoch else {
            throw AppDaemonFailure(code: .invalidRequest, message: "Missing queue ownership epoch")
        }
        switch reply.ownership.hostState {
        case .serving:
            return QueueOwnershipEpoch(rawValue: reply.ownership.epoch.value)
        case .relinquishing, .relinquished, .shutdownBlocked:
            return nil
        case .unspecified, .UNRECOGNIZED:
            throw AppDaemonFailure(code: .invalidRequest, message: "Unknown queue host state")
        }
    }
}

public struct GRPCQueueCommandClient: Sendable {
    private let session: GRPCQueueSession
    /// The session-cached inline bound box (``InlineBoundCache``).
    private let inlineBounds: InlineBoundCache

    public init(
        session: AppDaemonSessionClient,
        bootstrap: (@Sendable () async throws -> AppDaemonSessionClient)? = nil
    ) {
        self.init(session: GRPCQueueSession(client: session, bootstrap: bootstrap))
    }

    public init(session: GRPCQueueSession) {
        self.session = session
        self.inlineBounds = InlineBoundCache()
    }

    /// The session-cached `max_inline_bytes` behind a reference box: the
    /// command client is a struct copied freely, and the capabilities
    /// fetch must happen once per client lifetime — the session's
    /// lifetime — not once per submission.
    /// `cached` is the one mutable field and `lock` guards every read and
    /// write of it, so the unchecked conformance is safe.
    // swiftlint:disable:next unchecked_sendable
    private final class InlineBoundCache: @unchecked Sendable {
        private let lock = NSLock()
        private var cached: UInt64?

        func bound(fetch: @Sendable () async throws -> UInt64) async throws -> UInt64 {
            if let cached = lock.withLock({ cached }) { return cached }
            let bound = try await fetch()
            lock.withLock { cached = bound }
            return bound
        }
    }

    public func enqueue(_ request: QueueItemRequest) async throws -> QueueItem.ID {
        // The app's import enqueue adopted the `wiki.api.v1` job surface
        // (D4/D7): the submission id is the caller's dedupe key when
        // present — the same key replays to the same job, the ledger's
        // crash-safety — and a fresh id for a plain enqueue.
        let submission = SubmissionID(
            rawValue: request.dedupeKey?.rawValue ?? ULID.generate())
        let reply = try await session.call { client in
            try await WikiApiSessionClient(session: client).submitJob(Self.submitRequest(
                request, submission: submission))
        }
        let jobID = reply.job.jobID.value
        guard !jobID.isEmpty else {
            throw AppDaemonFailure(code: .unavailable, message: "SubmitJob reply is missing the job id")
        }
        // Resolve the accepted job to the queue item the app's UI tracks
        // through the snapshot's job id (D7: the queue item is execution
        // detail under the job). The submit handler enqueued the item
        // before it acknowledged, so the item is in the store now.
        return try await Self.queueItemID(forJobID: JobID(rawValue: jobID), in: snapshot())
    }

    /// Submit one import job whose input is content the app holds in
    /// memory (the upload adoption's submission path, Phase 2 item 4).
    /// Content at or below the session's `max_inline_bytes` (read from the
    /// capabilities reply, cached per session) rides the `inline` arm;
    /// larger content stages through the upload session and rides the
    /// `upload` arm referencing the sealed upload with its SHA-256 — the
    /// input identity the contract records, so the same bytes sent either
    /// way have the same identity.
    ///
    /// Idempotency survives the split: `uploadRequestID` is derived from
    /// the submission key, so a replayed submission reuses (or, after
    /// expiry, re-creates) the same upload instead of staging a second
    /// one, and the identical-body replay returns the original job — the
    /// server compares the recorded command before it looks at any upload.
    public func submitContent(
        wikiID: WikiID,
        queue: QueueKind,
        displayName: String,
        mediaType: String,
        content: Data,
        submission: SubmissionID
    ) async throws -> JobID {
        let bounds = inlineBounds
        return try await session.call { client -> JobID in
            let wikiAPI = WikiApiSessionClient(session: client)
            // The inline bound comes from the session's capabilities reply
            // (the contract's stated source), cached per session — one
            // GetCapabilities per client lifetime, never a hardcoded
            // number.
            let inlineBound = try await bounds.bound {
                try await wikiAPI.capabilities().maxInlineBytes
            }
            let request = try await Self.contentSubmitRequest(
                wikiAPI: wikiAPI, inlineBound: inlineBound, wikiID: wikiID,
                queue: queue, displayName: displayName, mediaType: mediaType,
                content: content, submission: submission)
            let reply = try await wikiAPI.submitJob(request)
            let jobID = reply.job.jobID.value
            guard !jobID.isEmpty else {
                throw AppDaemonFailure(
                    code: .unavailable, message: "SubmitJob reply is missing the job id")
            }
            return JobID(rawValue: jobID)
        }
    }

    /// The `wiki.api.v1` `SubmitJobRequest` for one app enqueue. The queue
    /// maps onto the intent arm (extraction converts a source, ingestion
    /// publishes it), the first source rides the `source` input arm at its
    /// current head version, and the remaining payload fields ride the
    /// additive `import_options` (D8). A lint payload (`lintPageIDs`, empty
    /// `sourceIDs`) carries no input arm — a lint job processes pages.
    static func submitRequest(
        _ request: QueueItemRequest, submission: SubmissionID
    ) -> WikiAPISubmitJobRequest {
        WikiAPISubmitJobRequest.with {
            $0.wikiID = .with { $0.value = request.wikiID.rawValue }
            $0.submissionID = .with { $0.value = submission.rawValue }
            if let first = request.payload.sourceIDs.first {
                $0.input = .source(.with {
                    $0.sourceID = .with { $0.value = first.rawValue }
                })
            }
            $0.intent = request.queue.canonical == .extraction
                ? .convert(WikiAPIConvertIntent()) : .ingest(WikiAPIIngestIntent())
            if let options = Self.importOptions(request.payload) {
                $0.importOptions = options
            }
        }
    }

    /// The `wiki.api.v1` `SubmitJobRequest` for content the app holds in
    /// memory. `inlineBound` is the session's cached `max_inline_bytes`
    /// (read from the capabilities reply — the contract's stated source):
    /// at or below it the content rides `inline` exactly as the wire
    /// defines, above it the content stages through the upload session
    /// under an `upload_request_id` derived from the submission key and
    /// rides `upload` with the sealed upload's digest.
    static func contentSubmitRequest(
        wikiAPI: WikiApiSessionClient,
        inlineBound: UInt64,
        wikiID: WikiID,
        queue: QueueKind,
        displayName: String,
        mediaType: String,
        content: Data,
        submission: SubmissionID
    ) async throws -> WikiAPISubmitJobRequest {
        let input: WikiAPISubmitJobRequest.OneOf_Input
        if UInt64(content.count) <= inlineBound {
            input = .inline(.with {
                $0.displayName = displayName
                $0.mediaType = mediaType
                $0.data = content
            })
        } else {
            let sealed = try await wikiAPI.stageUpload(
                wikiID: wikiID,
                uploadRequestID: Self.uploadRequestID(for: submission),
                displayName: displayName, mediaType: mediaType, content: content)
            input = .upload(.with {
                $0.uploadID = .with { $0.value = sealed.uploadID.rawValue }
                $0.sha256 = sealed.sha256
            })
        }
        return WikiAPISubmitJobRequest.with {
            $0.wikiID = .with { $0.value = wikiID.rawValue }
            $0.submissionID = .with { $0.value = submission.rawValue }
            $0.input = input
            $0.intent = queue.canonical == .extraction
                ? .convert(WikiAPIConvertIntent()) : .ingest(WikiAPIIngestIntent())
        }
    }

    /// The upload session's idempotency key for one submission, derived
    /// from the submission key so a replayed submission reuses the same
    /// upload (the contract's BeginUpload rule: the same
    /// `upload_request_id` with the same metadata returns the same
    /// unexpired upload) instead of staging a second one. The prefix keeps
    /// the derived key readable as an upload-family id in logs; the
    /// contract only requires the client to generate it.
    static func uploadRequestID(for submission: SubmissionID) -> String {
        "upload-" + submission.rawValue
    }

    /// The additive `import_options` for one payload (D8): every
    /// enqueue-affecting field the input/intent arms cannot carry. nil when
    /// the payload sets none of them (the request then means exactly what
    /// its arms say). `chainedItemID` and `acpSessionId` are deliberately
    /// not carried: no enqueue caller sets them (the follow-on chain and
    /// the crash-resume session id are daemon-execution record fields the
    /// worker writes onto the stored payload), and D7 keeps queue-execution
    /// plumbing out of the public contract. `retryOfJobID` is ledger-only
    /// by design and never rides any wire payload.
    static func importOptions(_ payload: QueueItemPayload) -> WikiAPIImportOptions? {
        let hasLint = payload.lintPageIDs != nil
        let hasRouting = !(payload.stageRouting ?? [:]).isEmpty
        let hasTranscription = payload.transcriptionIntent != nil
        let hasWorkload = payload.workloadIntent != nil
        let hasNames = !(payload.recordedNames ?? [:]).isEmpty
        let extraSources = payload.sourceIDs.dropFirst()
        guard hasLint || hasRouting || hasTranscription || hasWorkload || hasNames
            || !extraSources.isEmpty else { return nil }
        return WikiAPIImportOptions.with {
            $0.extraSources = extraSources.map { sourceID in
                .with { $0.sourceID = .with { $0.value = sourceID.rawValue } }
            }
            if let lint = payload.lintPageIDs {
                $0.lint = .with {
                    $0.pageIds = lint.map { page in .with { $0.value = page.rawValue } }
                }
            }
            if let routing = payload.stageRouting {
                for (key, value) in routing { $0.stageRouting[key] = value }
            }
            if let transcription = payload.transcriptionIntent {
                $0.transcriptionIntent = transcription == .onDeviceSpeech
                    ? .onDeviceSpeech : .captions
            }
            if let workload = payload.workloadIntent {
                $0.workloadIntent = workload == .importConversion
                    ? .importConversion : .refreshSource
            }
            if let names = payload.recordedNames {
                for (key, value) in names { $0.recordedNames[key] = value }
            }
        }
    }

    /// The queue item whose snapshot row carries `jobID`. The snapshot's
    /// rows are the authoritative item↔job map (the app–daemon observation
    /// surface of D7); the item id returned is the one the app's UI tracks.
    private static func queueItemID(forJobID jobID: JobID, in snapshot: QueueSnapshot) throws -> QueueItem.ID {
        let item = (snapshot.activeItems + snapshot.recentItems)
            .first { $0.jobID == jobID }
        guard let item else {
            throw AppDaemonFailure(
                code: .unavailable,
                message: "The submitted job \(jobID.rawValue) has no queue item in the snapshot")
        }
        return item.id
    }

    public func loadAllActivitySnapshots() async throws -> [QueueItem.ID: QueueEngine.ActivitySnapshot] {
        let reply = try await session.call { client in try await client.loadQueueActivitySnapshots() }
        var snapshots: [QueueItem.ID: QueueEngine.ActivitySnapshot] = [:]
        for row in reply.rows {
            let id = try GRPCStoreMapping.queueItemID(row.itemID, present: row.hasItemID, operation: "LoadQueueActivitySnapshots")
            snapshots[id] = .init(
                usage: row.hasUsage ? GRPCSessionUsage.decode(row.usage) : nil,
                logURL: row.hasLogURL ? URL(string: row.logURL) : nil,
                debugURL: row.hasDebugURL ? URL(string: row.debugURL) : nil,
                progressLog: row.progressLog)
        }
        return snapshots
    }

    public func loadTranscript(for itemID: QueueItem.ID) async throws -> [ChatTranscriptItem] {
        let reply = try await session.call { client in try await client.loadQueueTranscript(.with { $0.itemID.value = itemID.rawValue }) }
        guard reply.items.count == reply.rows.count else {
            throw AppDaemonFailure(code: .unavailable, message: "Queue transcript reply is missing typed items")
        }
        return try reply.items.map(GRPCTranscript.decode)
    }

    public func loadQueueReport(for id: QueueItem.ID) async throws -> QueueReportLoadResult {
        let reply = try await session.call { client in try await client.loadQueueReport(.with { $0.itemID.value = id.rawValue }) }
        switch reply.outcome {
        case .loaded(let report): return .loaded(try GRPCQueueReport.decode(report))
        case .notReported: return .notReported
        case .unavailable(let value) where value.hasReason: return .unavailable(reason: value.reason)
        default: throw AppDaemonFailure(code: .unavailable, message: "Invalid queue report outcome")
        }
    }

    public func loadQueueReportSummaries(for ids: [QueueItem.ID]) async throws -> QueueReportSummariesResult {
        let reply = try await session.call { client in
            try await client.loadQueueReportSummaries(.with {
                $0.itemIds = ids.map { id in .with { $0.value = id.rawValue } }
            })
        }
        if reply.hasUnavailableReason { return .unavailable(reason: reply.unavailableReason) }
        var summaries: [QueueItem.ID: QueueReportSummary] = [:]
        for row in reply.summaries {
            let summary = try GRPCQueueReport.decode(row)
            guard summaries.updateValue(summary, forKey: summary.itemID) == nil else {
                throw AppDaemonFailure(code: .unavailable, message: "Duplicate queue report summary")
            }
        }
        return .loaded(summaries)
    }

    public func snapshot() async throws -> QueueSnapshot {
        let reply = try await session.call { client in try await client.queueSnapshot() }
        let invalid = AppDaemonFailure(code: .unavailable, message: "Invalid queue snapshot reply")
        var snapshot = QueueSnapshot()
        for lane in reply.runStates {
            let kind = try GRPCQueuePayload.decodeKind(lane.kind)
            switch lane.state {
            case .running: snapshot.runStates[kind] = .running
            case .paused: snapshot.runStates[kind] = .paused
            case .unspecified, .UNRECOGNIZED: throw invalid
            }
        }
        for (provider, count) in reply.providerCounts {
            guard let count = Int(exactly: count) else { throw invalid }
            snapshot.providerCounts[ProviderID(rawValue: provider)] = count
        }
        snapshot.activeIngestionWikis = Set(reply.activeIngestionWikis.map { WikiID(rawValue: $0.value) })
        for row in reply.rows.sorted(by: { $0.order < $1.order }) {
            guard row.hasItemPayload, row.hasOrderingKey, row.hasItemID, row.hasWikiID,
                  row.hasEnqueuedAt, let attempt = Int(exactly: row.attempt) else { throw invalid }
            let state: QueueItemState
            switch row.state {
            case .queued: state = .queued
            case .running: state = .running
            case .completed: state = .completed
            case .failed: state = .failed
            case .cancelled: state = .cancelled
            case .unspecified, .UNRECOGNIZED: throw invalid
            }
            func milliseconds(_ seconds: Int64, _ nanos: Int32) throws -> Int64 {
                let (base, overflow) = seconds.multipliedReportingOverflow(by: 1_000)
                let (value, additionOverflow) = base.addingReportingOverflow(Int64(nanos) / 1_000_000)
                guard !overflow, !additionOverflow, (0..<1_000_000_000).contains(nanos) else { throw invalid }
                return value
            }
            let item = try QueueItem(
                id: QueueItemID(rawValue: row.itemID.value),
                queue: GRPCQueuePayload.decodeKind(row.workKind),
                wikiID: WikiID(rawValue: row.wikiID.value),
                payload: GRPCQueuePayload.decode(row.itemPayload), state: state,
                orderingKey: row.orderingKey,
                providerID: row.hasProviderID ? ProviderID(rawValue: row.providerID) : nil,
                attempt: attempt, error: row.hasFailureSummary ? row.failureSummary : nil,
                createdAt: milliseconds(row.enqueuedAt.seconds, row.enqueuedAt.nanos),
                startedAt: row.hasStartedAt ? milliseconds(row.startedAt.seconds, row.startedAt.nanos) : nil,
                finishedAt: row.hasFinishedAt ? milliseconds(row.finishedAt.seconds, row.finishedAt.nanos) : nil,
                admissionReason: row.hasAdmissionReason ? row.admissionReason : nil,
                admissionCheckedAt: row.hasAdmissionCheckedAt ? milliseconds(row.admissionCheckedAt.seconds, row.admissionCheckedAt.nanos) : nil,
                jobID: row.hasJobID ? JobID(rawValue: row.jobID.value) : nil)
            if state == .queued || state == .running { snapshot.activeItems.append(item) }
            else { snapshot.recentItems.append(item) }
        }
        return snapshot
    }

    private func workKind(_ queue: QueueKind) -> AppDaemonQueueWorkKind {
        GRPCQueuePayload.encodeKind(queue)
    }

    public func pause(_ queue: QueueKind) async throws {
        try await session.call { client in try await client.pauseQueue(.with { $0.kind = workKind(queue) }) }
    }

    public func resume(_ queue: QueueKind) async throws {
        try await session.call { client in try await client.resumeQueue(.with { $0.kind = workKind(queue) }) }
    }

    @discardableResult
    public func halt(_ queue: QueueKind) async throws -> Int {
        let reply = try await session.call { client in
            try await client.haltQueue(.with { $0.kind = workKind(queue) })
        }
        guard let count = Int(exactly: reply.halted) else {
            throw AppDaemonFailure(code: .unavailable, message: "HaltQueue reply count is out of range")
        }
        return count
    }

    /// App-wide cancel: every running item in every lane and wiki. The
    /// request carries no wiki id, which the wire defines as app-wide scope.
    public func cancelAllInFlight() async throws -> Int {
        let reply = try await session.call { client in try await client.cancelAllInFlight(.init()) }
        guard let count = Int(exactly: reply.cancelled) else {
            throw AppDaemonFailure(code: .unavailable, message: "CancelAllInFlight reply count is out of range")
        }
        return count
    }

    public func hasActiveWork(for wikiID: WikiID) async throws -> Bool {
        try await session.call { client in try await client.hasActiveWork(.with { $0.wikiID.value = wikiID.rawValue }) }
    }

    public func reorderItem(id: QueueItem.ID, beforeItemID: QueueItem.ID?) async throws {
        try await session.call { client in
            try await client.reorderItem(.with {
                $0.itemID.value = id.rawValue
                if let beforeItemID { $0.beforeItemID.value = beforeItemID.rawValue }
            })
        }
    }

    /// Cancel the job behind one queue item (D4/D7 adoption): the item's
    /// job id comes from the snapshot's row, and `wiki.api.v1` `CancelJob`
    /// does the work. Always safe per the contract — a cancel on a finished
    /// job returns that finished state and is not an error.
    public func cancelItem(_ id: QueueItem.ID) async throws {
        let target = try await itemTarget(id)
        _ = try await session.call { client in
            try await WikiApiSessionClient(session: client).cancelJob(
                wikiID: target.wikiID, jobID: target.jobID)
        }
    }

    /// Retry the job behind one queue item (D4/D7 adoption): the item's
    /// job id comes from the snapshot's row, and `wiki.api.v1` `RetryJob`
    /// does the work. The contract's Retry rule — a NEW job with
    /// `retry_of` — means the retried import appears as a NEW queue item;
    /// the original item keeps its failed state. Only a FAILED job is
    /// retriable (a cancelled item's retry affordance is refused with
    /// `REASON_ACTION_NOT_PERMITTED`).
    public func retryItem(_ id: QueueItem.ID) async throws {
        let target = try await itemTarget(id)
        _ = try await session.call { client in
            try await WikiApiSessionClient(session: client).retryJob(
                wikiID: target.wikiID, jobID: target.jobID,
                submissionID: SubmissionID(rawValue: ULID.generate()))
        }
    }

    /// The wiki and job of one queue item, resolved through the snapshot's
    /// job id. The snapshot rows are the authoritative item↔job map; an
    /// item outside the snapshot (or a row persisted before the Phase 1
    /// ledger migration, which carries no job id) fails typed instead of
    /// falling back to the retired app–daemon queue-item RPCs.
    private func itemTarget(_ id: QueueItem.ID) async throws
        -> (wikiID: WikiID, jobID: JobID) {
        let snapshot = try await snapshot()
        let item = (snapshot.activeItems + snapshot.recentItems).first { $0.id == id }
        guard let item else {
            throw AppDaemonFailure(
                code: .unavailable,
                message: "Queue item \(id.rawValue) is not in the queue snapshot")
        }
        guard let jobID = item.jobID else {
            throw AppDaemonFailure(
                code: .unavailable,
                message: "Queue item \(id.rawValue) has no linked job to address")
        }
        return (item.wikiID, jobID)
    }
}

/// The client-side wire↔domain registry mapping. Mirrors the daemon-side
/// mapping in `GRPCRegistryMapping` (wikid) — same fields, both directions
/// covered by the interop fixtures. The `wiki.api.v1` arm decodes the
/// adopted `ListWikis` reply, which carries the same fields the app–daemon
/// descriptor carries (timestamps and home page since the D8 additions).
enum GRPCRegistryWireMapping {
    static func descriptor(_ value: WikiAPIWiki) throws -> WikiDescriptor {
        let rawID = value.wikiID.value
        guard !rawID.isEmpty else {
            throw AppDaemonFailure(
                code: .invalidRequest, message: "WikiDescriptor has no usable id")
        }
        guard value.hasCreatedAt, value.hasLastUsedAt else {
            throw AppDaemonFailure(
                code: .invalidRequest, message: "WikiDescriptor is missing timestamps")
        }
        return WikiDescriptor(
            id: WikiID(rawValue: rawID),
            displayName: value.displayName,
            createdAt: value.createdAt.date,
            lastUsedAt: value.lastUsedAt.date,
            homePageID: value.hasHomePageID
                ? PageID(rawValue: value.homePageID.value)
                : nil)
    }
    static func descriptor(_ value: AppDaemonWikiDescriptor) throws -> WikiDescriptor {
        let rawID = value.id.value
        guard !rawID.isEmpty else {
            throw AppDaemonFailure(
                code: .invalidRequest, message: "WikiDescriptor has no usable id")
        }
        guard value.hasCreatedAt, value.hasLastUsedAt else {
            throw AppDaemonFailure(
                code: .invalidRequest, message: "WikiDescriptor is missing timestamps")
        }
        return WikiDescriptor(
            id: WikiID(rawValue: rawID),
            displayName: value.displayName,
            createdAt: value.createdAt.date,
            lastUsedAt: value.lastUsedAt.date,
            homePageID: value.hasHomePageID
                ? PageID(rawValue: value.homePageID.value)
                : nil)
    }
}
#endif
