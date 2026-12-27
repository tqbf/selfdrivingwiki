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
/// 1. Behavioral: the real `GRPCChatCommands` drives `StartChat`,
///    `ContinueChat`, and `SendChatMessage` through a real gRPC session
///    against an in-process provider with recording handlers, and the tests
///    assert the mapped request fields and the reply's chat-ID consumption.
///    No source-text match can fake these.
/// 2. Source contract: the coordinator's XPC workload client survives only
///    for the three chat RPCs whose schema messages cannot carry the engine
///    requirements (#1496), and the transport interruption fallback rebuilds
///    chat on a gRPC session. Assertions run on comment-stripped source, so
///    a matching line cannot live in a comment.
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

        func record(start: AppDaemonStartChatRequest) {
            lock.withLock { startRequests.append(start) }
        }

        func record(continue request: AppDaemonContinueChatRequest) {
            lock.withLock { continueRequests.append(request) }
        }

        func record(send: AppDaemonSendChatMessageRequest) {
            lock.withLock { sendRequests.append(send) }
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
    }

    /// Serve the provider on a fresh Unix socket, connect a real
    /// `AppDaemonSessionClient` through the full bootstrap handshake, wrap
    /// it in a `GRPCQueueSession`, and hand the real `GRPCChatCommands` to
    /// the test. The XPC workload client satisfies the seam only; the moved
    /// RPCs never touch it.
    static func withFixture(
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
        let handlers = AppDaemonServiceProvider.Handlers(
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
            let workload = try DaemonWorkloadClient(socketContainerDirectory: directory)
            try await run(GRPCChatCommands(session: queueSession, workload: workload), recorder)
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

    @Test("the XPC workload client survives only for the three schema-unmapped chat RPCs")
    func workloadEscapeHatchStaysScoped() throws {
        let source = try AppDaemonChatRoutingTests.chatCoordinatorSource()
        // Exactly three workload dispatches remain: GetChatDiagnostics,
        // ResetChatDiagnostics, and ResolveChatPermission. The daemon
        // answers them over gRPC with typed capability-mismatch failures
        // (#1496), so routing them through the session would break
        // permission approval and diagnostics exports.
        let workloadDispatches = source.matches(of: /(try await workload\.[A-Za-z]+)/).map {
            String($0.output.1)
        }
        #expect(
            workloadDispatches.count == 3,
            "unexpected XPC workload chat dispatches: \(workloadDispatches)")
        for rpc in ["chatDiagnosticSnapshot", "resetChatDiagnostics", "resolveChatPermission"] {
            #expect(
                workloadDispatches.contains { $0.contains("workload.\(rpc)") },
                "the unmapped RPC \(rpc) must keep its XPC workload dispatch")
        }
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
        // The bare XPC workload client must never back a chat coordinator.
        #expect(
            !source.contains("client: workloadClient"),
            "the interruption fallback must not rebuild chat on the bare XPC workload client")
    }
}
#endif
