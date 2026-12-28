#if os(macOS)
import Foundation
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiFSCore
import WikiFSEngine

// Proto-frame decode for the queue and chat event families. The frames
// mirror the XPC `QueueEventEnvelope` firehose grammar field-for-field, so
// the app decodes a gRPC frame by rebuilding the SAME envelope the XPC path
// delivered and running it through the SAME `toQueueEvent()` /
// `ChatSyncUpdateEnvelope.decodeData` paths — one decode grammar, two
// transports, and the XPC-envelope fixtures pin the behavior.

extension AppDaemonQueueEvent {
    /// The XPC envelope this frame mirrors. `nil` when the frame carries a
    /// payload the envelope grammar cannot express (a daemon bug — the
    /// consumer drops it after logging, the XPC decode-miss behavior).
    func toQueueEventEnvelope() -> QueueEventEnvelope? {
        let kind: QueueEventEnvelope.Kind
        switch self.kind {
        case .enqueued: kind = .enqueued
        case .started: kind = .started
        case .completed: kind = .completed
        case .failed: kind = .failed
        case .cancelled: kind = .cancelled
        case .reordered: kind = .reordered
        case .progress: kind = .progress
        case .transcript: kind = .transcript
        case .usage: kind = .usage
        case .liveUsage: kind = .liveUsage
        case .runPaths: kind = .runPaths
        case .runStateChanged: kind = .runStateChanged
        case .pendingPermission: kind = .pendingPermission
        case .reportUpdated: kind = .reportUpdated
        case .reportUnavailable: kind = .reportUnavailable
        case .unspecified, .UNRECOGNIZED:
            return nil
        }

        let itemID = itemID.isEmpty ? nil : QueueItem.ID(rawValue: itemID)
        var item: QueueItem?
        if !itemJson.isEmpty {
            guard let decoded = DebugLog.trying("decode gRPC queue item", operation: { try JSONDecoder().decode(QueueItem.self, from: itemJson) }) else {
                return nil
            }
            item = decoded
        }
        let transcriptUpdateData = transcriptUpdateJson.isEmpty ? nil : transcriptUpdateJson
        let usageData = usageJson.isEmpty ? nil : usageJson
        let reportData = reportJson.isEmpty ? nil : reportJson

        return QueueEventEnvelope(
            kind: kind,
            item: item,
            itemID: itemID,
            error: error.isEmpty ? nil : error,
            line: line.isEmpty ? nil : line,
            transcriptUpdateData: transcriptUpdateData,
            usageData: usageData,
            logURL: logURL.isEmpty ? nil : URL(string: logURL),
            debugURL: debugURL.isEmpty ? nil : URL(string: debugURL),
            queue: queueKind.isEmpty ? nil : QueueKind(rawValue: queueKind),
            runState: runState.isEmpty ? nil : QueueRunState(rawValue: runState),
            pendingPermissionJSON: pendingPermissionJson.isEmpty ? nil : pendingPermissionJson,
            reportData: reportData)
    }

    /// The domain `QueueEvent` this frame decodes to (nil for chat kinds and
    /// undecodable payloads — the consumer drops those after logging).
    func toDomainQueueEvent() -> QueueEvent? {
        guard let envelope = toQueueEventEnvelope() else { return nil }
        return envelope.toQueueEvent()
    }
}

extension AppDaemonChatEvent {
    /// The demux key + decoded sync update this frame carries. `nil` when
    /// the payload is not a decodable versioned `ChatSyncUpdateEnvelope`.
    func toChatSyncUpdate() -> (chatID: ChatID, update: ChatSyncUpdate)? {
        guard !chatID.isEmpty else { return nil }
        let chatID = ChatID(rawValue: self.chatID)
        do {
            let update = try ChatSyncUpdateEnvelope.decodeData(syncUpdateData)
            return (chatID, update)
        } catch {
            DebugLog.agent("GRPCQueueEventFeed rejected malformed chat sync update chat=\(chatID.rawValue): \(error)")
            return nil
        }
    }
}

/// The app's live queue+chat event feed over the daemon's gRPC
/// `SubscribeEvents` stream (replaces the XPC firehose registration).
///
/// Reconnect contract (the gRPC mirror of the XPC path's sink
/// re-registration on interruption):
/// - A stream that ends (revocation/shutdown sentinel) or fails typed
///   (`resyncRequired` on overflow, epoch change, daemon restart) is
///   re-subscribed after a bounded backoff. A session rejection (the daemon
///   revoked this admission) re-bootstraps the whole session first — the
///   same seam `GRPCQueueSession` gives every queue command.
/// - Events published while the stream is down are NOT replayed (the queue
///   and chat families have no replay). The subscriber re-reads the
///   authoritative state after every reconnect — the queue UI's snapshot
///   watchdog (`QueueActivityTracker.startSnapshotWatchdog`) is exactly
///   that re-read — so a missed event costs one idempotent reconcile, never
///   a stale view.
/// - Cancellation (endpoint teardown) ends the feed cleanly.
///
/// Sendable: the mutable state (`tasks`) is NSLock-guarded; the continuations
/// and the session handle are `let`, and AsyncStream continuations are
/// internally synchronized.
// swiftlint:disable:next unchecked_sendable
public final class GRPCQueueEventFeed: @unchecked Sendable {
    /// Bounded reconnect backoff: a down daemon is re-probed every second,
    /// capped so a long outage cannot spin.
    private static let reconnectInterval: Duration = .seconds(1)

    private let session: GRPCQueueSession
    private let lock = NSLock()
    private var tasks: [Task<Void, Never>] = []

    private let queueContinuation: AsyncStream<QueueEvent>.Continuation
    /// Decoded queue events, in delivery order. Consumed by the app's
    /// `DaemonQueueEventSink` (which multicasts to the queue UI).
    public let queueEvents: AsyncStream<QueueEvent>

    private let chatContinuation: AsyncStream<(ChatID, ChatSyncUpdate)>.Continuation
    /// Decoded chat sync updates, demuxed by chat id at the sink.
    public let chatUpdates: AsyncStream<(ChatID, ChatSyncUpdate)>

    public init(session: GRPCQueueSession) {
        self.session = session
        let queueComponents = AsyncStream<QueueEvent>.makeStream(bufferingPolicy: .bufferingNewest(256))
        self.queueEvents = queueComponents.stream
        self.queueContinuation = queueComponents.continuation
        let chatComponents = AsyncStream<(ChatID, ChatSyncUpdate)>.makeStream(bufferingPolicy: .bufferingNewest(256))
        self.chatUpdates = chatComponents.stream
        self.chatContinuation = chatComponents.continuation
    }

    deinit {
        stop()
    }

    /// Start (or restart) the two family consume loops. Idempotent: a feed
    /// whose loops are already running is left alone.
    public func start() {
        lock.lock()
        guard tasks.isEmpty else {
            lock.unlock()
            return
        }
        let queueTask = Task<Void, Never> { [weak self] in
            await self?.consume(isChat: false)
        }
        let chatTask = Task<Void, Never> { [weak self] in
            await self?.consume(isChat: true)
        }
        tasks = [queueTask, chatTask]
        lock.unlock()
    }

    /// Cancel the consume loops and finish the streams. Safe to call twice.
    public func stop() {
        let running = lock.withLock {
            let running = tasks
            tasks = []
            return running
        }
        for task in running {
            task.cancel()
        }
        queueContinuation.finish()
        chatContinuation.finish()
    }

    /// One family's reconnecting consume loop.
    private func consume(isChat: Bool) async {
        while !Task.isCancelled {
            do {
                if isChat {
                    let stream = try await session.call { $0.subscribeChatEvents() }
                    for try await event in stream {
                        if let update = event.toChatSyncUpdate() {
                            chatContinuation.yield(update)
                        }
                    }
                } else {
                    let stream = try await session.call { $0.subscribeQueueEvents() }
                    for try await event in stream {
                        if let queueEvent = event.toDomainQueueEvent() {
                            queueContinuation.yield(queueEvent)
                        } else {
                            DebugLog.ingest("GRPCQueueEventFeed dropped undecodable queue frame kind=\(event.kind.rawValue)")
                        }
                    }
                }
                // Plain end: revocation or daemon shutdown. Re-subscribe —
                // `GRPCQueueSession.call` re-bootstraps the admission when
                // the daemon has replaced its sessions.
                DebugLog.ingest("GRPCQueueEventFeed: \(isChat ? "chat" : "queue") stream ended — resubscribing")
            } catch is CancellationError {
                return
            } catch {
                // Typed failures (resyncRequired, unauthenticated, transport)
                // all land here: log and re-subscribe after the bounded
                // backoff. The authoritative-state re-read is the snapshot
                // watchdog's job; no event is invented here. The full
                // description (not just localized) keeps the typed code and
                // message visible — the re-admission decision depends on it.
                DebugLog.ingest("GRPCQueueEventFeed: \(isChat ? "chat" : "queue") stream failed: \(String(describing: error))")
                // A session rejection surfaced from the stream consumption
                // (outside `call`'s catch) — force the re-admission so the
                // next subscribe does not retry the revoked session forever.
                if let failure = error as? AppDaemonFailure,
                   failure.isDaemonSessionRejection {
                    await session.reAdmitAfterStreamRejection()
                }
            }
            do {
                try await Task.sleep(for: Self.reconnectInterval)
            } catch {
                return // cancelled during the backoff
            }
        }
    }
}
#endif
