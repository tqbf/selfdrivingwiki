import Foundation
import WikiDaemonContract
import WikiDaemonGRPC
import WikiCtlCore
import WikiDaemonGRPCContract
import WikiFSCore
#if canImport(WikiFSMLX)
import WikiFSMLX
#endif
#if canImport(WikiFSEngine)
import WikiFSEngine
#endif

/// The XPC service name — must match the bundle identifier in the wikid.xpc
/// Info.plist and `WikiDaemonConnection.serviceName` in the client. The system
/// resolves this to `Contents/XPCServices/wikid.xpc` in the app bundle and
/// launches the service on-demand when a client connects via
/// `NSXPCConnection(serviceName:)`.
///
/// Per-developer, resolved from the same sidecar/Info.plist the app reads, so
/// all three agree without anything per-user in committed source. See
/// ``WikiIdentifiers/daemonServiceID``.
let WikiDaemonServiceName = WikiIdentifiers.daemonServiceID

#if os(macOS)
#if canImport(WikiDaemonGRPC)
private func grpcStoreResult(
    _ daemon: WikiDaemon,
    session: DaemonSessionStore.SessionContext,
    wikiID: String = "",
    operation: String,
    stamp: DaemonMutationStamp? = nil,
    payload: Data? = nil
) async throws -> Data {
    let envelope = try GRPCStoreMapping.storeEnvelope(
        wikiID: wikiID, operation: operation, stamp: stamp, payload: payload)
    let reply = await daemon.storeOperationData(
        wikiID: wikiID, request: envelope, connectionID: session.connectionID)
    let domainReply = try JSONDecoder().decode(DaemonDomainReply.self, from: reply)
    guard let storeReply = domainReply.payload else {
        throw AppDaemonFailure(
            code: .storeUnexpected,
            message: domainReply.error?.message ?? "store domain reply carried no payload")
    }
    return try GRPCStoreMapping.decodedResult(from: storeReply)
}

func grpcBeginPayloadUpload(
    _ daemon: WikiDaemon, session: DaemonSessionStore.SessionContext,
    request: AppDaemonBeginPayloadUploadRequest
) async throws -> AppDaemonBeginPayloadUploadReply {
    let wikiID = try GRPCStoreMapping.stagingWikiID(request.wikiID, present: request.hasWikiID)
    let result = try await grpcStoreResult(
        daemon, session: session, wikiID: wikiID, operation: DaemonStoreOperation.payloadBegin.rawValue,
        payload: GRPCStoreMapping.stagingRequest(request))
    return try GRPCStoreMapping.beginPayloadUploadReply(result)
}

func grpcStoreMutation(
    _ daemon: WikiDaemon, session: DaemonSessionStore.SessionContext,
    request: AppDaemonStoreMutationRequest
) async throws -> AppDaemonStoreMutationReply {
    let (operation, stamp, payload) = try GRPCStoreMapping.mutationRequest(from: request)
    let result = try await grpcStoreResult(
        daemon, session: session, wikiID: request.wikiID.value, operation: operation,
        stamp: stamp, payload: payload)
    let replyArm = try GRPCStoreMapping.mutationReply(operation: operation, resultJSON: result)
    return AppDaemonStoreMutationReply.with { $0.operation = replyArm }
}
#endif

// MARK: - XPC listener delegate

final class WikiDaemonListenerDelegate: NSObject, NSXPCListenerDelegate {
    private let daemon: WikiDaemon

    init(daemon: WikiDaemon) {
        self.daemon = daemon
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        // Build the daemon-side interface with the event-sink parameter
        // declared as an interface proxy (not a serialized object). This is
        // required for bidirectional XPC: when the app calls
        // `registerEventSink(sink)`, XPC creates a proxy for `sink` on the
        // daemon side so the daemon can call `deliverEvent(_:)` back on it.
        let daemonInterface = NSXPCInterface(with: WikiDaemonProtocol.self)
        let sinkInterface = NSXPCInterface(with: WikiDaemonEventSink.self)
        daemonInterface.setInterface(
            sinkInterface,
            for: #selector(WikiDaemonProtocol.registerEventSink(_:)),
            argumentIndex: 0,
            ofReply: false
        )
        newConnection.exportedInterface = daemonInterface

        let exporter = WikiDaemonExporter(daemon: daemon)
        newConnection.exportedObject = exporter

        // #622: Use the connection's invalidation handler to unregister the
        // sink when the app disconnects. This replaces the problematic weak-ref
        // approach and ensures the strong sink proxy is cleaned up.
        newConnection.invalidationHandler = { [weak exporter] in
            exporter?.unregisterSink()
            // Slice 2 disconnect sweep: drop the staged store uploads this
            // connection keyed at payloadBegin (same cleanup site, same
            // lifecycle as the sink unregister).
            exporter?.dropStagedUploads()
            // The gRPC session bound to THIS connection dies with it
            // (plans/app-daemon-wire-contract.md): no new gRPC calls, live
            // streams terminated. Runs before the sweeps above read state.
            exporter?.revokeGRPCSession()
        }

        newConnection.resume()
        return true
    }
}

/// Bridges the `@objc WikiDaemonProtocol` (XPC requires @objc) to the pure-Swift
/// `WikiDaemon`. Each method serializes JSON `Data` over XPC.
final class WikiDaemonExporter: NSObject, WikiDaemonProtocol, @unchecked Sendable {
    private let daemon: WikiDaemon
    private let lock = NSLock()
    private var sinkID: UUID?
    /// Set by the invalidation handler BEFORE the sweeps run. The gRPC
    /// admission mint reads it under the session store's lock, so a
    /// connection that died mid-admission cannot mint an orphan session.
    private var grpcConnectionInvalidated = false
    /// The stable per-connection id the staged store uploads key to (slice
    /// 2, the sinkRegistrationID-style lock-guarded state): `storeOperation`
    /// threads it into the staging table's begin, and the connection's
    /// invalidation handler sweeps exactly this id.
    private let connectionID = UUID().uuidString

    init(daemon: WikiDaemon) {
        self.daemon = daemon
    }

    /// Unregister the sink associated with this connection. Called by the
    /// invalidation handler.
    func unregisterSink() {
        let id = lock.withLock { sinkID }
        if let id {
            daemon.unregisterEventSink(id: id)
        }
    }

    /// Drop every staged store upload this connection keyed at
    /// `payloadBegin` (the slice-2 disconnect sweep). Called by the
    /// invalidation handler beside ``unregisterSink()``.
    func dropStagedUploads() {
        daemon.dropStoreUploads(connectionID: connectionID)
    }

    /// Revoke the gRPC session bound to THIS connection (the admission path
    /// binds sessions to the XPC connection id). Idempotent. The liveness
    /// flag is set FIRST — under the same lock the admission mint reads —
    /// so an admission still in flight cannot mint after this runs.
    func revokeGRPCSession() {
        #if canImport(WikiDaemonGRPC)
        lock.lock()
        grpcConnectionInvalidated = true
        lock.unlock()
        daemon.revokeGRPCSession(connectionID: connectionID)
        #endif
    }

    #if canImport(WikiDaemonGRPC)
    /// Liveness predicate handed to the admission mint; runs under the
    /// session store's lock. Must not acquire the exporter lock.
    func grpcConnectionIsLive() -> Bool {
        !grpcConnectionInvalidated
    }
    #endif

    func listWikis(reply: @escaping (Data) -> Void) {
        reply(daemon.listWikis())
    }

    func createWiki(name: String, reply: @escaping (Data?) -> Void) {
        let replyOnce = ReplyOnceBox(reply: reply)
        Task { [daemon] in
            let task = await daemon.startCreateWikiTask(name: name)
            replyOnce.reply(await task.value)
        }
    }

    func deleteWiki(id: String, reply: @escaping (Bool) -> Void) {
        let sendableReply = SendableBoolReply(reply: reply)
        Task { [daemon] in
            let wikiID = WikiID(rawValue: id)
            sendableReply.reply(await daemon.deleteWiki(id: wikiID))
        }
    }

    func renameWiki(id: String, name: String, reply: @escaping (Bool) -> Void) {
        reply(daemon.renameWiki(id: WikiID(rawValue: id), name: name))
    }

    func resolveWiki(selector: String, reply: @escaping (Data?) -> Void) {
        reply(daemon.resolveWiki(selector: selector))
    }

    func openStore(wikiID: String, reply: @escaping (Bool) -> Void) {
        let sendableReply = SendableBoolReply(reply: reply)
        Task { [daemon] in
            let id = WikiID(rawValue: wikiID)
            sendableReply.reply(await daemon.openStore(wikiID: id))
        }
    }

    func closeStore(wikiID: String, reply: @escaping () -> Void) {
        let sendableReply = SendableVoidReply(reply: reply)
        Task { [daemon] in
            await daemon.closeStore(wikiID: WikiID(rawValue: wikiID))
            sendableReply.reply()
        }
    }

    func changeToken(wikiID: String, reply: @escaping (String) -> Void) {
        let sendableReply = SendableStringReply(reply: reply)
        Task { [daemon] in
            let id = WikiID(rawValue: wikiID)
            sendableReply.reply(await daemon.changeToken(wikiID: id))
        }
    }

    func runSignedExtractorProbe(request: Data, reply: @escaping (Data) -> Void) {
        let sendableReply = SendableDataReply(reply: reply)
        Task { [daemon] in
            sendableReply.reply(await daemon.signedExtractorProbeData(request: request))
        }
    }

    func search(request: Data, reply: @escaping (Data) -> Void) {
        let sendableReply = SendableDataReply(reply: reply)
        Task { [daemon] in
            sendableReply.reply(await daemon.searchData(request: request))
        }
    }

    func storeOperation(_ wikiID: String, request: Data, reply: @escaping (Data) -> Void) {
        let sendableReply = SendableDataReply(reply: reply)
        // Phase 2c sink correlation: THIS connection's event-sink
        // registration id rides into the daemon-scoped `sinkHandshake`, so
        // the daemon knows which exported sink to flip from buffering to
        // live (and whose pre-handshake ring to replay). Any other
        // connection's registration id never matches.
        let registrationID = lock.withLock { sinkID }
        // Slice 2: THIS connection's stable id keys the staged store
        // uploads, so the invalidation handler's sweep drops exactly them.
        let connectionID = lock.withLock { self.connectionID }
        Task { [daemon] in
            sendableReply.reply(await daemon.storeOperationData(
                wikiID: wikiID, request: request,
                sinkRegistrationID: registrationID,
                connectionID: connectionID))
        }
    }

    // MARK: - gRPC endpoint admission (plans/app-daemon-wire-contract.md)

    func grpcAdmission(request: Data, reply: @escaping (Data) -> Void) {
        let sendableReply = SendableDataReply(reply: reply)
        let connectionID = lock.withLock { self.connectionID }
        #if canImport(WikiDaemonGRPC)
        let liveness: @Sendable () -> Bool = { [weak self] in
            self?.grpcConnectionIsLive() ?? false
        }
        #else
        let liveness: @Sendable () -> Bool = { true }
        #endif
        Task { [daemon] in
            // Version check: the envelope is one int today; an unknown
            // version answers the unavailable reply rather than a guess.
            // An undecodable request IS the unknown-version case — the
            // unavailable reply is the intended handling.
            // swiftlint:disable:next silent_try_optional
            let decoded = try? JSONDecoder().decode(
                DaemonGRPCAdmissionRequest.self, from: request)
            if decoded?.version != DaemonGRPCAdmissionWire.currentVersion {
                // The unavailable envelope is fixed-shape; an encode failure
                // collapses to empty data, which the client treats as the
                // same "stay on XPC" outcome.
                // swiftlint:disable:next silent_try_optional
                let unavailable = (try? JSONEncoder().encode(DaemonGRPCAdmissionReply.unavailable())) ?? Data()
                sendableReply.reply(unavailable)
                return
            }
            sendableReply.reply(await daemon.grpcAdmissionData(
                connectionID: connectionID, connectionIsLive: liveness))
        }
    }

    // MARK: - Workload: event sink registration (Phase 0)

    func registerEventSink(_ sink: WikiDaemonEventSink) {
        // Hold the lock across registration so that if the connection's
        // invalidation handler fires concurrently, unregisterSink blocks
        // until sinkID is set — preventing an orphaned strong sink ref.
        lock.lock()
        defer { lock.unlock() }
        sinkID = daemon.registerEventSink(sink)
    }

    // MARK: - Workload: queue engine

    #if canImport(WikiFSEngine)
    func queueSnapshot(reply: @escaping (Data) -> Void) {
        queueReply(reply) { [daemon] in
            let result = try await daemon.performQueueOperation { engine in
                let snapshot = await engine.snapshot()
                return try JSONEncoder().encode(snapshot)
            }
            return result.map { QueueDataPayload(data: $0) }
        }
    }

    func enqueueItem(request: Data, reply: @escaping (Data) -> Void) {
        queueReply(reply) { [daemon] in
            let decoded: QueueItemRequest
            do {
                decoded = try JSONDecoder().decode(QueueItemRequest.self, from: request)
            } catch {
                throw QueueRPCError(code: .invalidRequest, message: "Queue request could not be decoded")
            }
            try await daemon.prepareWiki(decoded.wikiID)
            let result = try await daemon.performQueueOperation { engine in
                try await engine.enqueue(decoded)
            }
            return result.map { QueueItemIDPayload(itemID: $0.rawValue) }
        }
    }

    func cancelItem(id: String, reply: @escaping (Data) -> Void) {
        queueReply(reply) { [daemon] in
            let result = try await daemon.performQueueOperation { engine in
                await engine.cancelItem(QueueItemID(rawValue: id))
            }
            return result.map { QueueVoidPayload() }
        }
    }

    func cancelAllInFlight(reply: @escaping (Data) -> Void) {
        queueReply(reply) { [daemon] in
            let result = try await daemon.performQueueOperation { engine in
                await engine.cancelAllInFlight()
            }
            return result.map { QueueCountPayload(count: $0) }
        }
    }

    func retryItem(id: String, reply: @escaping (Data) -> Void) {
        queueReply(reply) { [daemon] in
            let result = try await daemon.performQueueOperation { engine in
                try await engine.retryItem(QueueItemID(rawValue: id))
            }
            return result.map { QueueVoidPayload() }
        }
    }

    func pauseQueue(queue: String, reply: @escaping (Data) -> Void) {
        queueControlReply(queue: queue, reply: reply) { engine, queueKind in
            await engine.pause(queueKind)
        }
    }

    func resumeQueue(queue: String, reply: @escaping (Data) -> Void) {
        queueControlReply(queue: queue, reply: reply) { engine, queueKind in
            try await engine.resume(queueKind)
        }
    }

    func haltQueue(queue: String, reply: @escaping (Data) -> Void) {
        queueControlReply(queue: queue, reply: reply) { engine, queueKind in
            await engine.halt(queueKind)
        }
    }

    func reorderItem(id: String, beforeItemID: String?, reply: @escaping (Data) -> Void) {
        queueReply(reply) { [daemon] in
            let result = try await daemon.performQueueOperation { engine in
                await engine.reorderItem(
                    id: QueueItemID(rawValue: id),
                    beforeItemID: beforeItemID.map(QueueItemID.init(rawValue:)))
            }
            return result.map { QueueVoidPayload() }
        }
    }

    func hasActiveWork(wikiID: String, reply: @escaping (Data) -> Void) {
        queueReply(reply) { [daemon] in
            let result = try await daemon.performQueueOperation { engine in
                await engine.hasActiveWork(for: WikiID(rawValue: wikiID))
            }
            return result.map { QueueBoolPayload(value: $0) }
        }
    }

    func waitForCompletion(id: String, reply: @escaping (Data) -> Void) {
        queueReply(reply) { [daemon] in
            let result = try await daemon.performQueueOperation { engine in
                await engine.waitForCompletion(of: QueueItemID(rawValue: id))
            }
            return result.map { completion in
                switch completion {
                case .success:
                    QueueCompletionPayload(completed: true)
                case .failure(let error):
                    QueueCompletionPayload(completed: false, errorMessage: error.localizedDescription)
                }
            }
        }
    }

    func loadTranscript(itemID: String, reply: @escaping (Data) -> Void) {
        queueReply(reply) { [daemon] in
            let result = try await daemon.performQueueOperation { engine in
                let items = await engine.loadTranscript(for: QueueItemID(rawValue: itemID))
                return try JSONEncoder().encode(items)
            }
            return result.map { QueueDataPayload(data: $0) }
        }
    }

    func loadAllActivitySnapshots(reply: @escaping (Data) -> Void) {
        queueReply(reply) { [daemon] in
            let result = try await daemon.performQueueOperation { engine in
                let snapshots = await engine.loadAllActivitySnapshots()
                var payload: [String: QueueEngine.ActivitySnapshotData] = [:]
                for (id, snapshot) in snapshots {
                    payload[id.rawValue] = QueueEngine.ActivitySnapshotData(from: snapshot)
                }
                return try JSONEncoder().encode(payload)
            }
            return result.map { QueueDataPayload(data: $0) }
        }
    }

    func loadQueueReport(itemID: String, reply: @escaping (Data) -> Void) {
        queueReply(reply) { [daemon] in
            let result = try await daemon.performQueueOperation { engine in
                let loadResult = await engine.loadQueueReport(for: QueueItemID(rawValue: itemID))
                return try JSONEncoder().encode(loadResult)
            }
            return result.map { QueueDataPayload(data: $0) }
        }
    }

    func loadQueueReportSummaries(itemIDs: Data, reply: @escaping (Data) -> Void) {
        queueReply(reply) { [daemon] in
            let result = try await daemon.performQueueOperation { engine in
                let rawIDs = try JSONDecoder().decode([String].self, from: itemIDs)
                let summaries = await engine.loadQueueReportSummaries(
                    for: rawIDs.map { QueueItemID(rawValue: $0) })
                return try JSONEncoder().encode(summaries)
            }
            return result.map { QueueDataPayload(data: $0) }
        }
    }

    func queueOwnershipStatus(reply: @escaping (Data) -> Void) {
        let sendableReply = SendableDataReply(reply: reply)
        Task { [daemon] in
            let status = await daemon.queueHostStatus()
            let payload = QueueOwnershipStatusPayload(
                epoch: status.epoch,
                hostState: status.hostState)
            sendableReply.reply(Self.encodeQueueEnvelope(
                .success(payload, epoch: status.epoch, hostState: status.hostState)))
        }
    }

    func relinquishQueue(request: Data, reply: @escaping (Data) -> Void) {
        let sendableReply = SendableDataReply(reply: reply)
        Task { [daemon] in
            do {
                let envelope = try QueueRPCWire.decode(
                    QueueRelinquishmentRequest.self,
                    from: request)
                let decoded = try envelope.requirePayload()
                guard envelope.ownershipEpoch == decoded.expectedEpoch else {
                    throw QueueRPCError(
                        code: .invalidEnvelope,
                        message: "Queue relinquishment request epoch mismatch")
                }
                let success = try await daemon.relinquishQueue(expectedEpoch: decoded.expectedEpoch)
                sendableReply.reply(Self.encodeQueueEnvelope(
                    .success(success, epoch: success.completedEpoch, hostState: .relinquished)))
            } catch {
                let status = await daemon.queueHostStatus()
                let envelope = QueueRPCEnvelope<QueueRelinquishmentSuccess>.failure(
                    Self.queueRPCError(from: error),
                    epoch: status.epoch,
                    hostState: status.hostState)
                sendableReply.reply(Self.encodeQueueEnvelope(envelope))
            }
        }
    }

    private func queueControlReply(
        queue: String,
        reply: @escaping (Data) -> Void,
        operation: @escaping @Sendable (QueueEngine, QueueKind) async throws -> Void
    ) {
        queueReply(reply) { [daemon] in
            guard let queueKind = QueueKind(rawValue: queue)?.canonical else {
                throw QueueRPCError(code: .invalidRequest, message: "Unknown queue kind: \(queue)")
            }
            let result = try await daemon.performQueueOperation { engine in
                try await operation(engine, queueKind)
            }
            return result.map { QueueVoidPayload() }
        }
    }

    private func queueReply<Payload: Codable & Sendable>(
        _ reply: @escaping (Data) -> Void,
        operation: @escaping @Sendable () async throws -> DaemonQueueOperationResult<Payload>
    ) {
        let sendableReply = SendableDataReply(reply: reply)
        Task { [daemon] in
            do {
                let result = try await operation()
                sendableReply.reply(Self.encodeQueueEnvelope(
                    .success(result.value, epoch: result.epoch, hostState: result.hostState)))
            } catch {
                // Record the underlying daemon error before converting it to a wire response.
                DebugLog.store("wikid: queue operation failed: \(error)")
                let status = await daemon.queueHostStatus()
                let envelope = QueueRPCEnvelope<Payload>.failure(
                    Self.queueRPCError(from: error),
                    epoch: status.epoch,
                    hostState: status.hostState)
                sendableReply.reply(Self.encodeQueueEnvelope(envelope))
            }
        }
    }

    private static func queueRPCError(from error: Error) -> QueueRPCError {
        if let queueError = error as? QueueRPCError { return queueError }
        return QueueRPCError(code: .operationFailed, message: error.localizedDescription)
    }

    private static func encodeQueueEnvelope<Payload: Codable & Sendable>(
        _ envelope: QueueRPCEnvelope<Payload>
    ) -> Data {
        do {
            return try QueueRPCWire.encode(envelope)
        } catch {
            DebugLog.store("wikid: queue reply encoding failed: \(error)")
            return Data("{\"version\":1,\"ownershipEpoch\":{\"rawValue\":0},\"hostState\":\"shutdownBlocked\",\"error\":{\"code\":\"invalidEnvelope\",\"message\":\"Queue reply encoding failed\"}}".utf8)
        }
    }

    // MARK: - Workload: chat (Phase C)

    func startChat(request: Data, reply: @escaping (Data) -> Void) {
        let sendableReply = SendableDataReply(reply: reply)
        Task { [daemon] in
            let data = await daemon.startChatData(request: request)
            sendableReply.reply(data)
        }
    }

    func submitChatTurn(request: Data, reply: @escaping (Data) -> Void) {
        let sendableReply = SendableDataReply(reply: reply)
        Task { [daemon] in
            let data = await daemon.submitChatTurnData(request: request)
            sendableReply.reply(data)
        }
    }

    func continueChat(request: Data, reply: @escaping (Data) -> Void) {
        let sendableReply = SendableDataReply(reply: reply)
        Task { [daemon] in
            let data = await daemon.continueChatData(request: request)
            sendableReply.reply(data)
        }
    }

    func sendChatMessage(request: Data, reply: @escaping (Data) -> Void) {
        let sendableReply = SendableDataReply(reply: reply)
        Task { [daemon] in
            let data = await daemon.sendChatMessageData(request: request)
            sendableReply.reply(data)
        }
    }

    func stopChat(request: Data, reply: @escaping () -> Void) {
        let sendableReply = SendableVoidReply(reply: reply)
        Task { [daemon] in
            await daemon.stopChatData(request: request)
            sendableReply.reply()
        }
    }

    func chatSessionState(request: Data, reply: @escaping (Data) -> Void) {
        let sendableReply = SendableDataReply(reply: reply)
        Task { [daemon] in
            let data = await daemon.chatSessionStateData(request: request)
            sendableReply.reply(data)
        }
    }

    func chatDiagnosticSnapshot(request: Data, reply: @escaping (Data) -> Void) {
        let sendableReply = SendableDataReply(reply: reply)
        Task { [daemon] in
            let data = await daemon.chatDiagnosticSnapshotData(request: request)
            sendableReply.reply(data)
        }
    }

    func resetChatDiagnostics(request: Data, reply: @escaping (Data) -> Void) {
        let sendableReply = SendableDataReply(reply: reply)
        Task { [daemon] in
            let data = await daemon.resetChatDiagnosticsData(request: request)
            sendableReply.reply(data)
        }
    }

    func resolveChatPermission(request: Data, reply: @escaping () -> Void) {
        let sendableReply = SendableVoidReply(reply: reply)
        Task { [daemon] in
            await daemon.resolveChatPermissionData(request: request)
            sendableReply.reply()
        }
    }

    func setChatConfigOption(request: Data, reply: @escaping (Data) -> Void) {
        let sendableReply = SendableDataReply(reply: reply)
        Task { [daemon] in
            let data = await daemon.setChatConfigOptionData(request: request)
            sendableReply.reply(data)
        }
    }
    #else
    // Engine-less macOS stubs. Every selector still returns a typed envelope.
    private func unavailableQueueReply<Payload: Codable & Sendable>(
        _ payload: Payload.Type
    ) -> Data {
        let epoch = QueueOwnershipEpoch(rawValue: 0)
        let envelope = QueueRPCEnvelope<Payload>.failure(
            QueueRPCError(code: .unavailable, message: "Queue engine is unavailable"),
            epoch: epoch,
            hostState: .shutdownBlocked)
        return (DebugLog.trying("QueueRPCWire.encode", operation: {
            try QueueRPCWire.encode(envelope)
        })) ?? Data()
    }

    func queueSnapshot(reply: @escaping (Data) -> Void) {
        reply(unavailableQueueReply(QueueDataPayload.self))
    }
    func enqueueItem(request: Data, reply: @escaping (Data) -> Void) {
        reply(unavailableQueueReply(QueueItemIDPayload.self))
    }
    func cancelItem(id: String, reply: @escaping (Data) -> Void) {
        reply(unavailableQueueReply(QueueVoidPayload.self))
    }
    func cancelAllInFlight(reply: @escaping (Data) -> Void) {
        reply(unavailableQueueReply(QueueCountPayload.self))
    }
    func retryItem(id: String, reply: @escaping (Data) -> Void) {
        reply(unavailableQueueReply(QueueVoidPayload.self))
    }
    func pauseQueue(queue: String, reply: @escaping (Data) -> Void) {
        reply(unavailableQueueReply(QueueVoidPayload.self))
    }
    func resumeQueue(queue: String, reply: @escaping (Data) -> Void) {
        reply(unavailableQueueReply(QueueVoidPayload.self))
    }
    func haltQueue(queue: String, reply: @escaping (Data) -> Void) {
        reply(unavailableQueueReply(QueueVoidPayload.self))
    }
    func reorderItem(id: String, beforeItemID: String?, reply: @escaping (Data) -> Void) {
        reply(unavailableQueueReply(QueueVoidPayload.self))
    }
    func hasActiveWork(wikiID: String, reply: @escaping (Data) -> Void) {
        reply(unavailableQueueReply(QueueBoolPayload.self))
    }
    func waitForCompletion(id: String, reply: @escaping (Data) -> Void) {
        reply(unavailableQueueReply(QueueCompletionPayload.self))
    }
    func loadTranscript(itemID: String, reply: @escaping (Data) -> Void) {
        reply(unavailableQueueReply(QueueDataPayload.self))
    }
    func loadAllActivitySnapshots(reply: @escaping (Data) -> Void) {
        reply(unavailableQueueReply(QueueDataPayload.self))
    }
    func queueOwnershipStatus(reply: @escaping (Data) -> Void) {
        reply(unavailableQueueReply(QueueOwnershipStatusPayload.self))
    }
    func relinquishQueue(request: Data, reply: @escaping (Data) -> Void) {
        reply(unavailableQueueReply(QueueRelinquishmentSuccess.self))
    }
    func loadQueueReport(itemID: String, reply: @escaping (Data) -> Void) {
        reply(unavailableQueueReply(QueueDataPayload.self))
    }
    func loadQueueReportSummaries(itemIDs: Data, reply: @escaping (Data) -> Void) {
        reply(unavailableQueueReply(QueueDataPayload.self))
    }

    func search(request: Data, reply: @escaping (Data) -> Void) {
        let replyData = DebugLog.trying("SearchRPCWire.encode", operation: {
            try SearchRPCWire.encode(SearchRPCReply.failure(.unavailable, "Search is unavailable"))
        })
        reply(replyData ?? Data())
    }

    // Chat stubs (Phase C — chat is macOS-only via WikiFSEngine).
    func startChat(request: Data, reply: @escaping (Data) -> Void) {
        let envelope: [String: String?] = ["chatID": nil, "error": "chat unavailable on Linux"]
        reply((DebugLog.trying("JSONEncoder.encode", operation: { try JSONEncoder().encode(envelope) })) ?? Data())
    }
    func submitChatTurn(request: Data, reply: @escaping (Data) -> Void) {
        let envelope: [String: String?] = ["chatID": nil, "error": "chat unavailable on Linux"]
        reply((DebugLog.trying("JSONEncoder.encode", operation: { try JSONEncoder().encode(envelope) })) ?? Data())
    }
    func continueChat(request: Data, reply: @escaping (Data) -> Void) {
        let envelope: [String: String?] = ["error": "chat unavailable on Linux"]
        reply((DebugLog.trying("JSONEncoder.encode", operation: { try JSONEncoder().encode(envelope) })) ?? Data())
    }
    func sendChatMessage(request: Data, reply: @escaping (Data) -> Void) {
        let envelope: [String: String?] = ["error": "chat unavailable on Linux"]
        reply((DebugLog.trying("JSONEncoder.encode", operation: { try JSONEncoder().encode(envelope) })) ?? Data())
    }
    func stopChat(request: Data, reply: @escaping () -> Void) { reply() }
    func chatSessionState(request: Data, reply: @escaping (Data) -> Void) { reply(Data()) }
    func chatDiagnosticSnapshot(request: Data, reply: @escaping (Data) -> Void) { reply(Data()) }
    func resetChatDiagnostics(request: Data, reply: @escaping (Data) -> Void) { reply(Data()) }
    func resolveChatPermission(request: Data, reply: @escaping () -> Void) { reply() }
    func setChatConfigOption(request: Data, reply: @escaping (Data) -> Void) {
        let envelope: [String: String?] = ["error": "chat unavailable on Linux"]
        reply((DebugLog.trying("JSONEncoder.encode", operation: { try JSONEncoder().encode(envelope) })) ?? Data())
    }
    #endif
}

/// Lock-backed one-shot wrapper for nullable XPC replies. Cancellation and
/// normal completion may race, but the wire callback must run exactly once.
/// `lock` protects the only mutable field and the callback is consumed atomically.
// swiftlint:disable:next unchecked_sendable
private final class ReplyOnceBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var callback: ((Value) -> Void)?

    init(reply: @escaping (Value) -> Void) {
        callback = reply
    }

    func reply(_ value: Value) {
        let callback = lock.withLock { () -> ((Value) -> Void)? in
            defer { self.callback = nil }
            return self.callback
        }
        callback?(value)
    }
}

/// Wraps an XPC `@escaping (Data) -> Void` reply in a `@unchecked Sendable`
/// box. XPC reply closures are designed to be called once from any thread —
/// this satisfies Swift 6 strict-concurrency without changing semantics.
private struct SendableDataReply: @unchecked Sendable {
    let reply: (Data) -> Void
}

/// Wraps an XPC `@escaping () -> Void` reply (same rationale as
/// ``SendableDataReply``).
private struct SendableVoidReply: @unchecked Sendable {
    let reply: () -> Void
}

/// Wraps an XPC `@escaping (Int) -> Void` reply.
private struct SendableIntReply: @unchecked Sendable {
    let reply: (Int) -> Void
}

/// Wraps an XPC `@escaping (Bool) -> Void` reply.
private struct SendableBoolReply: @unchecked Sendable {
    let reply: (Bool) -> Void
}

/// Wraps an XPC `@escaping (String) -> Void` reply. XPC reply closures are
/// thread-safe, immutable, and called exactly once by the exporter task.
// swiftlint:disable:next unchecked_sendable
private struct SendableStringReply: @unchecked Sendable {
    let reply: (String) -> Void
}

/// Tracks daemon boot settlement for the main-thread run-loop gate. Thread-safe:
/// all mutable state is guarded by `lock`; written from the boot task, polled
/// from the synchronous main frame.
// swiftlint:disable:next unchecked_sendable
final class DaemonBootstrap: @unchecked Sendable {
    enum State: Sendable {
        case booting
        case ready
        case failed
    }

    private let lock = NSLock()
    private var innerState: State = .booting

    var state: State {
        lock.withLock { innerState }
    }

    var isSettled: Bool {
        state != .booting
    }

    func markReady() {
        lock.withLock { innerState = .ready }
    }

    func markFailed() {
        lock.withLock { innerState = .failed }
    }
}

// MARK: - Main

// Resolve the App Group container path. The daemon reaches the SHARED group
// container through the security API —
// `containerURL(forSecurityApplicationGroupIdentifier:)`, via
// `DatabaseLocation.extensionContainerDirectory()` — which the
// `application-groups` entitlement maps to the real
// `~/Library/Group Containers/<id>/` the app writes to. This is robust whether
// or not the daemon is sandboxed.
//
// History (#887): the XPC migration briefly sandboxed the daemon AND resolved
// the container via `appGroupContainerDirectory()`, whose LITERAL
// `homeDirectoryForCurrentUser/Library/Group Containers/<id>` path resolves to
// the SANDBOX home inside a sandbox — an empty sandbox-local dir with no
// `wikis.json` → every ingest failed "No store for wikiID". The daemon is now
// un-sandboxed (it must spawn arbitrary agent CLIs), but the security-API
// resolution is kept as the explicit, correct way to reach the shared container.
//
// Precedence: (1) a `--container` arg or (2) `WIKI_CONTAINER_DIR` env (dev, set
// by `make install-daemon`), then (3) the security-API shared container, then
// (4) the literal path as a last resort (dev build with no app-group entitlement).
let containerDirectory: URL
if let argPath = CommandLine.arguments.dropFirst().first(where: { !$0.hasPrefix("-") }),
   FileManager.default.fileExists(atPath: argPath) {
    containerDirectory = URL(fileURLWithPath: argPath, isDirectory: true)
} else if let envPath = ProcessInfo.processInfo.environment["WIKI_CONTAINER_DIR"],
          FileManager.default.fileExists(atPath: envPath) {
    containerDirectory = URL(fileURLWithPath: envPath, isDirectory: true)
} else if let shared = DatabaseLocation.extensionContainerDirectory() {
    containerDirectory = shared
} else {
    containerDirectory = try DatabaseLocation.appGroupContainerDirectory()
}

// Diagnostic: log the RESOLVED App Group id, WHERE it came from, and the
// container the daemon will use. The group id comes from
// `WikiIdentifiers.appGroupID` (read from the id sidecar bundled in the
// daemon's own Contents/Resources). If that sidecar is missing, resolution has
// no configured source left — `appGroupContainerDirectory()` now refuses rather
// than manufacturing a `group.org.sockpuppet.wiki` container with NO wikis, so
// the daemon fails above instead of reaching this line. `source=` records which
// leg won, which is the fastest way to spot a container that resolves but
// resolves WRONG. (#887.)
DebugLog.store("""
wikid: resolved appGroup=\(WikiIdentifiers.appGroupID) \
source=\(WikiIdentifiers.appGroupIDSource.rawValue) \
container=\(containerDirectory.path)
""")
do {
    let extractorLayout = try ExtractorPackageStoreLayout(
        appGroupContainerRoot: containerDirectory,
        processRole: .daemon)
    // #1330: a daemon generation that died mid-operation leaves its `uv
    // run` wrapper processes behind. Kill the orphans whose owning pid is
    // dead BEFORE the stale-session cleanup deletes the operation
    // directories they reference. The sweep covers every process role.
    ExtractorOrphanWrapperSweeper.reapOrphanWrappers(
        operationsRoot: extractorLayout.operationsRoot,
        currentSessionID: extractorLayout.processSessionID)
    try ExtractorDirectoryValidator.cleanupOperationSessions(
        layout: extractorLayout,
        scope: .staleSessions)
} catch {
    DebugLog.extraction("wikid: stale extractor operation cleanup failed: \(error)")
}

#if canImport(WikiFSMLX)
EmbedderBootstrap.install()
#endif
let profileOwner = try DaemonProcessProfileOwner.production(
    containerDirectory: containerDirectory)
let daemon = WikiDaemon(
    containerDirectory: containerDirectory,
    profileOwner: profileOwner,
    storeBootstrap: StoreBootstrap())
// Scoped managed runs (plans/agent-sandbox-scoping.md §5): ONE run registry
// shared by the ordinary domain dispatcher and the trusted registration
// broker, so a scoped run registered by the broker authorizes on the same
// dispatcher the ordinary socket serves. The broker-backed lease manager is
// installed on the daemon BEFORE any wiki prepares, so every launcher the
// daemon hosts (ingestion queue, interactive chats) issues, renews, and
// revokes scoped runs in-process. Nothing here crosses a wire: the Phase 2
// §5 audit found the XPC channel unauthenticated, and registration stays an
// in-process API.
let runRegistry = DaemonRunRegistry()
let domainDispatcher = DaemonDomainSocketDispatcher(daemon: daemon, runRegistry: runRegistry)
let scopedRunBroker = DaemonRunRegistrationBroker(
    registry: runRegistry,
    dispatcher: domainDispatcher,
    containerDirectory: containerDirectory)
do {
    let leaseManager = try DaemonScopedRunLeaseManager(
        broker: scopedRunBroker,
        containerDirectory: containerDirectory)
    daemon.installScopedRunLeaseManager(leaseManager)
} catch {
    // A container whose ordinary endpoint path cannot fit `sockaddr_un`
    // cannot serve scoped runs at all — fail boot with the operator-actionable
    // error (the socket bind below would fail the same way).
    DebugLog.store("wikid: scoped-run lease manager unavailable: \(error)")
    throw error
}
let daemonSocket: DaemonSearchSocketServer
do {
    daemonSocket = try DaemonSearchSocketServer(containerDirectory: containerDirectory) { request in
        await domainDispatcher.handle(request)
    }
} catch SearchSocketError.serverAlreadyRunning(let path) {
    // Another daemon owns the sockets (e.g. a stale instance across a
    // reinstall). Trapping here crashes every launchd respawn while the
    // stale instance keeps serving; exit quietly instead — the running
    // daemon is the one clients should talk to.
    DebugLog.store("wikid: another daemon already serves \(path); exiting")
    exit(0)
} catch {
    throw error
}
let processLifetime = DaemonProcessLifetimeCoordinator(
    shutdown: {
        // gRPC first (plans/app-daemon-wire-contract.md): stop accepting,
        // revoke sessions + close streams, await listener shutdown, unlink
        // under the guard, release it — all before the other transports go.
        await daemon.stopGRPC()
        daemonSocket.stop()
        // §5: revoke every live scoped run before the daemon goes away —
        // endpoint unlink + terminal lease revocation, so no authority
        // outlives the process (the bounded lease would expire it anyway;
        // a clean shutdown must not wait out the bound).
        await daemon.revokeAllScopedRuns()
        await daemon.shutdown()
    },
    didShutdown: {
        // #1330: the last synchronous act of a clean quit is to kill every
        // process group this daemon still owns. Worker-task cancellation
        // kills groups through the cooperative pool, and the process may
        // exit before those jobs run. kill() delivery does not depend on
        // the caller staying alive, so the signals land anyway. When the
        // normal settlement ran, the registry is empty and this is a no-op.
        OwnedProcessGroupRegistry.terminateAllOwnedGroups()
        Darwin.exit(EXIT_SUCCESS)
    })
processLifetime.installSignalHandlers()

let delegate = WikiDaemonListenerDelegate(daemon: daemon)

// The daemon is a bundled XPC service (Contents/XPCServices/wikid.xpc). The
// system creates the listener and passes connections to it. We obtain the
// singleton service listener via `NSXPCListener.service()`, set our delegate,
// and resume. For a service listener, `resume()` never returns — it hands
// control to the system's run loop, which is ideal for the XPC service's
// main() function. No `RunLoop.current.run()` needed.
//
// Clients connect via `NSXPCConnection(serviceName: WikiDaemonServiceName)`.
// The system auto-launches the service on the first connection and terminates
// it after idle (no LaunchAgent plist, no launchctl, no stale-daemon races).
// `WIKI_DAEMON_XPC_LISTENER_LABEL` selects a mach-service listener for
// standalone drivers (the signed smoke's LaunchAgent context): a plain
// launchd daemon cannot use `.service()` — it traps in resume() because
// no XPC service dictionary exists in that context. Production (the
// bundled XPC service) keeps `.service()`.
let listener: NSXPCListener
if let agentLabel = ProcessInfo.processInfo.environment["WIKI_DAEMON_XPC_LISTENER_LABEL"] {
    listener = NSXPCListener(machServiceName: agentLabel)
} else {
    listener = NSXPCListener.service()
}
listener.delegate = delegate

// `resume()` must be called from the SYNCHRONOUS top-level main frame, never
// from inside a Swift concurrency job. `xpc_main` calls `dispatch_main()`,
// which is unsupported from a block executing on a queue — an async top-level
// main runs exactly that way, and resuming from it traps with SIGTRAP inside
// `NSXPCListener.resume()` (a launchd crash loop; see
// plans/cordis-5b-status.md). So boot the daemon on a background task and pump
// the main run loop until boot settles. Running the run loop also drains the
// main dispatch queue, so @MainActor boot work (e.g. the local PDF extractor
// factory) executes while we wait.
let bootstrap = DaemonBootstrap()
let bootTask = Task<Void, Never> {
    do {
        try await daemon.start()
        daemon.startHeartbeat()
        bootstrap.markReady()
    } catch {
        DebugLog.store("wikid: daemon boot failed: \(error)")
        bootstrap.markFailed()
    }
}
_ = bootTask

#if canImport(WikiDaemonGRPC)
/// The application-server listener (Phase 4,
/// plans/single-application-api.md), held for process lifetime once
/// started; nil unless `--serve-application-api` was given. Process exit
/// tears the TCP listener down with it (loopback TCP has no unlink step).
var applicationAPIServer: ApplicationServerListener?
#endif

let runLoop = RunLoop.current
let bootDeadline = Date().addingTimeInterval(60)
while !bootstrap.isSettled && runLoop.run(mode: .default, before: bootDeadline) {}
switch bootstrap.state {
case .ready:
    do {
        try daemonSocket.start()
    } catch {
        DebugLog.store("wikid: daemon socket startup failed: \(error)")
        Darwin.exit(EXIT_FAILURE)
    }
    #if canImport(WikiDaemonGRPC)
    // Start the gRPC workload listener (plans/app-daemon-wire-contract.md):
    // Unix domain socket under the App Group container, flock-guarded,
    // admission over XPC only. The listener serves the first-slice surface
    // (capabilities / registry read / registry events); the XPC workload
    // route stays production until family parity passes. A startup failure
    // is loud but NOT fatal: the daemon keeps serving XPC and admission
    // answers the versioned unavailable reply.
    do {
        let coordinator = try makeGRPCAdmissionCoordinator(daemon: daemon, containerDirectory: containerDirectory)
        daemon.installGRPCAdmissionCoordinator(coordinator)
        DebugLog.store("wikid: gRPC listener installed, serving first-slice surface")
        // Phase 4: the application-server listener on loopback behind the
        // trusted proxy, mounting ONLY the wiki.api.v1 reads. Opt-in; the
        // proxy's shared credential arrives by environment variable or
        // credential file — never a command-line argument, never logged.
        // A misconfigured or failed start is loud but NOT fatal: the daemon
        // (and the socket listener) keep serving.
        if let setup = try ApplicationAPISetup.parse(
            arguments: CommandLine.arguments,
            environment: ProcessInfo.processInfo.environment) {
            try startApplicationAPIServer(daemon: daemon, coordinator: coordinator, setup: setup)
        }
    } catch {
        DebugLog.store(
            "wikid: gRPC listener NOT installed (admission answers unavailable): \(error)")
    }
    #endif
case .failed:
    Darwin.exit(EXIT_FAILURE)
case .booting:
    DebugLog.store("wikid: daemon boot timed out after 60s; exiting")
    Darwin.exit(EXIT_FAILURE)
}

#if canImport(WikiDaemonGRPC)
private func makeGRPCAdmissionCoordinator(
    daemon: WikiDaemon, containerDirectory: URL
) throws -> DaemonGRPCAdmissionCoordinator {
    try DaemonGRPCAdmissionCoordinator(
        containerDirectory: containerDirectory,
        listWikisHandler: { try GRPCRegistryMapping.listWikisReply(fromJSON: daemon.listWikis()) },
        registryMutations: makeGRPCStoreHandlers(daemon: daemon),
        wikiAPISourceReads: makeWikiAPISourceReads(daemon: daemon),
        wikiAPIStoreResolver: { wikiID in daemon.wikiAPIStoreIfPrepared(wikiID: wikiID) })
}

/// The application-server listener's parsed startup (Phase 4,
/// plans/application-protocol-v1.md "Transport → Trusted proxy"): the daemon
/// serves the wiki.api.v1 reads on loopback behind an authenticated proxy.
/// The proxy's shared credential is a SECRET: it arrives by environment
/// variable or credential file — never a command-line argument — and its
/// value is never logged anywhere in this type.
struct ApplicationAPISetup {

    /// Typing errors only; a message never carries the credential value.
    enum SetupError: Error, CustomStringConvertible {
        case invalidPortFlag(raw: String)
        case missingCredential
        case credentialFileUnreadable(path: String)
        case credentialFileTooOpen(path: String)
        case emptyCredentialFile(path: String)

        var description: String {
            switch self {
            case .invalidPortFlag(let raw):
                return
                    "\(ApplicationAPISetup.portFlag) needs a port number 0–65535, got \(raw)"
            case .missingCredential:
                return
                    "the application-api listener needs the proxy's shared credential in "
                    + "\(ApplicationAPISetup.credentialEnvironmentVariable) or "
                    + "\(ApplicationAPISetup.credentialFileEnvironmentVariable)"
            case .credentialFileUnreadable(let path):
                return "could not read the proxy credential file at \(path)"
            case .credentialFileTooOpen(let path):
                return
                    "the proxy credential file at \(path) is group- or world-readable; "
                    + "restrict it to mode 0600"
            case .emptyCredentialFile(let path):
                return "the proxy credential file at \(path) is empty"
            }
        }
    }

    static let enableFlag = "--serve-application-api"
    static let portFlag = "--application-api-port"
    static let credentialEnvironmentVariable = "WIKID_APPLICATION_API_PROXY_CREDENTIAL"
    static let credentialFileEnvironmentVariable = "WIKID_APPLICATION_API_PROXY_CREDENTIAL_FILE"

    /// The TCP port to bind (0 = OS-assigned ephemeral port).
    let port: UInt16

    /// The proxy's shared credential. Secret: never logged.
    let proxyCredential: String

    /// Parse the daemon's arguments and environment. Returns nil when the
    /// listener is not enabled; throws when enabled but misconfigured.
    static func parse(
        arguments: [String], environment: [String: String]
    ) throws -> ApplicationAPISetup? {
        guard arguments.contains(enableFlag) else { return nil }
        var port: UInt16 = 0
        if let flagIndex = arguments.firstIndex(of: portFlag) {
            let raw = arguments[flagIndex...].dropFirst().first
            guard let raw, let parsed = UInt16(raw) else {
                throw SetupError.invalidPortFlag(raw: raw ?? "(missing)")
            }
            port = parsed
        }
        let credential: String
        if let filePath = environment[credentialFileEnvironmentVariable], !filePath.isEmpty {
            credential = try readCredentialFile(at: filePath)
        } else if let value = environment[credentialEnvironmentVariable], !value.isEmpty {
            credential = value
        } else {
            throw SetupError.missingCredential
        }
        return ApplicationAPISetup(port: port, proxyCredential: credential)
    }

    /// First line of a mode-0600 (or tighter) file. The strict permission
    /// check is deliberate: a shared credential sitting group- or
    /// world-readable is not a deployment this listener will accept.
    private static func readCredentialFile(at path: String) throws -> String {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: path)
        } catch {
            throw SetupError.credentialFileUnreadable(path: path)
        }
        if let permissions = (attributes[.posixPermissions] as? NSNumber)?.uint32Value,
           permissions & 0o077 != 0 {
            throw SetupError.credentialFileTooOpen(path: path)
        }
        let contents: String
        do {
            contents = try String(contentsOfFile: path, encoding: .utf8)
        } catch {
            throw SetupError.credentialFileUnreadable(path: path)
        }
        let line = contents
            .split(separator: "\n", omittingEmptySubsequences: true)
            .first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        guard !line.isEmpty else {
            throw SetupError.emptyCredentialFile(path: path)
        }
        return line
    }
}

/// Build and start the application-server listener: the SAME WikiApi
/// provider reads as the socket (D10 — one authorization path), with the
/// trusted-proxy authentication in front and the proxy's asserted login as
/// the per-request principal. `start()` is synchronous; readiness is awaited
/// on a task (the daemon's boot is done by the time this runs). MainActor:
/// the daemon's top-level boot runs there.
@MainActor
private func startApplicationAPIServer(
    daemon: WikiDaemon,
    coordinator: DaemonGRPCAdmissionCoordinator,
    setup: ApplicationAPISetup
) throws {
    let proxy = TrustedProxyAuthenticator(
        configuration: .init(sharedCredential: setup.proxyCredential))
    let provider = DaemonGRPCAdmissionCoordinator.makeWikiAPIProvider(
        store: coordinator.store,
        listWikisHandler: { try GRPCRegistryMapping.listWikisReply(fromJSON: daemon.listWikis()) },
        handlers: makeGRPCStoreHandlers(daemon: daemon),
        sourceReads: makeWikiAPISourceReads(daemon: daemon),
        authentication: .trustedProxy(proxy),
        // The SAME store resolver and job-event wiring as the socket mount:
        // the caller context differs, the served surface does not.
        storeResolver: { wikiID in daemon.wikiAPIStoreIfPrepared(wikiID: wikiID) },
        eventHub: coordinator.jobEventHub)
    let listener = ApplicationServerListener(
        configuration: .init(host: "127.0.0.1", port: setup.port),
        wikiAPIProvider: provider)
    try listener.start()
    applicationAPIServer = listener
    Task<Void, Never> { [listener] in
        do {
            try await listener.waitUntilServing(timeout: .seconds(10))
            let port = listener.listeningPort().map(String.init) ?? "unknown"
            // The credential is NEVER part of any startup line.
            DebugLog.store("wikid: application-api listener serving on 127.0.0.1:\(port)")
        } catch {
            DebugLog.store("wikid: application-api listener failed readiness: \(error)")
        }
    }
}

/// The WikiApi socket source seams (GetSource, ReadContent source arms),
/// routed through the daemon's prepared stores — the same store reads the
/// projection serves. Page and registry reads are wired from the app–daemon
/// handlers inside the coordinator. A read failure the store raises is
/// logged and answered as nil (the typed not-found): a missing row IS the
/// not-found case, and no production client holds a reference this build
/// cannot resolve.
func makeWikiAPISourceReads(
    daemon: WikiDaemon
) -> ((inout WikiApiServiceProvider.Reads) -> Void) {
    return { reads in
        @Sendable func preparedStore(wikiID: String) throws -> GRDBWikiStore {
            guard let store = daemon.wikiAPIStoreIfPrepared(wikiID: WikiID(rawValue: wikiID)) else {
                throw WikiApiFailure.notFound(
                    reason: .wikiNotFound,
                    message: "No open store for wiki \(wikiID)")
            }
            return store
        }

        reads.getSource = { _, wikiID, sourceID in
            let store = try preparedStore(wikiID: wikiID)
            do {
                let summary = try store.getSource(id: SourceID(rawValue: sourceID))
                return WikiApiServiceProvider.SourceRecord(
                    displayName: summary.effectiveName,
                    mediaType: summary.mimeType,
                    byteSize: UInt64(summary.byteSize),
                    createdAt: summary.createdAt)
            } catch {
                // A missing source row is the typed not-found answer; the
                // failure stays visible in the log.
                DebugLog.store("wikiapi: getSource \(sourceID) failed: \(error)")
                return nil
            }
        }

        reads.readContent = { _, wikiID, target in
            let store = try preparedStore(wikiID: wikiID)
            // A page body read: the version id pins the exact version (a
            // GetPage reply issues it); nil names the current head.
            if case .pageBody(let pageID, let versionID) = target {
                do {
                    let text: String?
                    if let versionID {
                        text = try store.pageVersionBody(
                            versionID: PageVersionID(rawValue: versionID))
                    } else {
                        text = try store.getPage(
                            id: PageID(rawValue: pageID)).bodyMarkdown
                    }
                    guard let text else { return nil }
                    let bytes = Data(text.utf8)
                    return WikiApiServiceProvider.ContentBytes(
                        data: bytes, totalSize: UInt64(bytes.count))
                } catch {
                    DebugLog.store("wikiapi: pageBody \(pageID) failed: \(error)")
                    return nil
                }
            }
            guard case .sourceContent(let sourceID, nil) = target else {
                // This build publishes source Markdown version ids nowhere
                // and serves no wiki-index or conflict documents, so those
                // references are not producible: nil is the typed
                // not-found for them.
                return nil
            }
            do {
                let bytes = try store.sourceContent(id: SourceID(rawValue: sourceID))
                return WikiApiServiceProvider.ContentBytes(
                    data: bytes, totalSize: UInt64(bytes.count))
            } catch {
                DebugLog.store("wikiapi: sourceContent \(sourceID) failed: \(error)")
                return nil
            }
        }

        // The head version id GetPage publishes: resolved from the same
        // store the page read served. A page edited between the two reads
        // yields the newer id — the reply is then self-consistent (page
        // and content reference name that version) and the body read pins
        // to it.
        reads.pageHeadVersionID = { _, wikiID, pageID in
            let store = try preparedStore(wikiID: wikiID)
            return try store.pageHeadVersionID(
                pageID: PageID(rawValue: pageID))?.rawValue
        }
    }
}

func makeGRPCStoreHandlers(daemon: WikiDaemon) -> AppDaemonServiceProvider.Handlers {
    var handlers = AppDaemonServiceProvider.Handlers(
                createWiki: { name in
                    let data = await daemon.createWikiOverSocket(name: name)
                    guard let data else {
                        throw AppDaemonFailure(code: .unavailable, message: "createWiki failed")
                    }
                    let descriptor = try JSONDecoder().decode(WikiDescriptor.self, from: data)
                    return AppDaemonCreateWikiReply.with {
                        $0.descriptor = GRPCRegistryMapping.descriptor(descriptor)
                    }
                },
                deleteWiki: { wikiID in
                    let ok = await daemon.deleteWikiOverSocket(id: WikiID(rawValue: wikiID.value))
                    guard ok else {
                        throw AppDaemonFailure(code: .wikiNotFound, message: "wiki not found")
                    }
                    return AppDaemonDeleteWikiReply()
                },
                renameWiki: { wikiID, name in
                    let ok = daemon.renameWiki(id: WikiID(rawValue: wikiID.value), name: name)
                    guard ok else {
                        throw AppDaemonFailure(code: .wikiNotFound, message: "wiki not found")
                    }
                    return AppDaemonRenameWikiReply()
                },
                resolveWiki: { selector in
                    let selectorText: String
                    switch selector {
                    case .id(let id): selectorText = id.value
                    case .displayName(let name): selectorText = name
                    }
                    guard let data = daemon.resolveWiki(selector: selectorText) else {
                        throw AppDaemonFailure(code: .wikiNotFound, message: "no wiki matches")
                    }
                    let descriptor = try JSONDecoder().decode(WikiDescriptor.self, from: data)
                    return AppDaemonResolveWikiReply.with {
                        $0.descriptor = GRPCRegistryMapping.descriptor(descriptor)
                    }
                },
                openStore: { wikiID in
                    switch await daemon.openStoreTyped(wikiID: WikiID(rawValue: wikiID.value)) {
                    case .success:
                        return AppDaemonOpenStoreReply()
                    case .failure(.wikiNotFound):
                        throw AppDaemonFailure(code: .wikiNotFound, message: "wiki not found")
                    case .failure(.store(let storeError)):
                        throw AppDaemonFailure(storeError: storeError)
                    }
                },
                closeStore: { wikiID in
                    await daemon.closeStore(wikiID: WikiID(rawValue: wikiID.value))
                    return AppDaemonCloseStoreReply()
                },
                getStoreChangeToken: { wikiID in
                    let token = await daemon.changeToken(wikiID: WikiID(rawValue: wikiID.value))
                    // "" = unknown wiki; the sentinel = token read failed. Both
                    // leave the optional token absent per the wire contract.
                    if !token.isEmpty && token != WikiDaemon.errorTokenSentinel {
                        return AppDaemonGetStoreChangeTokenReply.with { $0.token = token }
                    }
                    return AppDaemonGetStoreChangeTokenReply()
                },
                getPage: { session, request in
                    let (wikiID, payload) = try GRPCStoreMapping.getPageRequest(request)
                    let result: Data
                    do {
                        result = try await grpcStoreResult(
                            daemon, session: session, wikiID: wikiID,
                            operation: DaemonStoreOperation.getPage.rawValue, payload: payload)
                    } catch let failure as AppDaemonFailure where failure.code == .pageNotFound {
                        return AppDaemonGetPageReply()
                    }
                    let staging = daemon.storeCommandExecutor().payloadStaging
                    return try GRPCStoreMapping.getPageReply(result) { handle in
                        do {
                            _ = try staging.resolve(id: handle.id, connectionID: session.connectionID)
                            let first = try staging.read(DaemonPayloadReadRequest(handleID: handle.id, chunkIndex: 0))
                            var bytes = first.bytes
                            for chunkIndex in 1..<first.chunkCount {
                                let chunk = try staging.read(
                                    DaemonPayloadReadRequest(handleID: handle.id, chunkIndex: chunkIndex))
                                bytes.append(chunk.bytes)
                            }
                            return bytes
                        } catch let error as DaemonStoreError {
                            throw AppDaemonFailure(
                                code: .storeUnexpected,
                                message: "Could not read staged page body: \(error.localizedDescription)")
                        }
                    }
                },
                listPages: { session, request in
                    let (wikiID, payload) = try GRPCStoreMapping.listPagesRequest(request)
                    let result = try await grpcStoreResult(
                        daemon, session: session, wikiID: wikiID,
                        operation: DaemonStoreOperation.listPages.rawValue, payload: payload)
                    return try GRPCStoreMapping.listPagesReply(result)
                },
                upsertPage: { session, request in
                    let staging = daemon.storeCommandExecutor().payloadStaging
                    let (wikiID, stamp, payload) = try GRPCStoreMapping.upsertPageRequest(
                        request, requestID: request.hasStamp ? "" : ULID.generate(), epoch: daemon.daemonEpoch,
                        resolveBody: { handleID in
                            try staging.resolve(id: handleID, connectionID: session.connectionID)
                        }
                    ) { bytes in
                        let handle = staging.commitCompleteBytes(bytes, connectionID: session.connectionID)
                        return try staging.resolve(id: handle.id, connectionID: session.connectionID)
                    }
                    let result = try await grpcStoreResult(
                        daemon, session: session, wikiID: wikiID,
                        operation: DaemonStoreOperation.upsertPage.rawValue, stamp: stamp, payload: payload)
                    return try GRPCStoreMapping.upsertPageReply(result)
                },
                // Unified search reads return SearchRPCReply directly, not a store envelope.
                search: { _, request in
                    let payload = try GRPCStoreMapping.searchRequest(request)
                    let result = await daemon.searchData(request: payload)
                    return try GRPCStoreMapping.searchReply(result)
                },
                getQueueOwnershipStatus: { _, _ in
                    let status = await daemon.queueHostStatus()
                    return .with { $0.ownership = GRPCStoreMapping.queueOwnership(epoch: status.epoch, state: status.hostState) }
                },
                relinquishQueue: { _, request in
                    let input = try GRPCStoreMapping.relinquishQueueRequest(request)
                    do {
                        let result = try await daemon.relinquishQueue(expectedEpoch: input.expectedEpoch)
                        return .with { $0.completedEpoch.value = result.completedEpoch.rawValue }
                    } catch {
                        throw GRPCStoreMapping.queueFailure(error, operation: "RelinquishQueue")
                    }
                },
                hasActiveWork: { _, request in
                    let wiki = try GRPCStoreMapping.queueWikiID(request.wikiID, present: request.hasWikiID, operation: "HasActiveWork")
                    do {
                        let result = try await daemon.performQueueOperation { await $0.hasActiveWork(for: wiki) }
                        return .with { $0.active = result.value }
                    } catch {
                        throw GRPCStoreMapping.queueFailure(error, operation: "HasActiveWork")
                    }
                },
                cancelItem: { _, request in
                    let id = try GRPCStoreMapping.queueItemID(request.itemID, present: request.hasItemID, operation: "CancelItem")
                    do {
                        let result = try await daemon.performQueueOperation { await $0.cancelItem(id) }
                        return .with { $0.ownership = GRPCStoreMapping.queueOwnership(epoch: result.epoch, state: result.hostState) }
                    } catch {
                        throw GRPCStoreMapping.queueFailure(error, operation: "CancelItem")
                    }
                },
                retryItem: { _, request in
                    let id = try GRPCStoreMapping.queueItemID(request.itemID, present: request.hasItemID, operation: "RetryItem")
                    do {
                        let result = try await daemon.performQueueOperation { try await $0.retryItem(id) }
                        return .with { $0.ownership = GRPCStoreMapping.queueOwnership(epoch: result.epoch, state: result.hostState) }
                    } catch {
                        throw GRPCStoreMapping.queueFailure(error, operation: "RetryItem")
                    }
                },
                pauseQueue: { _, request in
                    let queue = try GRPCQueuePayload.decodeLaneKind(request.kind)
                    do {
                        let result = try await daemon.performQueueOperation { await $0.pause(queue) }
                        return .with { $0.ownership = GRPCStoreMapping.queueOwnership(epoch: result.epoch, state: result.hostState) }
                    } catch {
                        throw GRPCStoreMapping.queueFailure(error, operation: "PauseQueue")
                    }
                },
                resumeQueue: { _, request in
                    let queue = try GRPCQueuePayload.decodeLaneKind(request.kind)
                    do {
                        let result = try await daemon.performQueueOperation { try await $0.resume(queue) }
                        return .with { $0.ownership = GRPCStoreMapping.queueOwnership(epoch: result.epoch, state: result.hostState) }
                    } catch {
                        throw GRPCStoreMapping.queueFailure(error, operation: "ResumeQueue")
                    }
                },
                reorderItem: { _, request in
                    let id = try GRPCStoreMapping.queueItemID(request.itemID, present: request.hasItemID, operation: "ReorderItem")
                    let before = request.hasBeforeItemID
                        ? try GRPCStoreMapping.queueItemID(request.beforeItemID, present: true, operation: "ReorderItem before")
                        : nil
                    do {
                        let result = try await daemon.performQueueOperation { await $0.reorderItem(id: id, beforeItemID: before) }
                        return .with { $0.ownership = GRPCStoreMapping.queueOwnership(epoch: result.epoch, state: result.hostState) }
                    } catch {
                        throw GRPCStoreMapping.queueFailure(error, operation: "ReorderItem")
                    }
                },
                getQueueSnapshot: { _, _ in
                    do {
                        let result = try await daemon.performQueueOperation { await $0.snapshot() }
                        // Recent rows follow active rows, so their order includes the active-row offset.
                        let rows = try (result.value.activeItems + result.value.recentItems).enumerated().map { index, item in
                            var row = AppDaemonQueueSnapshotRow()
                            row.itemID.value = item.id.rawValue
                            row.wikiID.value = item.wikiID.rawValue
                            row.kind = item.queue == .ingestion ? .ingestion : .transcription
                            row.state = switch item.state {
                            case .queued: .queued
                            case .running: .running
                            case .completed: .completed
                            case .failed: .failed
                            case .cancelled: .cancelled
                            }
                            row.order = try GRPCStoreMapping.queueCount(index, operation: "GetQueueSnapshot order")
                            row.attempt = try GRPCStoreMapping.queueCount(item.attempt, operation: "GetQueueSnapshot attempt")
                            row.enqueuedAt = try GRPCStoreMapping.queueTimestamp(milliseconds: item.createdAt, operation: "GetQueueSnapshot enqueuedAt")
                            if let startedAt = item.startedAt {
                                row.startedAt = try GRPCStoreMapping.queueTimestamp(milliseconds: startedAt, operation: "GetQueueSnapshot startedAt")
                            }
                            if let finishedAt = item.finishedAt {
                                row.finishedAt = try GRPCStoreMapping.queueTimestamp(milliseconds: finishedAt, operation: "GetQueueSnapshot finishedAt")
                            }
                            if let error = item.error { row.failureSummary = error }
                            row.itemPayload = GRPCQueuePayload.encode(item.payload)
                            row.workKind = GRPCQueuePayload.encodeKind(item.queue)
                            row.orderingKey = item.orderingKey
                            if let provider = item.providerID { row.providerID = provider.rawValue }
                            if let reason = item.admissionReason { row.admissionReason = reason }
                            if let checkedAt = item.admissionCheckedAt {
                                row.admissionCheckedAt = try GRPCStoreMapping.queueTimestamp(milliseconds: checkedAt, operation: "GetQueueSnapshot admissionCheckedAt")
                            }
                            return row
                        }
                        let providerCounts = try Dictionary(uniqueKeysWithValues: result.value.providerCounts.map { provider, count in
                            (provider.rawValue, try GRPCStoreMapping.queueCount(count, operation: "GetQueueSnapshot provider count"))
                        })
                        return .with {
                            $0.rows = rows
                            $0.runStates = result.value.runStates.map { kind, state in
                                .with {
                                    $0.kind = GRPCQueuePayload.encodeKind(kind)
                                    $0.state = state == .paused ? .paused : .running
                                }
                            }
                            $0.providerCounts = providerCounts
                            $0.activeIngestionWikis = result.value.activeIngestionWikis.map { wiki in .with { $0.value = wiki.rawValue } }
                            $0.ownership = GRPCStoreMapping.queueOwnership(epoch: result.epoch, state: result.hostState)
                        }
                    } catch {
                        throw GRPCStoreMapping.queueFailure(error, operation: "GetQueueSnapshot")
                    }
                },
                enqueueItem: { _, request in
                    let wiki = try GRPCStoreMapping.queueWikiID(request.wikiID, present: request.hasWikiID, operation: "EnqueueItem")
                    let queue: QueueKind
                    let payload: QueueItemPayload
                    if request.hasItemPayload || request.workKind != .unspecified {
                        guard request.hasItemPayload, request.payload == nil else {
                            throw AppDaemonFailure(code: .invalidRequest, message: "EnqueueItem requires exactly one payload format")
                        }
                        queue = try GRPCQueuePayload.decodeKind(request.workKind)
                        payload = try GRPCQueuePayload.decode(request.itemPayload)
                    } else {
                    let kind = try GRPCStoreMapping.queueKind(request.kind, operation: "EnqueueItem")
                    queue = kind == .ingestion ? .ingestion : .extraction
                    switch request.payload {
                    case .ingestion(let input) where kind == .ingestion:
                        guard input.hasWikiID, input.wikiID == request.wikiID,
                              input.source == .existing, !input.hasContent, !input.hasTitle else {
                            throw AppDaemonFailure(code: .invalidRequest, message: "EnqueueItem requires an existing source or lint selection in the requested wiki")
                        }
                        let source = input.hasSourceID ? try GRPCStoreMapping.queueSourceID(input.sourceID) : nil
                        let lint = input.hasLintSelection ? try input.lintSelection.pageIds.map(GRPCStoreMapping.queueLintPageID) : nil
                        guard source != nil || lint != nil else {
                            throw AppDaemonFailure(code: .invalidRequest, message: "EnqueueItem ingestion is missing a source or lint selection")
                        }
                        if input.hasPageID { _ = try GRPCStoreMapping.queueLintPageID(input.pageID) }
                        payload = QueueItemPayload(sourceIDs: source.map { [$0] } ?? [], lintPageIDs: lint)
                    case .transcription(let input) where kind == .transcription:
                        guard input.hasWikiID, input.wikiID == request.wikiID, input.hasSourceID, !input.hasJobReference else {
                            throw AppDaemonFailure(code: .invalidRequest, message: "EnqueueItem requires a transcription source in the requested wiki without a job reference")
                        }
                        payload = QueueItemPayload(sourceIDs: [try GRPCStoreMapping.queueSourceID(input.sourceID)], transcriptionIntent: .captions)
                    default:
                        throw AppDaemonFailure(code: .invalidRequest, message: "EnqueueItem payload must match the queue kind")
                    }
                    }
                    let dedupe = request.hasDedupeKey ? QueueItemDedupeKey(rawValue: request.dedupeKey) : nil
                    let input = QueueItemRequest(queue: queue, wikiID: wiki, payload: payload, dedupeKey: dedupe)
                    do {
                        try await daemon.prepareWiki(wiki)
                        let result = try await daemon.performQueueOperation { try await $0.enqueue(input) }
                        return .with {
                            $0.itemID.value = result.value.rawValue
                            $0.ownership = GRPCStoreMapping.queueOwnership(epoch: result.epoch, state: result.hostState)
                        }
                    } catch {
                        throw GRPCStoreMapping.queueFailure(error, operation: "EnqueueItem")
                    }
                },
                cancelAllInFlight: { _, request in
                    let result = try await daemon.performQueueOperation { engine in
                        // Present wiki: wiki-scoped. Absent wiki: app-wide —
                        // every running item in every lane and wiki, the scope
                        // the app's cancel command and quit path rely on.
                        if request.hasWikiID {
                            let wiki = try GRPCStoreMapping.queueWikiID(request.wikiID, present: true, operation: "CancelAllInFlight")
                            let items = await engine.snapshot().activeItems.filter { $0.wikiID == wiki && $0.state == .running }
                            for item in items { await engine.cancelItem(item.id) }
                            return items.count
                        }
                        return await engine.cancelAllInFlight()
                    }
                    let count = try GRPCStoreMapping.queueCount(result.value, operation: "CancelAllInFlight")
                    return .with {
                        $0.cancelled = count
                        $0.ownership = GRPCStoreMapping.queueOwnership(epoch: result.epoch, state: result.hostState)
                    }
                },
                haltQueue: { _, request in
                    let queue = try GRPCQueuePayload.decodeLaneKind(request.kind)
                    let result = try await daemon.performQueueOperation { engine in
                        // The legacy operation returns no count; count the running items it targets.
                        let count = await engine.snapshot().activeItems.filter { $0.queue == queue && $0.state == .running }.count
                        await engine.halt(queue)
                        return count
                    }
                    let count = try GRPCStoreMapping.queueCount(result.value, operation: "HaltQueue")
                    return .with {
                        $0.halted = count
                        $0.ownership = GRPCStoreMapping.queueOwnership(epoch: result.epoch, state: result.hostState)
                    }
                },
                submitChatTurn: { _, request in
                    let operation = "SubmitChatTurn"
                    do {
                        let wikiID = try GRPCStoreMapping.chatWikiID(request.hasWikiID ? request.wikiID : nil, operation: operation)
                        guard request.hasSubmission else {
                            throw AppDaemonFailure(code: .invalidRequest, message: "SubmitChatTurn requires a submission")
                        }
                        let submission = try GRPCChatSubmission.decode(request.submission)
                        let input: ChatSubmitRequest
                        switch request.target {
                        case .draft(let draft):
                            input = .init(wikiID: wikiID, chatID: nil, submission: submission,
                                providerId: draft.hasProviderID ? .init(rawValue: draft.providerID) : nil,
                                modelId: draft.hasModelID ? .init(rawValue: draft.modelID) : nil,
                                configuredThinkingOptionID: draft.thinkingOptions[GRPCChatSubmission.thinkingSelectionKey].map { .init(rawValue: $0) })
                        case .existing(let id):
                            input = .init(wikiID: wikiID, chatID: try GRPCStoreMapping.chatID(id, operation: operation), submission: submission)
                        case nil:
                            throw AppDaemonFailure(code: .invalidRequest, message: "SubmitChatTurn requires a target")
                        }
                        let host = try await daemon.ensureChatHost(wikiID: wikiID)
                        let id = try await host.submitTurn(input)
                        return .with { $0.chatID.value = id.rawValue }
                    } catch {
                        throw GRPCStoreMapping.chatFailure(error, operation: operation)
                    }
                },
                getChatSessionState: { _, request in
                    let operation = "GetChatSessionState"
                    do {
                        let wikiID = try GRPCStoreMapping.chatWikiID(request.hasWikiID ? request.wikiID : nil, operation: operation)
                        let chatID = try GRPCStoreMapping.chatID(request.hasChatID ? request.chatID : nil, operation: operation)
                        let host = try await daemon.ensureChatHost(wikiID: wikiID)
                        let snapshot = try await host.chatSessionState(chatID: chatID)
                        let state = snapshot.projection
                        var reply = AppDaemonGetChatSessionStateReply()
                        reply.chatID.value = state.chatID.rawValue
                        reply.generation = state.generation.rawValue
                        reply.lastIncludedSequence = state.lastIncludedSequence.rawValue
                        reply.committedCursor.rawValue = state.committedCursor.rawValue
                        reply.syncSnapshotEnvelope = try ChatSyncSnapshotEnvelope(snapshot: snapshot).encodedData()
                        reply.lifecycle = switch state.lifecycle {
                        case .ready: .ready
                        case .recovering: .recovering
                        case .closed: .closed
                        case .unavailable, .starting, .closing, .failed: .unspecified
                        }
                        reply.turnState = switch state.activeTurn?.state {
                        case .none, .queued, .terminal(.completed), .terminal(.cancelled): .idle
                        case .submitting, .responding, .awaitingPermission, .cancelling: .generating
                        case .terminal(.failed), .terminal(.interrupted): .failed
                        }
                        reply.queuedTurns = try GRPCStoreMapping.chatCount(state.queuedTurns.count, operation: operation)
                        reply.attentionCount = state.attention == .none ? 0 : 1
                        if let id = state.providerState.providerID { reply.providerID = id.rawValue }
                        if let id = state.providerState.modelID { reply.modelID = id.rawValue }
                        if let usage = state.usage {
                            reply.usage = try GRPCStoreMapping.chatUsage(input: usage.inputTokens, output: usage.outputTokens, total: usage.totalTokens)
                        }
                        reply.transcript = try state.transcriptOverlay.map(GRPCStoreMapping.chatTranscriptRow)
                        if let permission = state.pendingPermission {
                            reply.pendingPermission = .with {
                                $0.requestID = permission.requestID.rawValue
                                $0.summary = permission.title
                                $0.optionIds = permission.options.map { $0.id.rawValue }
                            }
                        }
                        return reply
                    } catch { throw GRPCStoreMapping.chatFailure(error, operation: operation) }
                },
                getChatDiagnostics: { _, request in
                    let operation = "GetChatDiagnostics"
                    do {
                        guard request.hasVersion else {
                            throw AppDaemonFailure(code: .invalidRequest, message: "\(operation) requires a version")
                        }
                        let chat = request.hasChatID
                            ? ChatDiagnosticCorrelation.Value(
                                rawValue: try GRPCStoreMapping.chatID(request.chatID, operation: operation).rawValue)
                            : nil
                        let legacyRequest = ChatDiagnosticSnapshotRequest(
                            version: Int(request.version),
                            chat: chat)
                        do {
                            try legacyRequest.validatingVersion()
                        } catch {
                            // The legacy boundary answers an unsupported
                            // version with a version-failure snapshot so the
                            // export can explain the daemon half was old.
                            let snapshot = await daemon.chatDiagnosticVersionFailureSnapshot()
                            return try GRPCStoreMapping.chatDiagnosticsReply(
                                snapshot: snapshot, exportReference: nil)
                        }
                        let export = await daemon.chatDiagnosticExport(chat: chat)
                        return try GRPCStoreMapping.chatDiagnosticsReply(
                            snapshot: export.snapshot,
                            exportReference: export.exportReference)
                    } catch {
                        throw GRPCStoreMapping.chatFailure(error, operation: operation)
                    }
                },
                resetChatDiagnostics: { _, request in
                    let operation = "ResetChatDiagnostics"
                    do {
                        let processIdentity = try GRPCStoreMapping.chatRequired(
                            request.processIdentity, field: "a process identity", operation: operation)
                        let exportReference = try GRPCStoreMapping.chatRequired(
                            request.exportReference, field: "an export reference", operation: operation)
                        guard request.hasVersion else {
                            throw AppDaemonFailure(code: .invalidRequest, message: "\(operation) requires a version")
                        }
                        let chat = request.hasChatID
                            ? ChatDiagnosticCorrelation.Value(
                                rawValue: try GRPCStoreMapping.chatID(request.chatID, operation: operation).rawValue)
                            : nil
                        let legacyRequest = ChatDiagnosticResetRequest(
                            version: Int(request.version),
                            chat: chat)
                        do {
                            try legacyRequest.validatingVersion()
                        } catch {
                            throw AppDaemonFailure(
                                code: .capabilityMismatch,
                                message: "\(operation) request version is unsupported")
                        }
                        do {
                            try await daemon.chatDiagnosticResetAcknowledging(
                                processIdentity: processIdentity,
                                exportReference: exportReference)
                        } catch let bindingError as DaemonChatDiagnosticResetBindingError {
                            // A stale acknowledgement must not rotate a newer
                            // ring, so the drain only happens on an exact echo.
                            let reason: String
                            switch bindingError {
                            case .noOutstandingExport:
                                reason = "\(operation) has no outstanding export to acknowledge"
                            case .bindingMismatch:
                                reason = "\(operation) acknowledgement does not match the outstanding export"
                            }
                            throw AppDaemonFailure(code: .capabilityMismatch, message: reason)
                        }
                        return .init()
                    } catch {
                        throw GRPCStoreMapping.chatFailure(error, operation: operation)
                    }
                },
                resolveChatPermission: { _, request in
                    let operation = "ResolveChatPermission"
                    do {
                        let wikiID = try GRPCStoreMapping.chatWikiID(request.hasWikiID ? request.wikiID : nil, operation: operation)
                        let chatID = try GRPCStoreMapping.chatID(request.hasChatID ? request.chatID : nil, operation: operation)
                        let requestID = PermissionRequestID(rawValue: try GRPCStoreMapping.chatRequired(
                            request.requestID, field: "a request ID", operation: operation))
                        guard request.decision != nil else {
                            throw AppDaemonFailure(code: .invalidRequest, message: "\(operation) requires a decision")
                        }
                        guard case .approve(let approval) = request.decision else {
                            throw AppDaemonFailure(
                                code: .capabilityMismatch,
                                message: "\(operation) resolves by an offered option; free-text rejection has no daemon path")
                        }
                        let host = try await daemon.ensureChatHost(wikiID: wikiID)
                        do {
                            try await host.resolvePermission(
                                chatID: chatID,
                                requestID: requestID,
                                optionID: approval.hasOptionID ? approval.optionID : nil)
                        } catch let error as DaemonChatError {
                            switch error {
                            case .noPendingPermission, .permissionRequestMismatch:
                                // The decision must bind to the pending
                                // request the daemon actually raised.
                                throw AppDaemonFailure(
                                    code: .capabilityMismatch,
                                    message: error.localizedDescription)
                            default:
                                throw error
                            }
                        }
                        return .init()
                    } catch {
                        throw GRPCStoreMapping.chatFailure(error, operation: operation)
                    }
                },
                stopChat: { _, request in
                    let operation = "StopChat"
                    do {
                        let wikiID = try GRPCStoreMapping.chatWikiID(request.hasWikiID ? request.wikiID : nil, operation: operation)
                        let chatID = try GRPCStoreMapping.chatID(request.hasChatID ? request.chatID : nil, operation: operation)
                        let host = try await daemon.ensureChatHost(wikiID: wikiID)
                        await host.stopChat(chatID: chatID)
                        return .init()
                    } catch { throw GRPCStoreMapping.chatFailure(error, operation: operation) }
                },
                startChat: { _, request in
                    let operation = "StartChat"
                    do {
                        let wikiID = try GRPCStoreMapping.chatWikiID(request.hasWikiID ? request.wikiID : nil, operation: operation)
                        let message = try GRPCStoreMapping.chatRequired(request.firstMessage, field: "a first message", operation: operation)
                        guard request.thinkingOptions.isEmpty else {
                            throw AppDaemonFailure(code: .capabilityMismatch, message: "StartChat cannot map provider thinking options to the legacy single override")
                        }
                        // An explicitly present but empty provider ID would
                        // otherwise create a chat and roll back; fail first.
                        if request.hasProviderID && request.providerID.isEmpty {
                            throw AppDaemonFailure(code: .invalidRequest, message: "StartChat providerId must not be empty")
                        }
                        let dto = ChatStartRequest(wikiID: wikiID, firstMessage: message,
                            providerId: request.hasProviderID ? ProviderID(rawValue: request.providerID) : nil,
                            modelId: request.hasModelID ? ModelID(rawValue: request.modelID) : nil)
                        let data = await daemon.startChatData(request: try JSONEncoder().encode(dto))
                        let reply = try GRPCStoreMapping.decodeChatReply(ChatStartReply.self, from: data, operation: operation)
                        try GRPCStoreMapping.checkChatReply(error: reply.error, operation: operation)
                        guard let id = reply.chatID, !id.rawValue.isEmpty else {
                            throw AppDaemonFailure(code: .invalidEnvelope, message: "StartChat reply omitted the chat ID")
                        }
                        return .with { $0.chatID.value = id.rawValue }
                    } catch { throw GRPCStoreMapping.chatFailure(error, operation: operation) }
                },
                continueChat: { _, request in
                    let operation = "ContinueChat"
                    do {
                        let wikiID = try GRPCStoreMapping.chatWikiID(request.hasWikiID ? request.wikiID : nil, operation: operation)
                        let chatID = try GRPCStoreMapping.chatID(request.hasChatID ? request.chatID : nil, operation: operation)
                        let dto = ChatContinueRequest(wikiID: wikiID, chatID: chatID, message: request.userText)
                        let data = await daemon.continueChatData(request: try JSONEncoder().encode(dto))
                        let reply = try GRPCStoreMapping.decodeChatReply(ChatErrorReply.self, from: data, operation: operation)
                        try GRPCStoreMapping.checkChatReply(error: reply.error, operation: operation)
                        return .init()
                    } catch { throw GRPCStoreMapping.chatFailure(error, operation: operation) }
                },
                sendChatMessage: { _, request in
                    let operation = "SendChatMessage"
                    do {
                        let wikiID = try GRPCStoreMapping.chatWikiID(request.hasWikiID ? request.wikiID : nil, operation: operation)
                        let chatID = try GRPCStoreMapping.chatID(request.hasChatID ? request.chatID : nil, operation: operation)
                        let dto = ChatMessageRequest(wikiID: wikiID, chatID: chatID, message: request.userText)
                        let data = await daemon.sendChatMessageData(request: try JSONEncoder().encode(dto))
                        let reply = try GRPCStoreMapping.decodeChatReply(ChatErrorReply.self, from: data, operation: operation)
                        try GRPCStoreMapping.checkChatReply(error: reply.error, operation: operation)
                        return .init()
                    } catch { throw GRPCStoreMapping.chatFailure(error, operation: operation) }
                },
                setChatConfigOption: { _, request in
                    let operation = "SetChatConfigOption"
                    do {
                        let wikiID = try GRPCStoreMapping.chatWikiID(request.hasWikiID ? request.wikiID : nil, operation: operation)
                        let chatID = try GRPCStoreMapping.chatID(request.hasChatID ? request.chatID : nil, operation: operation)
                        let option = try GRPCStoreMapping.chatRequired(request.optionID, field: "an option ID", operation: operation)
                        let value = try GRPCStoreMapping.chatRequired(request.valueID, field: "a value ID", operation: operation)
                        let dto = ChatConfigOptionRequest(wikiID: wikiID, chatID: chatID, option: option, value: value)
                        let data = await daemon.setChatConfigOptionData(request: try JSONEncoder().encode(dto))
                        let reply = try GRPCStoreMapping.decodeChatReply(ChatErrorReply.self, from: data, operation: operation)
                        try GRPCStoreMapping.checkChatReply(error: reply.error, operation: operation)
                        return .init()
                    } catch { throw GRPCStoreMapping.chatFailure(error, operation: operation) }
                },
                loadQueueTranscript: { _, request in
                    let id = try GRPCStoreMapping.queueItemID(request.itemID, present: request.hasItemID, operation: "LoadQueueTranscript")
                    do {
                        let result = try await daemon.performQueueOperation { await $0.loadTranscript(for: id) }
                        let rows = try result.value.map(GRPCStoreMapping.queueTranscriptRow)
                        let items = try result.value.map(GRPCTranscript.encode)
                        return .with {
                            $0.rows = rows
                            $0.items = items
                        }
                    } catch {
                        throw GRPCStoreMapping.queueFailure(error, operation: "LoadQueueTranscript")
                    }
                },
                loadQueueActivitySnapshots: { _, _ in
                    do {
                        let result = try await daemon.performQueueOperation { engine in
                            let activity = await engine.loadAllActivitySnapshots()
                            let snapshot = await engine.snapshot()
                            return (activity, snapshot)
                        }
                        let (activity, snapshot) = result.value
                        let rows = try (snapshot.activeItems + snapshot.recentItems).filter { activity[$0.id] != nil }.map { item in
                            var row = AppDaemonQueueActivityRow()
                            row.itemID.value = item.id.rawValue
                            row.kind = item.queue == .ingestion ? .ingestion : .transcription
                            row.state = switch item.state {
                            case .queued: .queued
                            case .running: .running
                            case .completed: .completed
                            case .failed: .failed
                            case .cancelled: .cancelled
                            }
                            if let detail = item.error { row.detail = detail }
                            row.updatedAt = try GRPCStoreMapping.queueTimestamp(milliseconds: item.finishedAt ?? item.startedAt ?? item.createdAt, operation: "LoadQueueActivitySnapshots")
                            return row
                        }
                        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.itemID.value, $0) })
                        return .with { reply in
                            reply.rows = activity.map { id, activity in
                                var row = byID[id.rawValue] ?? AppDaemonQueueActivityRow()
                                row.itemID.value = id.rawValue
                                if let usage = activity.usage { row.usage = GRPCSessionUsage.encode(usage) }
                                if let url = activity.logURL { row.logURL = url.absoluteString }
                                if let url = activity.debugURL { row.debugURL = url.absoluteString }
                                row.progressLog = activity.progressLog
                                return row
                            }
                        }
                    } catch {
                        throw GRPCStoreMapping.queueFailure(error, operation: "LoadQueueActivitySnapshots")
                    }
                },
                loadQueueReport: { _, request in
                    let id = try GRPCStoreMapping.queueItemID(request.itemID, present: request.hasItemID, operation: "LoadQueueReport")
                    do {
                        let result = try await daemon.performQueueOperation { engine in
                            let report = await engine.loadQueueReport(for: id)
                            let snapshot = await engine.snapshot()
                            return (report, (snapshot.activeItems + snapshot.recentItems).first { $0.id == id })
                        }
                        switch result.value.0 {
                        case .notReported: return .with { $0.notReported = .init() }
                        case .unavailable(let reason): return .with { $0.unavailable.reason = reason }
                        case .loaded(let report):
                            var output = try GRPCQueueReport.encode(report)
                            if let item = result.value.1, item.attempt == report.attemptID.attempt {
                                if let started = item.startedAt {
                                    output.startedAt = try GRPCStoreMapping.queueTimestamp(milliseconds: started, operation: "LoadQueueReport startedAt")
                                }
                                if let finished = item.finishedAt {
                                    output.finishedAt = try GRPCStoreMapping.queueTimestamp(milliseconds: finished, operation: "LoadQueueReport finishedAt")
                                }
                            }
                            if let summary = report.resultSummary {
                                output.sections = [.with { $0.title = "Summary"; $0.body = summary }]
                            }
                            return .with { $0.loaded = output }
                        }
                    } catch {
                        throw GRPCStoreMapping.queueFailure(error, operation: "LoadQueueReport")
                    }
                },
                loadQueueReportSummaries: { _, request in
                    let ids = try GRPCStoreMapping.queueReportSummaryIDs(request)
                    do {
                        let result = try await daemon.performQueueOperation { await $0.loadQueueReportSummaries(for: ids) }
                        switch result.value {
                        case .unavailable(let reason): return .with { $0.unavailableReason = reason }
                        case .loaded(let summaries):
                            var seen = Set<QueueItemID>()
                            let rows = try ids.compactMap { id -> AppDaemonQueueReportSummary? in
                                guard seen.insert(id).inserted, let summary = summaries[id] else { return nil }
                                return try GRPCQueueReport.encode(summary)
                            }
                            return .with { $0.summaries = rows }
                        }
                    } catch {
                        throw GRPCStoreMapping.queueFailure(error, operation: "LoadQueueReportSummaries")
                    }
                },
                autocomplete: { _, request in
                    let payload = try GRPCStoreMapping.autocompleteRequest(request)
                    let result = await daemon.searchData(request: payload)
                    return try GRPCStoreMapping.autocompleteReply(result)
                },
                upgradeSearchIndex: { session, request in
                    let (wikiID, payload) = try GRPCStoreMapping.upgradeSearchIndexRequest(request)
                    let result = try await grpcStoreResult(
                        daemon, session: session, wikiID: wikiID,
                        operation: DaemonStoreOperation.upgradeSearchIndex.rawValue, payload: payload)
                    return try GRPCStoreMapping.upgradeSearchIndexReply(result)
                },
                storeSmall: { session, request in
                    let wikiID = request.wikiID.value
                    let (operation, payload, stamp) = try GRPCStoreMapping.smallRequest(from: request)
                    let resultJSON = try await grpcStoreResult(
                        daemon, session: session, wikiID: wikiID, operation: operation, stamp: stamp, payload: payload)
                    let replyArm = try GRPCStoreMapping.smallReply(
                        operation: operation, resultJSON: resultJSON)
                    return AppDaemonStoreSmallReply.with {
                        $0.wikiID = request.wikiID
                        $0.operation = replyArm
                    }
                },
                storeList: { session, request in
                    let wikiID = request.wikiID.value
                    let (operation, payload) = try GRPCStoreMapping.listRequest(from: request)
                    let resultJSON = try await grpcStoreResult(
                        daemon, session: session, wikiID: wikiID, operation: operation, payload: payload)
                    let replyArm = try GRPCStoreMapping.listReply(
                        operation: operation, resultJSON: resultJSON)
                    return AppDaemonStoreListReply.with {
                        $0.wikiID = request.wikiID
                        $0.operation = replyArm
                    }
                },
                storeBlob: { session, request in
                    guard let arm = request.operation else {
                        throw AppDaemonFailure(
                            code: .invalidRequest, message: "StoreBlob carries no operation")
                    }
                    let wikiID = request.wikiID.value
                    // Resolve wire handle references through the calling
                    // session's staging scope: the wire carries only the id,
                    // the executor DTO needs the full handle (byte count +
                    // digest), and a session can never materialize another
                    // session's staged bytes.
                    let (operation, stamp, payload) = try GRPCStoreMapping.blobRequest(from: arm) { refID in
                        try daemon.storeCommandExecutor().payloadStaging.resolve(
                            id: String(decoding: refID, as: UTF8.self),
                            connectionID: session.connectionID)
                    }
                    let resultJSON = try await grpcStoreResult(
                        daemon, session: session, wikiID: wikiID, operation: operation, stamp: stamp, payload: payload)
                    let replyArm = try GRPCStoreMapping.blobReply(
                        operation: operation, resultJSON: resultJSON)
                    return AppDaemonStoreBlobReply.with {
                        $0.wikiID = request.wikiID
                        $0.operation = replyArm
                    }
                },
                storeMutation: { session, request in
                    try await grpcStoreMutation(daemon, session: session, request: request)
                },
                beginPayloadUpload: { session, request in
                    try await grpcBeginPayloadUpload(daemon, session: session, request: request)
                },
                // Chunk, commit, and read deliberately use the empty wiki ID:
                // the executor routes them by staging ID, not by wiki.
                appendPayloadChunk: { session, request in
                    _ = try await grpcStoreResult(
                        daemon, session: session, operation: DaemonStoreOperation.payloadChunk.rawValue,
                        payload: GRPCStoreMapping.stagingRequest(request))
                    return AppDaemonAppendPayloadChunkReply()
                },
                commitPayloadUpload: { session, request in
                    let result = try await grpcStoreResult(
                        daemon, session: session, operation: DaemonStoreOperation.payloadCommit.rawValue,
                        payload: GRPCStoreMapping.stagingRequest(request))
                    return try GRPCStoreMapping.commitPayloadUploadReply(result)
                },
                readPayloadChunk: { session, request in
                    let read = try GRPCStoreMapping.stagingRequest(request)
                    _ = try daemon.storeCommandExecutor().payloadStaging.resolve(
                        id: read.handleID, connectionID: session.connectionID)
                    let result = try await grpcStoreResult(
                        daemon, session: session, operation: DaemonStoreOperation.payloadRead.rawValue,
                        payload: GRPCStoreMapping.encodeLegacyRequest(read))
                    return try GRPCStoreMapping.readPayloadChunkReply(result)
                },
                resolveStoreOutcome: { session, request in
                    let resolve = try GRPCStoreMapping.resolveOutcomeRequest(request)
                    let result = try await grpcStoreResult(
                        daemon, session: session, wikiID: resolve.wikiID,
                        operation: DaemonStoreOperation.resolveOutcome.rawValue,
                        payload: GRPCStoreMapping.encodeLegacyRequest(resolve))
                    return try GRPCStoreMapping.resolveStoreOutcomeReply(result)
                },
                getStoreSinkHandshake: { _ in
                    let snapshot = try daemon.grpcSinkHandshake()
                    return .with {
                        $0.daemonEpoch = snapshot.daemonEpoch
                        $0.perWiki = snapshot.perWiki.map { watermark in
                            .with {
                                $0.wikiID.value = watermark.wikiID
                                $0.changeToken = watermark.changeToken
                                $0.lastSequence = watermark.lastSequence
                            }
                        }
                    }
                },
                getStoreSessionBootstrap: { session, request in
                    let wikiID = try GRPCStoreMapping.stagingWikiID(request.wikiID, present: request.hasWikiID)
                    let cursor = daemon.storeEvents.startCursor(wikiID: WikiID(rawValue: wikiID))
                    let result = try await grpcStoreResult(
                        daemon, session: session, wikiID: wikiID,
                        operation: DaemonStoreOperation.sessionBootstrap.rawValue)
                    return try GRPCStoreMapping.storeSessionBootstrapReply(
                        result, daemonEpoch: daemon.daemonEpoch,
                        eventCursorEpoch: cursor.epoch, eventCursorSequence: cursor.sequence)
                })
    handlers.storeEvents = { request, write in
        let wikiID = WikiID(rawValue: try GRPCStoreMapping.stagingWikiID(request.wikiID, present: request.hasWikiID))
        let coordinator = daemon.storeEvents
        let wakeups = coordinator.wakeups(wikiID: wikiID)
        var cursor = request.hasResumeCursor
            ? DaemonStoreEventCoordinator.Cursor(epoch: request.resumeCursor.epoch, sequence: request.resumeCursor.sequence)
            : coordinator.startCursor(wikiID: wikiID)
        defer { wakeups.finish() }
        var signals = wakeups.stream.makeAsyncIterator()
        do {
            repeat {
                while let event = try coordinator.nextEvent(wikiID: wikiID, cursor: &cursor) {
                    try Task.checkCancellation()
                    let batch = try event.batch.map(GRPCStoreMapping.mutationEvent)
                    try await write(.with {
                        $0.epoch = event.epoch
                        $0.sequence = event.sequence
                        $0.store = .with {
                            $0.wikiID.value = event.wikiID
                            $0.changeToken = event.changeToken
                            $0.batch = batch
                        }
                    })
                }
            } while await signals.next() != nil
        } catch DaemonStoreEventCoordinator.CursorError.resyncRequired {
            throw AppDaemonFailure(code: .resyncRequired, message: "Store event cursor is no longer available; reload authoritative state")
        }
    }
    return handlers
}
#endif

// Emit the startup log AFTER boot succeeded and immediately BEFORE resume() —
// `resume()` on a service listener never returns (it hands control to the
// system's run loop), so anything after it is unreachable in production. The
// "XPC service started" log line in particular is the first thing an operator
// greps for to confirm the service launched.
DebugLog.store("wikid: XPC service started, serving on \(WikiDaemonServiceName)")

listener.resume()

#else // Linux

// MARK: - Linux stdio JSON-RPC transport

// On Linux there is no XPC / launchd. The daemon reads line-delimited JSON-RPC
// requests from stdin and writes line-delimited JSON-RPC responses to stdout.
// This is the MVP transport for issue #754: "starts, opens a DB, serves — even
// if feature-incomplete." A richer transport (Unix domain socket, gRPC) is a
// follow-up.

// Resolve the container directory: (1) --container arg, (2) WIKI_CONTAINER_DIR
// env var, (3) ~/.local/share/selfdrivingwiki as a last-resort default.
let containerDirectory: URL
if let argPath = CommandLine.arguments.dropFirst().first(where: { !$0.hasPrefix("-") }),
   FileManager.default.fileExists(atPath: argPath) {
    containerDirectory = URL(fileURLWithPath: argPath, isDirectory: true)
} else if let envPath = ProcessInfo.processInfo.environment["WIKI_CONTAINER_DIR"],
          FileManager.default.fileExists(atPath: envPath) {
    containerDirectory = URL(fileURLWithPath: envPath, isDirectory: true)
} else {
    // Linux default — a conventional XDG-style data directory.
    let home = FileManager.default.homeDirectoryForCurrentUser
    let defaultDir = home.appendingPathComponent(".local/share/selfdrivingwiki", isDirectory: true)
    // createDirectory(withIntermediateDirectories:) succeeds when the dir
    // already exists, so a real failure here means permissions/disk — log it
    // rather than swallow silently (house rule: never bare try?).
    do {
        try FileManager.default.createDirectory(at: defaultDir, withIntermediateDirectories: true)
    } catch {
        DebugLog.store("wikid: failed to create default data directory \(defaultDir.path): \(error)")
    }
    containerDirectory = defaultDir
}
do {
    let extractorLayout = try ExtractorPackageStoreLayout(
        appGroupContainerRoot: containerDirectory,
        processRole: .daemon)
    // #1330: same startup orphan sweep as the XPC transport. On Linux the
    // sweep logs that it is unavailable and reaps nothing.
    ExtractorOrphanWrapperSweeper.reapOrphanWrappers(
        operationsRoot: extractorLayout.operationsRoot,
        currentSessionID: extractorLayout.processSessionID)
    try ExtractorDirectoryValidator.cleanupOperationSessions(
        layout: extractorLayout,
        scope: .staleSessions)
} catch {
    DebugLog.extraction("wikid: stale extractor operation cleanup failed: \(error)")
}

let daemon = WikiDaemon(
    containerDirectory: containerDirectory,
    testFixtureMakeStore: { try GRDBWikiStore(databaseURL: $0, sourceEmbeddingPolicy: $1) })

DebugLog.store("wikid: daemon started (Linux stdio transport), container=\(containerDirectory.path)")

// Simple line-delimited JSON-RPC loop.
// Request:  {"method": "listWikis", "id": 1, "params": {}}
// Response: {"id": 1, "result": <data>}   or   {"id": 1, "error": "..."}
//
// On Linux, FileHandle.standardOutput is the Sendable-accessible way to
// write to stdout — the raw `stdout` global is shared mutable state,
// which Swift 6 strict concurrency flags as unsafe (#754).
let standardOutput = FileHandle.standardOutput
func writeResponse(_ string: String) {
    if let data = string.data(using: .utf8) {
        standardOutput.write(data)
    }
}

while let line = readLine() {
    let parsed: [String: Any]? = line.data(using: .utf8).flatMap { data in
        DebugLog.trying("JSONSerialization.jsonObject", operation: {
            try JSONSerialization.jsonObject(with: data) as? [String: Any]
        })
    }
    let id = parsed?["id"]
    guard let req = parsed,
          let method = req["method"] as? String
    else {
        // Reconstruct the response with the id if we have one, else -1.
        let resp: [String: Any] = ["id": id ?? -1, "error": "invalid request"]
        if let data = DebugLog.trying("JSONSerialization.data", operation: { try JSONSerialization.data(withJSONObject: resp) }),
           let str = String(data: data, encoding: .utf8) {
            writeResponse(str)
        }
        continue
    }

    let params = req["params"] as? [String: Any] ?? [:]
    var result: Any? = nil
    var error: String? = nil

    switch method {
    case "listWikis":
        result = String(data: daemon.listWikis(), encoding: .utf8) ?? "[]"
    case "createWiki":
        let name = params["name"] as? String ?? ""
        if let data = daemon.testFixtureCreateWiki(name: name) {
            result = String(data: data, encoding: .utf8)
        } else {
            error = "createWiki failed"
        }
    case "deleteWiki":
        let idStr = params["id"] as? String ?? ""
        result = daemon.testFixtureDeleteWiki(id: WikiID(rawValue: idStr))
    case "renameWiki":
        let idStr = params["id"] as? String ?? ""
        let name = params["name"] as? String ?? ""
        result = daemon.renameWiki(id: WikiID(rawValue: idStr), name: name)
    case "resolveWiki":
        let selector = params["selector"] as? String ?? ""
        if let data = daemon.resolveWiki(selector: selector) {
            result = String(data: data, encoding: .utf8)
        } else {
            result = nil
        }
    case "openStore":
        let wikiID = WikiID(rawValue: params["wikiID"] as? String ?? "")
        result = await daemon.openStore(wikiID: wikiID)
    case "closeStore":
        let wikiID = WikiID(rawValue: params["wikiID"] as? String ?? "")
        await daemon.closeStore(wikiID: wikiID)
        result = nil
    case "changeToken":
        let wikiID = WikiID(rawValue: params["wikiID"] as? String ?? "")
        result = await daemon.changeToken(wikiID: wikiID)
    case "queueSnapshot":
        // Phase 0 scaffold: returns an empty JSON snapshot (no WikiFSEngine
        // on Linux — workload host is compiled out).
        result = "{}"
    case "registerEventSink":
        // No-op on Linux (no XPC event-sink transport). Logged for visibility.
        DebugLog.store("wikid: registerEventSink is a no-op on Linux")
        result = nil
    default:
        error = "unknown method: \(method)"
    }

    var resp: [String: Any] = ["id": id as Any]
    if let error {
        resp["error"] = error
    } else {
        resp["result"] = result as Any
    }

    if let data = DebugLog.trying("JSONSerialization.data", operation: { try JSONSerialization.data(withJSONObject: resp) }),
       let str = String(data: data, encoding: .utf8) {
        writeResponse(str)
    }
}

#endif
