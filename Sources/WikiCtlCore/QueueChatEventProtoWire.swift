#if os(macOS)
import Foundation
import WikiDaemonGRPCContract
import WikiFSCore
import WikiFSEngine

// The gRPC arm of the daemon's queue/chat event forwarding, shared by both
// ends: `WikiDaemon.pushQueueEvent` / `pushChatEnvelope` build these proto
// frames from the SAME `QueueEventEnvelope` the XPC firehose ships, and the
// app's tests pin the round trip against the XPC envelope fixtures. The
// scalar identity fields map field-for-field, and the structured payloads
// ride as the SAME JSON/versioned bytes the XPC envelope carries
// (`QueueItem` JSON, `QueueTranscriptUpdate` JSON, `SessionUsage` JSON,
// `QueueAttemptReport` JSON, `ChatSyncUpdateEnvelope` bytes) — one decode
// grammar, two transports.

extension AppDaemonQueueEvent {
    /// The proto QUEUE-family frame for one XPC queue envelope. `nil` for
    /// the chat kinds (the caller routes those to the CHAT family) and for
    /// legacy chat kinds (never leave the daemon anyway).
    public init?(envelope: QueueEventEnvelope) {
        let kind: Kind
        switch envelope.kind {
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
        case .chatSyncUpdate, .chatEvent, .chatState, .chatAcpSessionId, .chatPendingPermission:
            return nil
        }

        // Item kinds carry the item on `item` (the itemID field is nil
        // there — see `QueueEventEnvelope.init(from:)`); id kinds carry it
        // on `itemID`.
        let itemID = envelope.itemID?.rawValue ?? envelope.item?.id.rawValue ?? ""

        self.init()
        self.kind = kind
        self.itemID = itemID
        self.error = envelope.error ?? ""
        self.line = envelope.line ?? ""
        if let item = envelope.item {
            do {
                self.itemJson = try JSONEncoder().encode(item)
            } catch {
                // A queue event whose item cannot be re-encoded is dropped
                // (the frame would fail the app's decode anyway); the XPC
                // envelope encode would have failed the same way.
                DebugLog.store("wikid: queue event item encode failed for \(itemID): \(error)")
            }
        }
        if let transcriptUpdateData = envelope.transcriptUpdateData {
            self.transcriptUpdateJson = transcriptUpdateData
        }
        if let usageData = envelope.usageData {
            self.usageJson = usageData
        }
        if let reportData = envelope.reportData {
            self.reportJson = reportData
        }
        if let logURL = envelope.logURL {
            self.logURL = logURL.absoluteString
        }
        if let debugURL = envelope.debugURL {
            self.debugURL = debugURL.absoluteString
        }
        if let queue = envelope.queue {
            self.queueKind = queue.rawValue
        }
        if let runState = envelope.runState {
            self.runState = runState.rawValue
        }
        if let pendingPermissionJSON = envelope.pendingPermissionJSON {
            self.pendingPermissionJson = pendingPermissionJSON
        }
    }
}

extension AppDaemonChatEvent {
    /// The proto CHAT-family frame for one XPC chat envelope. The daemon
    /// serves only the versioned `chatSyncUpdate` kind; anything else is a
    /// daemon-side bug and is dropped after logging (matching the app
    /// transport boundary).
    public init?(envelope: QueueEventEnvelope) {
        guard envelope.kind == .chatSyncUpdate else {
            DebugLog.store("wikid: chat envelope kind=\(envelope.kind.rawValue) is not servable over gRPC (drop)")
            return nil
        }
        guard let chatID = envelope.chatID else {
            DebugLog.store("wikid: chat envelope without chatID (drop)")
            return nil
        }
        self.init()
        self.chatID = chatID.rawValue
        syncUpdateData = envelope.chatStateData ?? Data()
    }
}
#endif
