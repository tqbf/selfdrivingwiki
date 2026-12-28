#if os(macOS)
import Foundation
import WikiCtlCore
import WikiFSCore
import WikiFSEngine

/// The app's queue/chat event receiver. Events arrive over the daemon's
/// gRPC `SubscribeEvents` stream (families QUEUE and CHAT) via
/// ``GRPCQueueEventFeed``; `attach(_:)` starts the feed and pumps its
/// decoded events into this sink's streams:
/// - **Queue events** → a local `AsyncStream<QueueEvent>` for
///   `QueueActivityTracker` / `OperationNotifier`.
/// - **Chat updates** → a local `AsyncStream<(chatID, update)>` for
///   per-chat `RemoteChatSession` demux.
///
/// The feed owns reconnect/resubscribe (bounded backoff; session
/// re-admission through `GRPCQueueSession`) and the app reconciles missed
/// events through the authoritative snapshot (the tracker's watchdog), the
/// queue/chat families' documented resync contract.
///
/// RC7: uses a `QueueEventBroadcaster` for queue events (multicast to all
/// subscribers — Tracker, MenuBar, Notifier) and its own `AsyncStream` for
/// chat updates.
///
/// Sendable: the mutable state (`feed`, `feedPumps`) is NSLock-guarded; the
/// chat continuation and broadcaster are `let` and internally synchronized.
// swiftlint:disable:next unchecked_sendable
final class DaemonQueueEventSink: @unchecked Sendable {
    private let broadcaster = QueueEventBroadcaster()

    private let chatContinuation: AsyncStream<(ChatID, ChatSyncUpdate)>.Continuation
    private let chatStream: AsyncStream<(ChatID, ChatSyncUpdate)>

    private let lock = NSLock()
    private var feedPumps: [Task<Void, Never>] = []
    private var feed: GRPCQueueEventFeed?

    init() {
        let chatComponents = Self.makeChatStream()
        self.chatStream = chatComponents.stream
        self.chatContinuation = chatComponents.continuation
    }

    private static func makeChatStream() -> (
        stream: AsyncStream<(ChatID, ChatSyncUpdate)>,
        continuation: AsyncStream<(ChatID, ChatSyncUpdate)>.Continuation
    ) {
        var continuation: AsyncStream<(ChatID, ChatSyncUpdate)>.Continuation?
        let stream = AsyncStream<(ChatID, ChatSyncUpdate)> { continuation = $0 }
        guard let continuation else {
            preconditionFailure("AsyncStream must synchronously provide its continuation.")
        }
        return (stream, continuation)
    }

    deinit {
        broadcaster.finish()
        chatContinuation.finish()
        for pump in lock.withLock({ feedPumps }) {
            pump.cancel()
        }
    }

    var events: AsyncStream<QueueEvent> { broadcaster.subscribe() }

    /// Chat updates from the daemon, demuxed by chatID. The app's chat
    /// session registry subscribes and routes each update to the matching
    /// `RemoteChatSession.ingest(_:)`.
    var chatEnvelopes: AsyncStream<(ChatID, ChatSyncUpdate)> { chatStream }

    /// Start consuming the daemon's queue and chat gRPC event families into
    /// this sink. Idempotent; a later `attach` on an already-attached sink
    /// is ignored (one live feed per sink, one sink per daemon endpoint).
    func attach(_ feed: GRPCQueueEventFeed) {
        lock.lock()
        guard self.feed == nil else {
            lock.unlock()
            return
        }
        self.feed = feed
        let queuePump = Task { [weak self] in
            for await event in feed.queueEvents {
                self?.ingest(queueEvent: event)
            }
        }
        let chatPump = Task { [weak self] in
            for await (chatID, update) in feed.chatUpdates {
                self?.ingest(chatID: chatID, update: update)
            }
        }
        feedPumps = [queuePump, chatPump]
        feed.start()
        lock.unlock()
    }

    /// One decoded queue event from the daemon's QUEUE family.
    func ingest(queueEvent: QueueEvent) {
        broadcaster.yield(queueEvent)
    }

    /// One decoded chat sync update from the daemon's CHAT family.
    func ingest(chatID: ChatID, update: ChatSyncUpdate) {
        chatContinuation.yield((chatID, update))
    }
}
#endif
