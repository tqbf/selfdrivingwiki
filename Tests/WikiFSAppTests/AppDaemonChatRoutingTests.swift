#if os(macOS)
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import Testing
import WikiCtlCore
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiFSTypes
@testable import WikiFS
@testable import WikiFSEngine

/// Contract for the Phase 3 chat move of `plans/single-application-api.md`.
///
/// Two layers:
///
/// 1. Behavioral: the real `GRPCChatCommands` drives the chat RPCs —
///    `StartChat`, `ContinueChat`, `SendChatMessage`, and the three XPC-gap
///    RPCs `GetChatDiagnostics`, `ResetChatDiagnostics`,
///    `ResolveChatPermission` — through a real gRPC session against an
///    in-process provider with recording handlers, and the tests assert the
///    mapped request fields, the decoded replies, and the typed rejections.
///    No source-text match can fake these.
/// 2. Source contract: every chat request path routes through the gRPC
///    session (the transport interruption fallback included), and no chat
///    request dispatches through the XPC workload client. Assertions run on
///    comment-stripped source, so a matching line cannot live in a comment.
@Suite(.serialized, .timeLimit(.minutes(2)))
struct AppDaemonChatRoutingTests {

    /// The chat ID the recording provider answers `StartChat` with; the
    /// test asserts `GRPCChatCommands.startChat` returns exactly this value,
    /// proving the reply's chat-ID mapping.
    static let recordedChatID = "recorded-chat-id"

    // MARK: - Source helpers

    static func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/WikiFSAppTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
    }

    static func chatCoordinatorSource() throws -> String {
        try codeWithoutComments(String(
            contentsOf: repoRoot()
                .appendingPathComponent("Sources/WikiFS/Chats/ChatDaemonCoordinator.swift"),
            encoding: .utf8))
    }

    static func transportSource() throws -> String {
        try codeWithoutComments(String(
            contentsOf: repoRoot()
                .appendingPathComponent("Sources/WikiFS/Queue/DaemonTransportAppCoordinator.swift"),
            encoding: .utf8))
    }

    /// The source with `//` comment text removed, so a containment or count
    /// assertion cannot be satisfied by a matching comment. The strip is
    /// deliberately simple and errs strict: a string literal containing
    /// `//` on the same line loses its tail, which can only remove matches,
    /// never fabricate one.
    static func codeWithoutComments(_ source: String) -> String {
        source
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in
                let text = String(line)
                guard let range = text.range(of: "//") else { return text }
                return String(text[..<range.lowerBound])
            }
            .joined(separator: "\n")
    }

    // MARK: - In-process gRPC fixture

    /// Records the mapped proto requests `GRPCChatCommands` sends, so the
    /// tests can assert the wire mapping field by field.
    final class ChatRequestRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var startRequests: [AppDaemonStartChatRequest] = []
        private var continueRequests: [AppDaemonContinueChatRequest] = []
        private var sendRequests: [AppDaemonSendChatMessageRequest] = []
        private var diagnosticsRequests: [AppDaemonGetChatDiagnosticsRequest] = []
        private var resetRequests: [AppDaemonResetChatDiagnosticsRequest] = []
        private var resolveRequests: [AppDaemonResolveChatPermissionRequest] = []

        func record(start: AppDaemonStartChatRequest) {
            lock.withLock { startRequests.append(start) }
        }

        func record(continue request: AppDaemonContinueChatRequest) {
            lock.withLock { continueRequests.append(request) }
        }

        func record(send: AppDaemonSendChatMessageRequest) {
            lock.withLock { sendRequests.append(send) }
        }

        func record(diagnostics request: AppDaemonGetChatDiagnosticsRequest) {
            lock.withLock { diagnosticsRequests.append(request) }
        }

        func record(reset request: AppDaemonResetChatDiagnosticsRequest) {
            lock.withLock { resetRequests.append(request) }
        }

        func record(resolve request: AppDaemonResolveChatPermissionRequest) {
            lock.withLock { resolveRequests.append(request) }
        }

        func firstStart() -> AppDaemonStartChatRequest? {
            lock.withLock { startRequests.first }
        }

        func firstContinue() -> AppDaemonContinueChatRequest? {
            lock.withLock { continueRequests.first }
        }

        func firstSend() -> AppDaemonSendChatMessageRequest? {
            lock.withLock { sendRequests.first }
        }

        func firstDiagnostics() -> AppDaemonGetChatDiagnosticsRequest? {
            lock.withLock { diagnosticsRequests.first }
        }

        func firstReset() -> AppDaemonResetChatDiagnosticsRequest? {
            lock.withLock { resetRequests.first }
        }

        func firstResolve() -> AppDaemonResolveChatPermissionRequest? {
            lock.withLock { resolveRequests.first }
        }
    }

    /// The default recording handlers: the three XPC-gap chat RPCs answer
    /// with typed replies the tests can decode, and every request is
    /// recorded for field-by-field mapping assertions.
    static func recordingHandlers(_ recorder: ChatRequestRecorder) -> AppDaemonServiceProvider.Handlers {
        var handlers = AppDaemonServiceProvider.Handlers(
            startChat: { _, request in
                recorder.record(start: request)
                return .with { $0.chatID.value = recordedChatID }
            },
            continueChat: { _, request in
                recorder.record(continue: request)
                return .init()
            },
            sendChatMessage: { _, request in
                recorder.record(send: request)
                return .init()
            })
        handlers.getChatDiagnostics = { _, request in
            recorder.record(diagnostics: request)
            return try GRPCStoreMapping.chatDiagnosticsReply(
                snapshot: fixtureDiagnosticSnapshot,
                exportReference: fixtureExportReference)
        }
        handlers.resetChatDiagnostics = { _, request in
            recorder.record(reset: request)
            return .init()
        }
        handlers.resolveChatPermission = { _, request in
            recorder.record(resolve: request)
            return .init()
        }
        return handlers
    }

    /// The fixture's daemon snapshot: one redacted event plus retention and
    /// summary values the decode test pins.
    static let fixtureDiagnosticSnapshot = ChatDiagnosticSnapshotEnvelope(
        process: .init(source: .daemon),
        generatedAt: Date(timeIntervalSince1970: 1_000),
        events: [
            .init(
                process: .init(source: .daemon),
                sequence: .init(7),
                timestamp: Date(timeIntervalSince1970: 1_001),
                stage: .syncAcceptance,
                payload: .init(correlation: .init(), detail: "fixture-daemon-sync"),
                outcome: .accepted),
        ],
        droppedRecordCount: 2,
        droppedByteCount: 96,
        summary: ["runtime": "fixture-daemon"])

    /// The export reference the fixture's reply carries; the reset test
    /// asserts the acknowledgement echoes it.
    static let fixtureExportReference = "fixture-export-reference"

    /// Serve the provider on a fresh Unix socket, connect a real
    /// `AppDaemonSessionClient` through the full bootstrap handshake, wrap
    /// it in a `GRPCQueueSession`, and hand the real `GRPCChatCommands` to
    /// the test. Override `handlers` to answer with typed rejections.
    static func withFixture(
        handlers providerHandlers: ((ChatRequestRecorder) -> AppDaemonServiceProvider.Handlers)? = nil,
        _ run: @escaping @Sendable (GRPCChatCommands, ChatRequestRecorder) async throws -> Void
    ) async throws {
        // Keep the Unix socket path below Darwin's length limit, as in
        // GRPCStoreSubscriptionTests.
        let suffix = String(UUID().uuidString.prefix(8))
        let directory = URL(fileURLWithPath: "/tmp/ws-\(suffix)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Chat routing fixture cleanup failed: \(error)") }
        }

        let sessions = DaemonSessionStore()
        let bearer = String(repeating: "a", count: 64)
        let bootstrap = String(repeating: "b", count: 64)
        sessions.seedBootstrapForFixtures(
            bootstrapHex: bootstrap, sessionHex: bearer,
            connectionID: "chat-routing-fixture")

        let recorder = ChatRequestRecorder()
        let handlers = providerHandlers.map { $0(recorder) } ?? recordingHandlers(recorder)
        let provider = AppDaemonServiceProvider(
            store: sessions, hub: DaemonRegistryEventHub(), handlers: handlers)

        let socketPath = directory.appendingPathComponent("chat-routing.sock").path
        let serverTransport = HTTP2ServerTransport.Posix(
            address: .unixDomainSocket(path: socketPath), transportSecurity: .plaintext)
        let server = GRPCServer(transport: serverTransport, services: [provider])
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.serve() }
            // Runs after the body finishes and both clients have closed,
            // so teardown never cancels the server under a live client.
            defer { group.cancelAll() }

            // `serve()` binds the socket concurrently with this task, so
            // the client must not dial until the listener is ready. Gate
            // on real readiness: wait for the socket path to exist, then
            // prove the listener SERVES with a cheap probe bootstrap
            // (admit + capabilities) on a throwaway client. Bounded at
            // 10 s with ~20 ms between attempts — well inside the suite's
            // 2-minute timeLimit. Task.sleep keeps the cooperative pool
            // free; no unbounded continuation, no blocking call.
            let readinessDeadline = ContinuousClock.now + .seconds(10)
            var probe: AppDaemonSessionClient?
            defer { probe?.close() }
            while ContinuousClock.now < readinessDeadline {
                if FileManager.default.fileExists(atPath: socketPath) {
                    if probe == nil {
                        probe = try AppDaemonSessionClient(admission: AppDaemonAdmission(
                            socketPath: socketPath, bootstrapCredentialHex: bootstrap,
                            daemonInstanceID: sessions.daemonInstanceID,
                            expiresAt: Date().addingTimeInterval(120)))
                    }
                    do {
                        // A failed bootstrap publishes no session state,
                        // so the probe retries cleanly.
                        try await probe?.bootstrap()
                        break
                    } catch {
                        // The listener is not serving yet; retry.
                    }
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            guard probe?.authenticatedInstanceID != nil else {
                throw AppDaemonFailure(
                    code: .unavailable,
                    message: "chat-routing fixture listener never became ready")
            }

            let admission = AppDaemonAdmission(
                socketPath: socketPath, bootstrapCredentialHex: bootstrap,
                daemonInstanceID: sessions.daemonInstanceID,
                expiresAt: Date().addingTimeInterval(60))
            let sessionClient = try AppDaemonSessionClient(admission: admission)
            defer { sessionClient.close() }
            try await sessionClient.bootstrap()
            let queueSession = GRPCQueueSession(client: sessionClient, bootstrap: nil)
            try await run(GRPCChatCommands(session: queueSession), recorder)
        }
    }

    // MARK: - Behavioral: the moved RPCs, driven end to end

    @Test("startChat maps the legacy request fields and consumes the reply chat ID")
    func startChatMapsLegacyRequestAndConsumesTheReplyChatID() async throws {
        try await Self.withFixture { commands, recorder in
            let request = ChatStartRequest(
                wikiID: WikiID(rawValue: "routing-wiki"),
                firstMessage: "First message",
                providerId: ProviderID(rawValue: "routing-provider"),
                modelId: ModelID(rawValue: "routing-model"),
                configuredThinkingOptionID: ChatConfigurationValueID(rawValue: "high"))
            let chatID = try await commands.startChat(request)
            #expect(
                chatID == ChatID(rawValue: Self.recordedChatID),
                "startChat must return the reply's authoritative chat ID")

            let mapped = try #require(recorder.firstStart(), "the provider received no StartChat request")
            #expect(mapped.wikiID.value == "routing-wiki")
            #expect(mapped.firstMessage == "First message")
            #expect(mapped.providerID == "routing-provider")
            #expect(mapped.modelID == "routing-model")
            #expect(
                mapped.thinkingOptions[GRPCChatSubmission.thinkingSelectionKey] == "high",
                "the configured thinking option must ride the schema's thinking-options map")
        }
    }

    @Test("continueChat maps the wiki, chat, and user text")
    func continueChatMapsWikiChatAndUserText() async throws {
        try await Self.withFixture { commands, recorder in
            try await commands.continueChat(ChatContinueRequest(
                wikiID: WikiID(rawValue: "routing-wiki"),
                chatID: ChatID(rawValue: "persisted-chat"),
                message: "Continue this chat"))

            let mapped = try #require(recorder.firstContinue(), "the provider received no ContinueChat request")
            #expect(mapped.wikiID.value == "routing-wiki")
            #expect(mapped.chatID.value == "persisted-chat")
            #expect(mapped.userText == "Continue this chat")
        }
    }

    @Test("sendChatMessage maps the wiki, chat, and user text")
    func sendChatMessageMapsWikiChatAndUserText() async throws {
        try await Self.withFixture { commands, recorder in
            try await commands.sendChatMessage(
                wikiID: WikiID(rawValue: "routing-wiki"),
                chatID: ChatID(rawValue: "live-chat"),
                message: "Follow-up turn")

            let mapped = try #require(recorder.firstSend(), "the provider received no SendChatMessage request")
            #expect(mapped.wikiID.value == "routing-wiki")
            #expect(mapped.chatID.value == "live-chat")
            #expect(mapped.userText == "Follow-up turn")
        }
    }

    // MARK: - Behavioral: the XPC-gap RPCs, driven end to end

    @Test("chatDiagnosticSnapshot maps the request and decodes the full reply envelope")
    func chatDiagnosticSnapshotMapsTheRequestAndDecodesTheReply() async throws {
        try await Self.withFixture { commands, recorder in
            let correlation = ChatDiagnosticCorrelation.Value(rawValue: "routing-diag-chat")
            let export = try await commands.chatDiagnosticSnapshot(.init(chat: correlation))

            let mapped = try #require(
                recorder.firstDiagnostics(),
                "the provider received no GetChatDiagnostics request")
            #expect(mapped.chatID.value == "routing-diag-chat")
            #expect(mapped.version == UInt32(ChatDiagnosticTypes.currentVersion))

            // The FULL legacy envelope decodes from the bytes field: events,
            // generated-at, dropped record AND byte counts, and the summary
            // map all survive.
            #expect(export.envelope.process.source == .daemon)
            #expect(export.envelope.generatedAt == Date(timeIntervalSince1970: 1_000))
            #expect(export.envelope.droppedRecordCount == 2)
            #expect(export.envelope.droppedByteCount == 96)
            #expect(export.envelope.summary["runtime"] == "fixture-daemon")
            #expect(export.envelope.events.map(\.payload.detail) == ["fixture-daemon-sync"])

            // The binding echoes the reply, ready for the acknowledgement.
            #expect(export.binding?.exportReference == Self.fixtureExportReference)
            #expect(export.binding?.processIdentity == export.envelope.process.instanceID.uuidString)
        }
    }

    @Test("resetChatDiagnostics echoes the export binding")
    func resetChatDiagnosticsEchoesTheExportBinding() async throws {
        try await Self.withFixture { commands, recorder in
            let correlation = ChatDiagnosticCorrelation.Value(rawValue: "routing-reset-chat")
            let export = try await commands.chatDiagnosticSnapshot(.init(chat: correlation))
            let binding = try #require(export.binding, "the fixture reply carries a binding")
            try await commands.resetChatDiagnostics(.init(chat: correlation), acknowledging: binding)

            let mapped = try #require(
                recorder.firstReset(),
                "the provider received no ResetChatDiagnostics request")
            #expect(mapped.processIdentity == binding.processIdentity)
            #expect(mapped.exportReference == binding.exportReference)
            #expect(mapped.version == UInt32(ChatDiagnosticTypes.currentVersion))
            #expect(mapped.chatID.value == "routing-reset-chat")
        }
    }

    @Test("resolveChatPermission maps the request identity and the offered option")
    func resolveChatPermissionMapsTheRequestIDAndDecision() async throws {
        try await Self.withFixture { commands, recorder in
            try await commands.resolveChatPermission(ChatPermissionResolveRequest(
                wikiID: WikiID(rawValue: "routing-wiki"),
                chatID: ChatID(rawValue: "live-chat"),
                optionId: "allow-once",
                approve: true,
                requestID: PermissionRequestID(rawValue: "permission-tool-call-1")))

            let mapped = try #require(
                recorder.firstResolve(),
                "the provider received no ResolveChatPermission request")
            #expect(mapped.wikiID.value == "routing-wiki")
            #expect(mapped.chatID.value == "live-chat")
            #expect(mapped.requestID == "permission-tool-call-1")
            #expect(
                mapped.decision == .approve(.with { $0.optionID = "allow-once" }),
                "the offered option rides the decision's approve arm")
        }
    }

    @Test("the three RPCs surface the daemon's typed rejections")
    func typedDaemonRejectionsSurfaceAsAppDaemonFailures() async throws {
        func rejectingHandlers() -> AppDaemonServiceProvider.Handlers {
            var handlers = AppDaemonServiceProvider.Handlers()
            handlers.getChatDiagnostics = { _, _ in
                throw AppDaemonFailure(code: .capabilityMismatch, message: "diagnostics version unsupported")
            }
            handlers.resetChatDiagnostics = { _, _ in
                throw AppDaemonFailure(code: .capabilityMismatch, message: "stale acknowledgement")
            }
            handlers.resolveChatPermission = { _, _ in
                throw AppDaemonFailure(code: .capabilityMismatch, message: "stale request identity")
            }
            return handlers
        }
        try await Self.withFixture(handlers: { _ in rejectingHandlers() }) { commands, _ in
            func failure(of operation: @Sendable () async throws -> Void) async -> AppDaemonFailure? {
                do {
                    try await operation()
                    Issue.record("Expected the daemon rejection to surface.")
                    return nil
                } catch let failure as AppDaemonFailure {
                    return failure
                } catch {
                    Issue.record("unexpected error type: \(error)")
                    return nil
                }
            }
            let diagnostics = await failure {
                _ = try await commands.chatDiagnosticSnapshot(.init(chat: nil))
            }
            #expect(diagnostics?.code == .capabilityMismatch)
            let reset = await failure {
                try await commands.resetChatDiagnostics(
                    .init(chat: nil),
                    acknowledging: .init(processIdentity: "p", exportReference: "r"))
            }
            #expect(reset?.code == .capabilityMismatch)
            let resolve = await failure {
                try await commands.resolveChatPermission(ChatPermissionResolveRequest(
                    wikiID: WikiID(rawValue: "routing-wiki"),
                    chatID: ChatID(rawValue: "live-chat"),
                    optionId: "allow-once",
                    approve: true,
                    requestID: PermissionRequestID(rawValue: "permission-tool-call-1")))
            }
            #expect(resolve?.code == .capabilityMismatch)
        }
    }

    @Test("an undecodable snapshot envelope is a typed invalid-envelope failure")
    func undecodableEnvelopeIsATypedFailure() async throws {
        try await Self.withFixture(handlers: { recorder in
            var handlers = Self.recordingHandlers(recorder)
            handlers.getChatDiagnostics = { _, _ in
                .with { $0.snapshotEnvelope = Data("not-json".utf8) }
            }
            return handlers
        }) { commands, _ in
            do {
                _ = try await commands.chatDiagnosticSnapshot(.init(chat: nil))
                Issue.record("Expected the corrupt envelope to be rejected.")
            } catch let failure as AppDaemonFailure {
                #expect(failure.code == .invalidEnvelope)
            } catch {
                Issue.record("unexpected error type: \(error)")
            }
        }
    }

    // MARK: - Source contract (comment-stripped)

    @Test("GRPCChatCommands routes StartChat, ContinueChat, and SendChatMessage through the gRPC session")
    func movedChatRPCsRouteThroughTheSession() throws {
        let source = try AppDaemonChatRoutingTests.chatCoordinatorSource()
        // The coordinator seam requires the three moved RPCs, so a future
        // transport cannot drop them.
        for requirement in [
            "func startChat(_ request: ChatStartRequest) async throws -> ChatID",
            "func continueChat(_ request: ChatContinueRequest) async throws",
            "func sendChatMessage(wikiID: WikiID, chatID: ChatID, message: String) async throws",
        ] {
            #expect(
                source.contains(requirement),
                "the ChatDaemonCommands seam must require \(requirement)")
        }
        // GRPCChatCommands dispatches each moved RPC through the gRPC
        // session's typed stub.
        for rpc in ["startChat", "continueChat", "sendChatMessage"] {
            #expect(
                source.contains("client.\(rpc)("),
                "GRPCChatCommands must route \(rpc) through the gRPC session")
            #expect(
                !source.contains("workload.\(rpc)"),
                "\(rpc) must not fall back to the XPC workload client")
        }
    }

    @Test("the diagnostics and permission RPCs route through the gRPC session")
    func diagnosticsAndPermissionRPCsRouteThroughTheSession() throws {
        let source = try AppDaemonChatRoutingTests.chatCoordinatorSource()
        // The coordinator seam carries the three RPCs with their binding
        // shapes, so a future transport cannot drop them.
        for requirement in [
            "func chatDiagnosticSnapshot(_ request: ChatDiagnosticSnapshotRequest) async throws -> ChatDaemonDiagnosticExport",
            "func resetChatDiagnostics(",
            "func resolveChatPermission(_ request: ChatPermissionResolveRequest) async throws",
        ] {
            #expect(
                source.contains(requirement),
                "the ChatDaemonCommands seam must require \(requirement)")
        }
        // GRPCChatCommands dispatches each RPC through the gRPC session's
        // typed stub.
        for rpc in ["getChatDiagnostics", "resetChatDiagnostics", "resolveChatPermission"] {
            #expect(
                source.contains("client.\(rpc)("),
                "GRPCChatCommands must route \(rpc) through the gRPC session")
        }
        // No XPC workload dispatch survives in the coordinator: the XPC
        // selectors stay declared for later cleanup, but no chat request
        // path calls them.
        #expect(
            !source.contains("workload."),
            "no chat request path may dispatch through the XPC workload client")
        #expect(
            !source.contains("DaemonWorkloadClient"),
            "the ChatDaemonCommands seam must not require the XPC workload client")
    }

    @Test("the transport interruption fallback rebuilds chat on a gRPC session")
    func interruptionFallbackUsesTheSession() throws {
        let source = try AppDaemonChatRoutingTests.transportSource()
        // Both chat wirings — the reconnect path and the interruption
        // fallback — construct the coordinator on GRPCChatCommands.
        let chatCommandWirings = source.matches(of: /(GRPCChatCommands\(session:)/).map { String($0.output.1) }
        #expect(
            chatCommandWirings.count == 2,
            "expected the reconnect and interruption chat wirings on GRPCChatCommands, found \(chatCommandWirings.count)")
        // The XPC workload client survives only for the event-sink
        // registration; it must never back a chat coordinator.
        #expect(
            !source.contains("client: workloadClient"),
            "the interruption fallback must not rebuild chat on the bare XPC workload client")
        #expect(
            !source.contains("workload:"),
            "GRPCChatCommands takes no XPC workload client argument anymore")
    }
}
#endif
