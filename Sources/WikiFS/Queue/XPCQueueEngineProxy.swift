#if os(macOS)
import Foundation
import WikiFSCore
import WikiCtlCore
import WikiFSEngine

/// A `QueueEngineClient` that proxies ALL 15 methods to the daemon's
/// `QueueEngine` via XPC. This is the Phase A+B pure pass-through — the app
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
/// Error visibility: no call swallows XPC failures silently. Every `try?`
/// that previously fell back to an empty/default value is now a `do/catch`
/// that logs the failure via `DebugLog.ingest` before returning the fallback,
/// so a daemon-side error (timeout, connection drop, decode failure) is always
/// visible in Console.app instead of looking like an empty queue (#867).
final class XPCQueueEngineProxy: QueueEngineClient {
    private let workloadClient: DaemonWorkloadClient
    private let eventSink: DaemonQueueEventSink
    private let queueCommands: GRPCQueueCommandClient

    init(workloadClient: DaemonWorkloadClient, eventSink: DaemonQueueEventSink, queueCommands: GRPCQueueCommandClient) {
        self.queueCommands = queueCommands
        self.workloadClient = workloadClient
        self.eventSink = eventSink
    }

    var events: AsyncStream<QueueEvent> { eventSink.events }

    @discardableResult
    func enqueue(_ request: QueueItemRequest) async throws -> QueueItem.ID {
        try await queueCommands.enqueue(request)
    }

    func cancelItem(_ id: QueueItem.ID) async throws {
        do {
            try await queueCommands.cancelItem(id)
        } catch {
            DebugLog.ingest("XPCQueueEngineProxy.cancelItem failed for \(id.rawValue): \(error.localizedDescription)")
            throw error
        }
    }

    @discardableResult
    func cancelAllInFlight() async throws -> Int {
        do {
            // The gRPC request is wiki-scoped; the app command spans wikis.
            return try await workloadClient.cancelAllInFlight()
        } catch {
            DebugLog.ingest("XPCQueueEngineProxy.cancelAllInFlight failed: \(error.localizedDescription)")
            throw error
        }
    }

    func retryItem(_ id: QueueItem.ID) async throws {
        do {
            try await queueCommands.retryItem(id)
        } catch {
            DebugLog.ingest("XPCQueueEngineProxy.retryItem failed for \(id.rawValue): \(error.localizedDescription)")
            throw error
        }
    }

    func pause(_ queue: QueueKind) async throws {
        do {
            // The gRPC queue-kind enum does not include extraction.
            if queue == .extraction { try await workloadClient.pause(queue) }
            else { try await queueCommands.pause(queue) }
        } catch {
            DebugLog.ingest("XPCQueueEngineProxy.pause(\(queue)) failed: \(error.localizedDescription)")
            throw error
        }
    }

    func resume(_ queue: QueueKind) async throws {
        do {
            if queue == .extraction { try await workloadClient.resume(queue) }
            else { try await queueCommands.resume(queue) }
        } catch {
            DebugLog.ingest("XPCQueueEngineProxy.resume(\(queue)) failed: \(error.localizedDescription)")
            throw error
        }
    }

    func halt(_ queue: QueueKind) async throws {
        do {
            if queue == .extraction { try await workloadClient.halt(queue) }
            else { try await queueCommands.halt(queue) }
        } catch {
            DebugLog.ingest("XPCQueueEngineProxy.halt(\(queue)) failed: \(error.localizedDescription)")
            throw error
        }
    }

    func reorderItem(id: QueueItem.ID, beforeItemID: QueueItem.ID?) async throws {
        do {
            try await queueCommands.reorderItem(id: id, beforeItemID: beforeItemID)
        } catch {
            DebugLog.ingest("XPCQueueEngineProxy.reorderItem failed for \(id.rawValue): \(error.localizedDescription)")
            throw error
        }
    }

    func snapshot() async throws -> QueueSnapshot {
        do {
            return try await queueCommands.snapshot()
        } catch {
            DebugLog.ingest("XPCQueueEngineProxy.snapshot failed: \(error.localizedDescription)")
            throw error
        }
    }

    func hasActiveWork(for wikiID: WikiID) async throws -> Bool {
        do {
            return try await queueCommands.hasActiveWork(for: wikiID)
        } catch {
            DebugLog.ingest("XPCQueueEngineProxy.hasActiveWork failed for \(wikiID): \(error.localizedDescription)")
            throw error
        }
    }

    func waitForCompletion(of id: QueueItem.ID) async throws -> Result<Void, Error> {
        do {
            // The gRPC schema has no completion-wait RPC.
            let payload = try await workloadClient.waitForCompletion(of: id)
            if payload.completed { return .success(()) }
            return .failure(QueueItemCompletionError(
                message: payload.errorMessage ?? "Queue item did not complete"))
        } catch {
            DebugLog.ingest("XPCQueueEngineProxy.waitForCompletion transport failed for \(id.rawValue): \(error.localizedDescription)")
            throw error
        }
    }

    /// The deadline-explicit wait. The daemon side bounds its own wait with
    /// the caption-era bound; for the longer speech bound this proxy keeps
    /// re-observing the item until the LOCAL deadline passes. The item is
    /// left untouched on timeout — the wait is bounded, not the work.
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
            DebugLog.ingest("XPCQueueEngineProxy.loadTranscript failed for \(itemID.rawValue): \(error.localizedDescription)")
            throw error
        }
    }

    func loadAllActivitySnapshots() async throws -> [QueueItem.ID: QueueEngine.ActivitySnapshot] {
        do {
            return try await queueCommands.loadAllActivitySnapshots()
        } catch {
            DebugLog.ingest("XPCQueueEngineProxy.loadAllActivitySnapshots failed: \(error.localizedDescription)")
            throw error
        }
    }

    // MARK: - Durable attempt reports

    /// Report loading fails SOFTLY at the process boundary: a transport
    /// failure (including an older daemon without the reporting selectors,
    /// which surfaces as the 30s XPC timeout) becomes an explicit
    /// `.unavailable` result — never a thrown error — so consumers keep
    /// lifecycle rows and label report-backed search unavailable.
    func loadQueueReport(for itemID: QueueItem.ID) async -> QueueReportLoadResult {
        do {
            return try await queueCommands.loadQueueReport(for: itemID)
        } catch {
            DebugLog.ingest("XPCQueueEngineProxy.loadQueueReport unavailable for \(itemID.rawValue): \(error.localizedDescription)")
            return .unavailable(reason: error.localizedDescription)
        }
    }

    func loadQueueReportSummaries(for itemIDs: [QueueItem.ID]) async -> QueueReportSummariesResult {
        do {
            return try await queueCommands.loadQueueReportSummaries(for: itemIDs)
        } catch {
            DebugLog.ingest("XPCQueueEngineProxy.loadQueueReportSummaries unavailable for \(itemIDs.count) item(s): \(error.localizedDescription)")
            return .unavailable(reason: error.localizedDescription)
        }
    }
}
#endif
