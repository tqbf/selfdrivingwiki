#if os(macOS)
import Foundation
import WikiFSCore
import WikiCtlCore
import WikiFSEngine

/// A `QueueEngineClient` that proxies ALL 15 methods to the daemon's
/// `QueueEngine` via gRPC. This is the Phase A+B pure pass-through — the app
/// no longer constructs its own `QueueEngine`. One DB, one engine, one owner
/// (the daemon).
///
/// The `events` property returns the `DaemonQueueEventSink`'s stream, fed by
/// the daemon's `deliverEvent` callbacks. Consumers (`QueueActivityTracker`,
/// `OperationNotifier`, `MenuBarItemController`) see a single unified
/// `QueueEvent` stream — identical to what they'd see from a local engine.
///
/// RC1: single owner — the daemon owns `queue.sqlite` exclusively. No local
/// engine, no snapshot merging, no split DBs.
/// RC3: pure pass-through — every call goes to the daemon's `QueueEngine`.
/// RC4: all XPC calls go through `DaemonWorkloadClient` which adds a 30s
/// timeout + error envelope.
///
/// Error visibility: no call swallows gRPC failures silently. Every `try?`
/// that previously fell back to an empty/default value is now a `do/catch`
/// that logs the failure via `DebugLog.ingest` before returning the fallback,
/// so a daemon-side error (timeout, connection drop, decode failure) is always
/// visible in Console.app instead of looking like an empty queue (#867).
final class GRPCQueueEngineProxy: QueueEngineClient {
    private let eventSink: DaemonQueueEventSink
    private let queueCommands: GRPCQueueCommandClient
    /// The observable bound of one completion wait (see ``waitForCompletion(of:)``).
    let completionWaitBound: Duration

    init(eventSink: DaemonQueueEventSink, queueCommands: GRPCQueueCommandClient,
         completionWaitBound: Duration = .seconds(Int(DaemonWorkloadClient.defaultTimeout))) {
        self.queueCommands = queueCommands
        self.eventSink = eventSink
        self.completionWaitBound = completionWaitBound
    }

    var events: AsyncStream<QueueEvent> { eventSink.events }

    @discardableResult
    func enqueue(_ request: QueueItemRequest) async throws -> QueueItem.ID {
        try await queueCommands.enqueue(request)
    }

    /// Submit one import whose input is content the app holds in memory —
    /// the app-facing entry of the `wiki.api.v1` upload adoption (Phase 2
    /// item 4 of plans/single-application-api.md). Content at or below the
    /// daemon's `max_inline_bytes` rides the SubmitJob request itself;
    /// larger content stages through the upload session and the request
    /// references the sealed upload with its digest. `dedupeKey` is the
    /// idempotency key (nil means a fresh key, no replay intent — the same
    /// convention the enqueue path applies to `request.dedupeKey`): the
    /// same key with the same content replays to the original job. The job
    /// ledger is the record of import work (D7); the caller maps the
    /// returned job to its queue item through the snapshot when the UI
    /// needs the row. The no-content enqueue path above is untouched.
    @discardableResult
    func enqueueContent(
        wikiID: WikiID,
        queue: QueueKind,
        displayName: String,
        mediaType: String,
        content: Data,
        dedupeKey: QueueItemDedupeKey?
    ) async throws -> JobID {
        let submission = SubmissionID(
            rawValue: dedupeKey?.rawValue ?? ULID.generate())
        return try await queueCommands.submitContent(
            wikiID: wikiID, queue: queue, displayName: displayName,
            mediaType: mediaType, content: content, submission: submission)
    }

    func cancelItem(_ id: QueueItem.ID) async throws {
        do {
            try await queueCommands.cancelItem(id)
        } catch {
            DebugLog.ingest("GRPCQueueEngineProxy.cancelItem failed for \(id.rawValue): \(error.localizedDescription)")
            throw error
        }
    }

    @discardableResult
    func cancelAllInFlight() async throws -> Int {
        do {
            // The app-wide scope: the gRPC request carries no wiki id, which
            // the wire defines as every running item in every lane and wiki.
            return try await queueCommands.cancelAllInFlight()
        } catch {
            DebugLog.ingest("GRPCQueueEngineProxy.cancelAllInFlight failed: \(error.localizedDescription)")
            throw error
        }
    }

    func retryItem(_ id: QueueItem.ID) async throws {
        do {
            try await queueCommands.retryItem(id)
        } catch {
            DebugLog.ingest("GRPCQueueEngineProxy.retryItem failed for \(id.rawValue): \(error.localizedDescription)")
            throw error
        }
    }

    func pause(_ queue: QueueKind) async throws {
        do {
            try await queueCommands.pause(queue)
        } catch {
            DebugLog.ingest("GRPCQueueEngineProxy.pause(\(queue)) failed: \(error.localizedDescription)")
            throw error
        }
    }

    func resume(_ queue: QueueKind) async throws {
        do {
            try await queueCommands.resume(queue)
        } catch {
            DebugLog.ingest("GRPCQueueEngineProxy.resume(\(queue)) failed: \(error.localizedDescription)")
            throw error
        }
    }

    func halt(_ queue: QueueKind) async throws {
        do {
            try await queueCommands.halt(queue)
        } catch {
            DebugLog.ingest("GRPCQueueEngineProxy.halt(\(queue)) failed: \(error.localizedDescription)")
            throw error
        }
    }

    func reorderItem(id: QueueItem.ID, beforeItemID: QueueItem.ID?) async throws {
        do {
            try await queueCommands.reorderItem(id: id, beforeItemID: beforeItemID)
        } catch {
            DebugLog.ingest("GRPCQueueEngineProxy.reorderItem failed for \(id.rawValue): \(error.localizedDescription)")
            throw error
        }
    }

    func snapshot() async throws -> QueueSnapshot {
        do {
            return try await queueCommands.snapshot()
        } catch {
            DebugLog.ingest("GRPCQueueEngineProxy.snapshot failed: \(error.localizedDescription)")
            throw error
        }
    }

    func hasActiveWork(for wikiID: WikiID) async throws -> Bool {
        do {
            return try await queueCommands.hasActiveWork(for: wikiID)
        } catch {
            DebugLog.ingest("GRPCQueueEngineProxy.hasActiveWork failed for \(wikiID): \(error.localizedDescription)")
            throw error
        }
    }

    /// Completion payload for one item, decoded from the daemon's queue
    /// lifecycle events. A completed item resolves `.success`; a failed or
    /// cancelled item resolves `.failure` with the payload's error message
    /// (the XPC payload translation: `QueueCompletionPayload(completed:
    /// false, errorMessage:)` became exactly this). Transport failure still
    /// throws.
    ///
    /// Ordering: the stream subscription is established BEFORE the
    /// authoritative snapshot read, so an item that settles around the call
    /// is observed exactly once — terminal-before-subscribe shows up in the
    /// snapshot, terminal-after-subscribe shows up on the stream.
    func waitForCompletion(of id: QueueItem.ID) async throws -> Result<Void, Error> {
        // The broadcaster buffers events yielded after this point.
        let stream = eventSink.events

        // Fast path: the engine checks current state first (its own
        // `waitForCompletion` does the same) — an item that settled before
        // this call resolves without registering a wait.
        let snapshot = try await snapshot()
        if let state = Self.terminalOutcome(of: id, in: snapshot) {
            return state
        }

        // Wait on the gRPC queue event stream for the item's terminal
        // event, bounded like the XPC transport it replaces (a wait that
        // outlives the bound throws the same timeout shape; the item is
        // left untouched — the WAIT is bounded, not the work).
        do {
            return try await withThrowingTaskGroup(of: Result<Void, Error>.self) { group in
                group.addTask {
                    for await event in stream {
                        guard Self.isTerminal(event, for: id) else { continue }
                        return Self.outcome(of: event)
                    }
                    // The stream ended without a terminal event (endpoint
                    // teardown): keep waiting is impossible — the bounded
                    // race below resolves the wait.
                    return .failure(QueueItemCompletionError(
                        message: "Queue event stream ended before \(id.rawValue) completed"))
                }
                group.addTask {
                    try await Task.sleep(for: self.completionWaitBound)
                    throw DaemonXPCError.timeout
                }
                let first = try await group.next()
                group.cancelAll()
                // A cancelled caller must see CancellationError, not a
                // synthetic failure result: the stream-consumption child can
                // win the race with a plain end when cancellation lands.
                try Task.checkCancellation()
                guard let outcome = first else {
                    throw DaemonXPCError.unexpectedReply
                }
                return outcome
            }
        } catch let error as DaemonXPCError {
            DebugLog.ingest("GRPCQueueEngineProxy.waitForCompletion transport failed for \(id.rawValue): \(error.localizedDescription)")
            throw error
        }
    }

    /// The item's outcome if the snapshot already shows it terminal.
    private static func terminalOutcome(
        of id: QueueItem.ID, in snapshot: QueueSnapshot
    ) -> Result<Void, Error>? {
        let item = (snapshot.activeItems + snapshot.recentItems).first { $0.id == id }
        switch item?.state {
        case .completed:
            return .success(())
        case .failed:
            return .failure(QueueItemCompletionError(
                message: item?.error ?? "Queue item did not complete"))
        case .cancelled:
            return .failure(QueueItemCompletionError(
                message: CancellationError().localizedDescription))
        case .queued, .running, .none:
            return nil
        }
    }

    /// Whether one queue event is this item's terminal settlement.
    private static func isTerminal(_ event: QueueEvent, for id: QueueItem.ID) -> Bool {
        switch event {
        case .completed(let item), .failed(let item, _), .cancelled(let item):
            return item.id == id
        case .enqueued, .started, .reordered, .progress, .transcript, .usage,
             .liveUsage, .runPaths, .runStateChanged, .pendingPermission,
             .reportUpdated, .reportUnavailable:
            return false
        }
    }

    /// The payload translation for a terminal event (matches the XPC
    /// `QueueCompletionPayload` semantics).
    private static func outcome(of event: QueueEvent) -> Result<Void, Error> {
        switch event {
        case .completed:
            return .success(())
        case .failed(_, let error):
            return .failure(QueueItemCompletionError(message: error))
        case .cancelled:
            return .failure(QueueItemCompletionError(
                message: CancellationError().localizedDescription))
        case .enqueued, .started, .reordered, .progress, .transcript, .usage,
             .liveUsage, .runPaths, .runStateChanged, .pendingPermission,
             .reportUpdated, .reportUnavailable:
            return .failure(QueueItemCompletionError(message: "Queue item did not complete"))
        }
    }

    /// The deadline-explicit wait. The gRPC stream wait bounds each
    /// observation with the old XPC transport bound; for the longer speech
    /// bound this proxy keeps re-observing the item until the LOCAL deadline
    /// passes. The item is left untouched on timeout — the wait is bounded,
    /// not the work.
    func waitForCompletion(
        of id: QueueItem.ID,
        deadline: Duration
    ) async throws -> Result<Void, Error> {
        let start = ContinuousClock.now
        while true {
            let result = try await waitForCompletion(of: id)
            switch result {
            case .success:
                return .success(())
            case .failure(let error):
                // A real item failure (enqueue-time rejection, worker error)
                // ends the wait; only the daemon-side WAIT timeout keeps
                // polling within the caller's bound.
                if ContinuousClock.now - start >= deadline {
                    return .failure(error)
                }
                // Re-observe after a short, bounded interval.
                try await Task.sleep(for: .seconds(2))
                if ContinuousClock.now - start >= deadline {
                    return .failure(QueueEngineCompletionWaitError.timeout(itemID: id))
                }
            }
        }
    }

    func loadTranscript(for itemID: QueueItem.ID) async throws -> [ChatTranscriptItem] {
        do {
            return try await queueCommands.loadTranscript(for: itemID)
        } catch {
            DebugLog.ingest("GRPCQueueEngineProxy.loadTranscript failed for \(itemID.rawValue): \(error.localizedDescription)")
            throw error
        }
    }

    func loadAllActivitySnapshots() async throws -> [QueueItem.ID: QueueEngine.ActivitySnapshot] {
        do {
            return try await queueCommands.loadAllActivitySnapshots()
        } catch {
            DebugLog.ingest("GRPCQueueEngineProxy.loadAllActivitySnapshots failed: \(error.localizedDescription)")
            throw error
        }
    }

    // MARK: - Durable attempt reports

    /// Report loading fails SOFTLY at the process boundary: a transport
    /// failure (including an older daemon without the reporting selectors,
    /// which surfaces as the 30s transport timeout) becomes an explicit
    /// `.unavailable` result — never a thrown error — so consumers keep
    /// lifecycle rows and label report-backed search unavailable.
    func loadQueueReport(for itemID: QueueItem.ID) async -> QueueReportLoadResult {
        do {
            return try await queueCommands.loadQueueReport(for: itemID)
        } catch {
            DebugLog.ingest("GRPCQueueEngineProxy.loadQueueReport unavailable for \(itemID.rawValue): \(error.localizedDescription)")
            return .unavailable(reason: error.localizedDescription)
        }
    }

    func loadQueueReportSummaries(for itemIDs: [QueueItem.ID]) async -> QueueReportSummariesResult {
        do {
            return try await queueCommands.loadQueueReportSummaries(for: itemIDs)
        } catch {
            DebugLog.ingest("GRPCQueueEngineProxy.loadQueueReportSummaries unavailable for \(itemIDs.count) item(s): \(error.localizedDescription)")
            return .unavailable(reason: error.localizedDescription)
        }
    }
}
#endif
