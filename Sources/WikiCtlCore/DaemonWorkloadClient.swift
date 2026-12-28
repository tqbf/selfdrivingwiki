#if os(macOS)
import Foundation
import WikiFSCore
import WikiDaemonContract
#if canImport(WikiFSEngine)
import WikiFSEngine
#endif
/// Errors from daemon workload calls.
public enum DaemonXPCError: Error, LocalizedError {
    case timeout
    case failure(String)
    case unexpectedReply

    public var errorDescription: String? {
        switch self {
        case .timeout:
            return "Daemon XPC call timed out"
        case .failure(let msg):
            return msg
        case .unexpectedReply:
            return "Unexpected reply from daemon"
        }
    }
}

/// Async wrappers over the daemon's queue workload surface, for the
/// standalone CLI (`wikictl`). Every call travels as a versioned domain
/// envelope over the daemon's local socket. The app does not use this type —
/// its queue, chat, store, search, and event workloads ride the daemon's
/// gRPC endpoint (see `plans/app-daemon-wire-contract.md`).
///
/// The former XPC backend was removed with the dead XPC workload surface:
/// the remaining XPC selectors carry admission and the signed-extractor
/// probe only; the app's health check probes the admitted gRPC path.
///
/// See `plans/cli-domain-commands.md` Phase 1 and `plans/daemon-workloads.md`.
public final class DaemonWorkloadClient: @unchecked Sendable {

    /// Production bound for one daemon round trip. Every workload call
    /// waits at most this long for its reply — see ``withTimeout``.
    public static let defaultTimeout: TimeInterval = 30

    private let socket: DaemonDomainSocketClient
    private let timeout: TimeInterval

    /// Socket-backed client for the standalone CLI: the queue verbs travel as
    /// versioned domain envelopes over the daemon's local socket. Throws
    /// eagerly when the container's socket path cannot fit `sockaddr_un`.
    public convenience init(
        socketContainerDirectory: URL,
        timeout: TimeInterval = DaemonWorkloadClient.defaultTimeout
    ) throws {
        self.init(
            socket: try DaemonDomainSocketClient(
                containerDirectory: socketContainerDirectory,
                timeout: timeout),
            timeout: timeout)
    }

    /// Socket-backed client bound to an ALREADY-CONFIGURED domain client —
    /// the scoped-run shape (§7): the endpoint + v2 authorization come from
    /// `DaemonScopedRunEnvironment.domainSocketClient`, so queue verbs ride
    /// the run endpoint instead of the ordinary socket.
    public init(
        socket: DaemonDomainSocketClient,
        timeout: TimeInterval = DaemonWorkloadClient.defaultTimeout
    ) {
        self.socket = socket
        self.timeout = timeout
    }

    // MARK: - Timeout helper

    private func withTimeout<T: Sendable>(
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let bound = timeout
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: .seconds(bound))
                throw DaemonXPCError.timeout
            }
            guard let result = try await group.next() else {
                throw DaemonXPCError.unexpectedReply
            }
            group.cancelAll()
            return result
        }
    }

    // MARK: - Socket queue leg

    /// One queue-family round trip over the domain envelope; returns the
    /// queue-envelope bytes (the daemon's `QueueRPCEnvelope` payload is
    /// carried unchanged, so the queue error taxonomy stays intact).
    private func queueSocketData(
        _ client: DaemonDomainSocketClient,
        operation: String,
        payload: Data?
    ) async throws -> Data {
        let reply = try await client.send(family: .queue, operation: operation, payload: payload)
        guard let data = reply.payload else {
            throw DaemonXPCError.unexpectedReply
        }
        return data
    }

    // MARK: - Queue envelope

    private func decodeQueuePayload<Payload: Codable & Sendable>(
        _ payloadType: Payload.Type,
        from data: Data
    ) throws -> Payload {
        do {
            let envelope = try QueueRPCWire.decode(payloadType, from: data)
            return try envelope.requirePayload()
        } catch let error as QueueRPCError {
            throw error
        } catch {
            throw DaemonXPCError.unexpectedReply
        }
    }

    // MARK: - Queue snapshot

    /// Fetch the daemon's queue snapshot (JSON-encoded `QueueSnapshot`).
    /// `wikictl queue status` renders per-lane truth from it.
    public func queueSnapshot() async throws -> QueueSnapshot {
        let data = try await withTimeout {
            try await self.queueSocketData(
                self.socket,
                operation: DaemonDomainOperation.Queue.queueSnapshot,
                payload: nil)
        }
        let payload = try decodeQueuePayload(QueueDataPayload.self, from: data)
        do {
            return try JSONDecoder().decode(QueueSnapshot.self, from: payload.data)
        } catch {
            throw DaemonXPCError.unexpectedReply
        }
    }

    // MARK: - Enqueue / lane controls

    /// Enqueue a queue item. Returns the assigned item ID.
    @discardableResult
    public func enqueue(_ request: QueueItemRequest) async throws -> QueueItem.ID {
        let requestData = try JSONEncoder().encode(request)
        let replyData = try await withTimeout {
            try await self.queueSocketData(
                self.socket,
                operation: DaemonDomainOperation.Queue.enqueueItem,
                payload: requestData)
        }
        let payload = try decodeQueuePayload(QueueItemIDPayload.self, from: replyData)
        return QueueItemID(rawValue: payload.itemID)
    }

    /// One lane-control verb (`pause`/`resume`/`halt`). The socket leg
    /// carries the queue string in a `DaemonQueueControlRequest` payload and
    /// answers with the unchanged `QueueRPCEnvelope<QueueVoidPayload>` bytes.
    private func laneControl(
        _ operation: String,
        queue: QueueKind
    ) async throws {
        let payload = try JSONEncoder().encode(DaemonQueueControlRequest(queue: queue.rawValue))
        let data = try await withTimeout {
            try await self.queueSocketData(self.socket, operation: operation, payload: payload)
        }
        _ = try decodeQueuePayload(QueueVoidPayload.self, from: data)
    }

    /// Pause a queue (stop dispatching new items).
    public func pause(_ queue: QueueKind) async throws {
        try await laneControl(DaemonDomainOperation.Queue.pauseQueue, queue: queue)
    }

    /// Resume a queue (restart dispatch).
    public func resume(_ queue: QueueKind) async throws {
        try await laneControl(DaemonDomainOperation.Queue.resumeQueue, queue: queue)
    }

    /// Halt a queue (pause + cancel all in-flight items for this queue kind).
    public func halt(_ queue: QueueKind) async throws {
        try await laneControl(DaemonDomainOperation.Queue.haltQueue, queue: queue)
    }

    // MARK: - Item state / transcribe preflight

    /// One SHORT item-state snapshot for a polling completion wait (Phase 5 of
    /// plans/cli-domain-commands.md). The CLI loops on this — sleep between
    /// calls — so no single connection stays open for a hours-long speech job
    /// and each round trip is bounded by the standard per-call deadline.
    public func queueItemState(
        of id: QueueItem.ID
    ) async throws -> (state: String, error: String?) {
        let data = try await withTimeout {
            try await self.queueSocketData(
                self.socket,
                operation: DaemonDomainOperation.Queue.queueItemState,
                payload: try JSONEncoder().encode(DaemonQueueItemStateRequest(
                    itemID: id.rawValue)))
        }
        // The state snapshot crosses as PLAIN JSON (the queueWikiItems
        // convention), not inside a QueueRPCEnvelope.
        let reply: DaemonQueueItemStateReply
        do {
            reply = try JSONDecoder().decode(DaemonQueueItemStateReply.self, from: data)
        } catch {
            throw DaemonXPCError.unexpectedReply
        }
        return (state: reply.state, error: reply.error)
    }

    /// The transcribe enqueue preflight (Phase 5): is this source a YouTube
    /// video in the given wiki? The check reads the wiki store DAEMON-side
    /// through its prepared services — the CLI never opens the database, and
    /// a wrong-source mistake fails before anything is enqueued.
    public func transcribePreflight(
        wikiID: WikiID,
        sourceID: SourceID
    ) async throws -> Bool {
        let data = try await withTimeout {
            try await self.queueSocketData(
                self.socket,
                operation: DaemonDomainOperation.Queue.transcribePreflight,
                payload: try JSONEncoder().encode(DaemonTranscribePreflightRequest(
                    wikiID: wikiID.rawValue,
                    sourceID: sourceID.rawValue)))
        }
        let reply: DaemonTranscribePreflightReply
        do {
            reply = try JSONDecoder().decode(DaemonTranscribePreflightReply.self, from: data)
        } catch {
            throw DaemonXPCError.unexpectedReply
        }
        return reply.inScope
    }
}
#endif
