#if os(macOS)
// pattern: Imperative Shell

import Foundation
import WikiCtlCore
import WikiDaemonContract
import WikiFSCore
import WikiFSEngine

@MainActor
final class DaemonTransportAppCoordinator {
    private enum Lifecycle {
        case idle
        case started
        case stopped
    }

    private let services: DaemonTransportServices
    private let bridge: DaemonTransportAppBridge
    private let queueController: LocalQueueRuntimeController
    private var replaceChatCoordinator: @MainActor (ChatDaemonCoordinator?) -> Void
    private let observeEvent: @MainActor (DaemonTransportEvent) -> Void
    private var lifecycle: Lifecycle = .idle
    private var eventTask: Task<Void, Never>?
    private var connectedCandidateID: DaemonTransportCandidateID?
    private var generation: UInt64 = 0

    init(
        services: DaemonTransportServices,
        bridge: DaemonTransportAppBridge,
        queueController: LocalQueueRuntimeController,
        replaceChatCoordinator: @escaping @MainActor (ChatDaemonCoordinator?) -> Void,
        observeEvent: @escaping @MainActor (DaemonTransportEvent) -> Void
    ) {
        self.services = services
        self.bridge = bridge
        self.queueController = queueController
        self.replaceChatCoordinator = replaceChatCoordinator
        self.observeEvent = observeEvent
    }

    func startIfNeeded() {
        guard lifecycle == .idle else { return }
        lifecycle = .started
        generation &+= 1
        eventTask = Task { [weak self, services] in
            let events = await services.events()
            guard let self, self.lifecycle == .started else { return }
            await services.startAdmission()
            for await event in events {
                guard !Task.isCancelled else { return }
                await self.handle(event)
            }
        }
    }

    func shutdown() async {
        guard lifecycle != .stopped else { return }
        lifecycle = .stopped
        generation &+= 1
        let task = eventTask
        eventTask = nil
        task?.cancel()
        await task?.value
        connectedCandidateID = nil
        replaceChatCoordinator(nil)
        await services.stop()
        await bridge.stop()
        observeEvent(.stopped)
    }

    private func handle(_ event: DaemonTransportEvent) async {
        guard lifecycle == .started else { return }
        observeEvent(event)
        switch event {
        case .awaitingAcceptance(let id):
            await acceptCandidate(id, generation: generation)
        case .connected(let id):
            connectedCandidateID = id
        case .candidateRejected(let id), .acceptanceExpired(let id):
            await bridge.remove(id, invalidate: false)
        case .disconnected:
            await handleInvalidation()
        case .interrupted(let id):
            await handleInterruption(id)
        case .stopped:
            lifecycle = .stopped
            eventTask = nil
            connectedCandidateID = nil
            replaceChatCoordinator(nil)
            await bridge.stop()
        case .reconnecting:
            break
        }
    }

    private func acceptCandidate(
        _ id: DaemonTransportCandidateID,
        generation expectedGeneration: UInt64
    ) async {
        guard isAdmitted(expectedGeneration),
              let connection = await bridge.resolve(id),
              isAdmitted(expectedGeneration) else {
            await services.acknowledge(.init(candidateID: id, outcome: .retry))
            return
        }

        let outcome = await reconnectOutcome(
            connection: connection,
            generation: expectedGeneration)
        guard isAdmitted(expectedGeneration) else {
            replaceChatCoordinator(nil)
            await bridge.remove(id, invalidate: false)
            return
        }
        switch outcome {
        case .connected:
            guard await bridge.markConnected(id) else {
                replaceChatCoordinator(nil)
                await services.acknowledge(.init(candidateID: id, outcome: .retry))
                return
            }
        case .retry, .localFallbackReady:
            // `.localFallbackReady` is no longer produced: the app never
            // owns a local queue engine (Phase 4). The arm stays for the
            // shared outcome enum's exhaustiveness.
            await bridge.remove(id, invalidate: false)
        }
        await services.acknowledge(.init(candidateID: id, outcome: outcome))
    }

    private func reconnectOutcome(
        connection: WikiDaemonConnection,
        generation expectedGeneration: UInt64
    ) async -> DaemonTransportAcceptanceOutcome {
        do {
            let session = try await DaemonGRPCSession.bootstrap(connection: connection)
            var retained = false
            defer { if !retained { session.close() } }
            let ownershipClient = GRPCQueueOwnershipClient(session: session)
            guard let epoch = try await ownershipClient.servingEpoch(),
                  isAdmitted(expectedGeneration) else { return .retry }

            let workloadClient = try DaemonWorkloadClient(connection: connection)
            let commands = GRPCQueueSession(client: session) {
                try await DaemonGRPCSession.bootstrap(connection: connection)
            }
            let makeEndpoint: @MainActor (QueueOwnershipEpoch) -> (
                endpoint: LocalQueueRuntimeController.DaemonEndpoint,
                chatCoordinator: ChatDaemonCoordinator
            ) = { epoch in
                let eventSink = DaemonQueueEventSink()
                // Queue and chat live events ride the daemon's gRPC
                // SubscribeEvents stream (families QUEUE + CHAT) through the
                // session-scoped feed — the same re-admission seam as the
                // queue commands. No XPC event-sink registration.
                let feed = GRPCQueueEventFeed(session: commands)
                eventSink.attach(feed)
                let proxy = XPCQueueEngineProxy(
                    workloadClient: workloadClient,
                    eventSink: eventSink,
                    queueCommands: GRPCQueueCommandClient(session: commands))
                return (
                    .init(client: proxy, epoch: epoch),
                    ChatDaemonCoordinator(
                        client: GRPCChatCommands(session: commands, workload: workloadClient),
                        eventSink: eventSink))
            }

            if case .daemonOwnershipUnresolved(let expectedEpoch, _) = queueController.state {
                // The app cannot fall back to a local runtime (Phase 4):
                // only a fresh daemon epoch resolves the unresolved state.
                guard epoch != expectedEpoch else { return .retry }
                let daemon = makeEndpoint(epoch)
                guard isAdmitted(expectedGeneration) else { return .retry }
                let accepted = await queueController.replaceUnresolvedDaemon(
                    daemon.endpoint,
                    expectedEpoch: expectedEpoch)
                guard isAdmitted(expectedGeneration) else { return .retry }
                if accepted {
                    replaceChatCoordinator(daemon.chatCoordinator)
                    retained = true
                }
                return accepted ? .connected : .retry
            }

            let daemon = makeEndpoint(epoch)
            guard isAdmitted(expectedGeneration) else { return .retry }
            let accepted = await queueController.activateDaemon(daemon.endpoint)
            guard isAdmitted(expectedGeneration) else { return .retry }
            if accepted {
                replaceChatCoordinator(daemon.chatCoordinator)
                retained = true
            }
            return accepted ? .connected : .retry
        } catch {
            DebugLog.store("WikiFSApp: reconnect queue transition failed: \(error)")
            return .retry
        }
    }

    private func isAdmitted(_ expectedGeneration: UInt64) -> Bool {
        lifecycle == .started && generation == expectedGeneration && !Task.isCancelled
    }

    private func handleInvalidation() async {
        let id = connectedCandidateID
        connectedCandidateID = nil
        if let id {
            await bridge.remove(id, invalidate: false)
        } else {
            DebugLog.store("WikiFSApp: daemon disconnected before candidate state was published")
        }
        replaceChatCoordinator(nil)
        guard case .daemonActive(let epoch) = queueController.state else {
            DebugLog.store("WikiFSApp: daemon disconnected — local queue ownership remains local")
            return
        }
        DebugLog.store("WikiFSApp: daemon disconnected — queue ownership is unresolved")
        await queueController.daemonOwnershipBecameUnresolved(
            expectedEpoch: epoch,
            reason: "Daemon connection was invalidated")
    }

    private func handleInterruption(_ id: DaemonTransportCandidateID) async {
        guard id == connectedCandidateID,
              let connection = await bridge.resolve(id) else { return }
        DebugLog.store("WikiFSApp: daemon interrupted — rebuilding chat on a fresh gRPC session over the same connection")
        do {
            let session = try await DaemonGRPCSession.bootstrap(connection: connection)
            var retained = false
            defer { if !retained { session.close() } }
            // Same shape as the reconnect path: session-scoped commands that
            // re-bootstrap on the same XPC connection when the daemon
            // revokes the interrupted session.
            let commands = GRPCQueueSession(client: session) {
                try await DaemonGRPCSession.bootstrap(connection: connection)
            }
            // The XPC workload client stays only for the three chat RPCs the
            // schema cannot carry (see GRPCChatCommands.workload).
            let workloadClient = try DaemonWorkloadClient(connection: connection)
            let eventSink = DaemonQueueEventSink()
            // Same shape as the connect path: live events ride the gRPC
            // families stream; session revocation re-bootstraps inside the
            // feed's consume loop.
            let feed = GRPCQueueEventFeed(session: commands)
            eventSink.attach(feed)
            replaceChatCoordinator(ChatDaemonCoordinator(
                client: GRPCChatCommands(session: commands, workload: workloadClient),
                eventSink: eventSink))
            retained = true
        } catch {
            replaceChatCoordinator(nil)
            DebugLog.store("WikiFSApp: interrupt re-registration failed: \(error)")
        }
    }
}
#endif
