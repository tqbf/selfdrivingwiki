#if os(macOS)
import Foundation
import Testing

/// Source contract for the Phase 3 chat move of
/// `plans/single-application-api.md`: the chat coordinator routes chat
/// request/response RPCs through the app–daemon gRPC session, and the XPC
/// workload client survives only for the three chat RPCs whose schema
/// messages cannot carry the engine requirements (#1496). The transport
/// interruption fallback must rebuild chat on a gRPC session too, so no
/// chat request path runs on the bare XPC workload client.
@Suite("App Daemon chat gRPC routing")
struct AppDaemonChatRoutingTests {

    static func chatCoordinatorSource() throws -> String {
        try String(
            contentsOf: AppDaemonProtoCoverageTests.repoRoot()
                .appendingPathComponent("Sources/WikiFS/Chats/ChatDaemonCoordinator.swift"),
            encoding: .utf8)
    }

    static func transportSource() throws -> String {
        try String(
            contentsOf: AppDaemonProtoCoverageTests.repoRoot()
                .appendingPathComponent("Sources/WikiFS/Queue/DaemonTransportAppCoordinator.swift"),
            encoding: .utf8)
    }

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
