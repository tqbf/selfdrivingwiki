#if os(macOS)
import Foundation
import Testing
@testable import WikiCtlCore
import WikiDaemonContract
import WikiDaemonGRPCContract
import WikiFSCore
import WikiFSEngine
@testable import WikiFS
@testable import wikid

@MainActor
@Suite("Daemon health monitor adapter", .serialized, .timeLimit(.minutes(1)))
struct DaemonHealthMonitorAdapterTests {
    @Test func initialStateIsDisconnected() {
        let monitor = DaemonHealthMonitor(services: ServiceRecorder().services)
        #expect(monitor.state == .disconnected)
        #expect(!monitor.isMonitoring)
    }

    @Test func connectedReconnectingAndDisconnectedEventsMapDeterministically() {
        let monitor = DaemonHealthMonitor(services: ServiceRecorder().services)
        let id = DaemonTransportCandidateID()
        monitor.start()
        monitor.consume(.reconnecting)
        #expect(monitor.state == .reconnecting)
        monitor.consume(.awaitingAcceptance(id))
        #expect(monitor.state == .reconnecting)
        monitor.consume(.connected(id))
        #expect(monitor.state == .connected)
        monitor.consume(.disconnected(id))
        #expect(monitor.state == .disconnected)
    }

    @Test func forceReconnectForwardsWithoutDuplicateDisconnect() async {
        let recorder = ServiceRecorder()
        let monitor = DaemonHealthMonitor(services: recorder.services)
        monitor.start()
        monitor.consume(.disconnected(nil))
        await monitor.forceReconnect()
        await monitor.forceReconnect()
        #expect(await recorder.reconnectCount == 2)
        #expect(monitor.state == .disconnected)
    }

    @Test func interruptionDoesNotFlapConnectedPresentation() {
        let monitor = DaemonHealthMonitor(services: ServiceRecorder().services)
        let id = DaemonTransportCandidateID()
        monitor.start()
        monitor.consume(.connected(id))
        monitor.consume(.interrupted(id))
        #expect(monitor.state == .connected)
    }

    /// Phase 3 item 4: a REMOTE store call's transport-level failure feeds
    /// the SAME state machine as the transport events (the wiki-window
    /// reconnecting banner), and the first successful call stands it back
    /// down. No new UI state is introduced.
    @Test func storeTransportDegradationFeedsTheExistingStateMachine() {
        let monitor = DaemonHealthMonitor(services: ServiceRecorder().services)
        monitor.start()
        monitor.consume(.connected(DaemonTransportCandidateID()))
        #expect(monitor.state == .connected)

        monitor.noteStoreTransportDegraded()
        #expect(monitor.state == .reconnecting)
        // The episode latch lives in the store client; repeated degraded
        // signals stay in the same state (setState dedupes).
        monitor.noteStoreTransportDegraded()
        #expect(monitor.state == .reconnecting)

        monitor.noteStoreTransportRecovered()
        #expect(monitor.state == .connected)
    }

    @Test func stopPreventsLaterEventUpdates() {
        let monitor = DaemonHealthMonitor(services: ServiceRecorder().services)
        monitor.start()
        monitor.consume(.connected(DaemonTransportCandidateID()))
        monitor.stop()
        monitor.consume(.reconnecting)
        #expect(monitor.state == .connected)
        #expect(!monitor.isMonitoring)
    }

    @Test func stoppedEventLeavesFinalDisconnectedState() {
        let monitor = DaemonHealthMonitor(services: ServiceRecorder().services)
        monitor.start()
        monitor.consume(.connected(DaemonTransportCandidateID()))
        monitor.consume(.stopped)
        #expect(monitor.state == .disconnected)
        #expect(!monitor.isMonitoring)
    }
}

private actor ServiceRecorder {
    private(set) var reconnectCount = 0

    nonisolated var services: DaemonTransportServices {
        DaemonTransportServices(
            startAdmission: {},
            acknowledge: { _ in },
            requestManualReconnect: { [weak self] in await self?.recordReconnect() },
            events: { AsyncStream { $0.finish() } },
            availability: { .idle },
            stop: {})
    }

    private func recordReconnect() { reconnectCount += 1 }
}

/// Characterization tests for the gRPC health boundary: the probe is a full
/// session bootstrap (XPC admission → channel connect → exchange →
/// capabilities) raced against the caller's timeout bound.
struct WikiDaemonConnectionHealthTests {
    /// An in-process XPC listener exporting the fixture daemon's
    /// `WikiDaemonExporter` — the XPC leg of the connection is genuinely up;
    /// whether the gRPC path answers is decided by what the fixture daemon
    /// has installed. The delegate is returned because `NSXPCListener`'s
    /// `delegate` property is a weak reference — the caller must hold it for
    /// the fixture's lifetime.
    private func makeFixtureConnection(
        daemon: WikiDaemon
    ) throws -> (connection: WikiDaemonConnection, listener: NSXPCListener, delegate: NSObject) {
        let listener = NSXPCListener.anonymous()
        final class ExportDelegate: NSObject, NSXPCListenerDelegate {
            let exporter: WikiDaemonExporter
            init(exporter: WikiDaemonExporter) { self.exporter = exporter }

            func listener(
                _ listener: NSXPCListener,
                shouldAcceptNewConnection newConnection: NSXPCConnection
            ) -> Bool {
                newConnection.exportedInterface =
                    NSXPCInterface(with: WikiDaemonProtocol.self)
                newConnection.exportedObject = exporter
                newConnection.resume()
                return true
            }
        }
        let delegate = ExportDelegate(exporter: WikiDaemonExporter(daemon: daemon))
        listener.delegate = delegate
        listener.resume()

        let xpc = NSXPCConnection(listenerEndpoint: listener.endpoint)
        xpc.remoteObjectInterface = NSXPCInterface(with: WikiDaemonProtocol.self)
        xpc.resume()
        return (WikiDaemonConnection(connection: xpc), listener, delegate)
    }

    @Test("healthCheck reports healthy when the fixture daemon's gRPC path answers")
    func healthCheckSucceedsWhenGRPCServes() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-ok-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let daemon = WikiDaemon(containerDirectory: directory)
        defer { Task { await daemon.shutdown() } }

        // The fixture daemon serves a REAL gRPC endpoint: admission mints a
        // session for a live listener, and the bootstrap's capabilities
        // check answers. Readiness lags the listener bind, so poll the
        // probe itself with a bounded wait.
        let coordinator = try DaemonGRPCAdmissionCoordinator(
            containerDirectory: directory,
            listWikisHandler: { AppDaemonListWikisReply() },
            registryMutations: makeGRPCStoreHandlers(daemon: daemon),
            // The same full-request enqueue the production mounts run; this
            // fixture never submits jobs, but the coordinator requires the
            // real wiring shape.
            wikiAPIEnqueueRequest: { session, request, dedupeKey in
                let input = QueueItemRequest(
                    queue: request.queue, wikiID: request.wikiID,
                    payload: request.payload, dedupeKey: dedupeKey,
                    retryOfJobID: request.retryOfJobID)
                try await daemon.prepareWiki(input.wikiID)
                let result = try await daemon.performQueueOperation {
                    try await $0.enqueue(input)
                }
                return result.value
            })
        daemon.installGRPCAdmissionCoordinator(coordinator)

        let (connection, listener, delegate) = try makeFixtureConnection(daemon: daemon)
        defer {
            _ = delegate // NSXPCListener.delegate is weak — hold it to scope exit
            listener.invalidate()
            connection.invalidate()
            Task { await coordinator.stop() }
        }

        let start = Date()
        var healthy = false
        var probeFailure: String?
        while Date().timeIntervalSince(start) < 10 {
            do {
                let client = try await DaemonGRPCSession.bootstrap(connection: connection)
                client.close()
                healthy = true
                break
            } catch {
                probeFailure = String(describing: error)
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        if !healthy {
            Issue.record("probe never succeeded; last bootstrap failure: \(probeFailure ?? "nil")")
        }
        #expect(healthy, "the probe must answer true once the gRPC path serves")
        #expect(Date().timeIntervalSince(start) < 30)
    }

    @Test("healthCheck reports degraded when XPC is up but the gRPC path is not")
    func healthCheckFailsWhenGRPCPathIsDown() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-down-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let daemon = WikiDaemon(containerDirectory: directory)
        defer { Task { await daemon.shutdown() } }

        // NO gRPC coordinator installed: admission answers
        // `endpointAvailable == false` — the XPC leg is up, the gRPC path is
        // down, and the probe must report unhealthy.
        let (connection, listener, delegate) = try makeFixtureConnection(daemon: daemon)
        defer {
            _ = delegate // NSXPCListener.delegate is weak — hold it to scope exit
            listener.invalidate()
            connection.invalidate()
        }

        let healthy = await connection.healthCheck(timeout: 10)
        #expect(!healthy, "XPC up + gRPC down must report unhealthy")
    }

    @Test func healthCheckReturnsFalseForInvalidatedConnection() async throws {
        let connection = try #require(try? WikiDaemonConnection.connect())
        connection.invalidate()
        #expect(await connection.healthCheck(timeout: 2) == false)
    }

    @Test func setInvalidationHandlerIsCallable() throws {
        let connection = try #require(try? WikiDaemonConnection.connect())
        connection.setInvalidationHandler {}
        connection.invalidate()
    }

    @Test func healthCheckTimeoutParameterIsRespected() async throws {
        let connection = try #require(try? WikiDaemonConnection.connect())
        let start = Date()
        _ = await connection.healthCheck(timeout: 1)
        #expect(Date().timeIntervalSince(start) < 30)
    }

    @Test func serviceNameMatchesXPCBundleIdentifier() {
        #expect(WikiDaemonConnection.serviceName == WikiIdentifiers.daemonServiceID)
        #expect(!WikiDaemonConnection.serviceName.isEmpty)
        #expect(WikiDaemonConnection.serviceName.contains("."))
    }

    @Test func daemonServiceIDDefaultsToAppBundleIDSuffix() {
        let config = try? String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("signing/local.config"),
            encoding: .utf8)
        if config?.contains("DAEMON_BUNDLE_ID=") != true {
            #expect(WikiIdentifiers.daemonServiceID.hasSuffix(".wikid"))
        }
    }
}
#endif
