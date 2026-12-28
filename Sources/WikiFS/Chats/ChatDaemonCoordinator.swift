#if os(macOS)
import Foundation
import Observation
import WikiCtlCore
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiFSCore
import WikiFSEngine

/// The chat command surface the coordinator wraps. `GRPCChatCommands`
/// conforms; tests inject a stub. Extracted as a protocol so the
/// coordinator's registry + routing + rehydration logic is unit-testable
/// without a live daemon connection.
public protocol ChatDaemonCommands: AnyObject, Sendable {
    func submitChatTurn(_ request: ChatSubmitRequest) async throws -> ChatID
    /// Start a new chat from a first message. The daemon assigns the chat ID.
    func startChat(_ request: ChatStartRequest) async throws -> ChatID
    /// Restart a persisted chat with a new user turn (the session is gone).
    func continueChat(_ request: ChatContinueRequest) async throws
    /// Send a follow-up turn to an already-live chat session.
    func sendChatMessage(wikiID: WikiID, chatID: ChatID, message: String) async throws
    func stopChat(wikiID: WikiID, chatID: ChatID) async throws
    func chatSessionState(wikiID: WikiID, chatID: ChatID) async throws -> ChatSyncSnapshot
    /// The daemon half of a redacted diagnostic export, with the export
    /// binding the reset acknowledgement must echo.
    func chatDiagnosticSnapshot(_ request: ChatDiagnosticSnapshotRequest) async throws -> ChatDaemonDiagnosticExport
    /// Acknowledge a successfully written export by echoing its binding.
    func resetChatDiagnostics(
        _ request: ChatDiagnosticResetRequest,
        acknowledging binding: ChatDaemonDiagnosticExportBinding
    ) async throws
    func resolveChatPermission(_ request: ChatPermissionResolveRequest) async throws
    func setChatConfigOption(_ request: ChatConfigOptionRequest) async throws
}

/// The daemon's export binding: the reset acknowledgement echoes it, so a
/// stale acknowledgement cannot rotate a newer ring.
public struct ChatDaemonDiagnosticExportBinding: Sendable, Hashable {
    public let processIdentity: String
    public let exportReference: String

    public init(processIdentity: String, exportReference: String) {
        self.processIdentity = processIdentity
        self.exportReference = exportReference
    }
}

/// The daemon half of a diagnostic snapshot: the legacy envelope plus the
/// binding the reset acknowledgement must carry. `binding` is nil only when
/// the daemon served no export (its version-failure snapshot) — there is
/// nothing to acknowledge, so no reset may be sent.
public struct ChatDaemonDiagnosticExport: Sendable {
    public let envelope: ChatDiagnosticSnapshotEnvelope
    public let binding: ChatDaemonDiagnosticExportBinding?

    public init(
        envelope: ChatDiagnosticSnapshotEnvelope,
        binding: ChatDaemonDiagnosticExportBinding?
    ) {
        self.envelope = envelope
        self.binding = binding
    }
}

final class GRPCChatCommands: ChatDaemonCommands {
    /// The app–daemon gRPC session. Every chat request path routes through
    /// this session; no chat request uses XPC.
    private let session: GRPCQueueSession

    init(session: GRPCQueueSession) {
        self.session = session
    }

    func submitChatTurn(_ request: ChatSubmitRequest) async throws -> ChatID {
        let reply = try await session.call { client in try await client.submitChatTurn(.with {
            $0.wikiID.value = request.wikiID.rawValue
            $0.submission = GRPCChatSubmission.encode(request.submission)
            if let id = request.chatID {
                $0.existing.value = id.rawValue
            } else {
                $0.draft = .with {
                    if let provider = request.providerId { $0.providerID = provider.rawValue }
                    if let model = request.modelId { $0.modelID = model.rawValue }
                    if let thinking = request.configuredThinkingOptionID {
                        $0.thinkingOptions[GRPCChatSubmission.thinkingSelectionKey] = thinking.rawValue
                    }
                }
            }
        }) }
        return try GRPCStoreMapping.chatID(reply.hasChatID ? reply.chatID : nil, operation: "SubmitChatTurn reply")
    }

    func startChat(_ request: ChatStartRequest) async throws -> ChatID {
        let reply = try await session.call { client in try await client.startChat(.with {
            $0.wikiID.value = request.wikiID.rawValue
            $0.firstMessage = request.firstMessage
            if let provider = request.providerId { $0.providerID = provider.rawValue }
            if let model = request.modelId { $0.modelID = model.rawValue }
            // Schema-shaped thinking overrides. The daemon's StartChat
            // handler answers a non-empty map with a typed
            // capability-mismatch failure until it can map the overrides to
            // the engine's single configured option (#1496) — never drop
            // the caller's choice silently.
            if let thinking = request.configuredThinkingOptionID {
                $0.thinkingOptions[GRPCChatSubmission.thinkingSelectionKey] = thinking.rawValue
            }
        }) }
        return try GRPCStoreMapping.chatID(reply.hasChatID ? reply.chatID : nil, operation: "StartChat reply")
    }

    func continueChat(_ request: ChatContinueRequest) async throws {
        try await session.call { client in try await client.continueChat(.with {
            $0.wikiID.value = request.wikiID.rawValue
            $0.chatID.value = request.chatID.rawValue
            $0.userText = request.message
        }) }
    }

    func sendChatMessage(wikiID: WikiID, chatID: ChatID, message: String) async throws {
        try await session.call { client in try await client.sendChatMessage(.with {
            $0.wikiID.value = wikiID.rawValue
            $0.chatID.value = chatID.rawValue
            $0.userText = message
        }) }
    }

    func stopChat(wikiID: WikiID, chatID: ChatID) async throws {
        try await session.call { client in try await client.stopChat(.with {
            $0.wikiID.value = wikiID.rawValue
            $0.chatID.value = chatID.rawValue
        }) }
    }

    func chatSessionState(wikiID: WikiID, chatID: ChatID) async throws -> ChatSyncSnapshot {
        let reply = try await session.call { client in try await client.getChatSessionState(.with {
            $0.wikiID.value = wikiID.rawValue
            $0.chatID.value = chatID.rawValue
        }) }
        let snapshot: ChatSyncSnapshot
        do {
            snapshot = try ChatSyncSnapshotEnvelope.decodeData(reply.syncSnapshotEnvelope)
        } catch {
            throw AppDaemonFailure(code: .unavailable, message: "Invalid chat sync snapshot")
        }
        let state = snapshot.projection
        guard state.chatID == chatID, reply.chatID.value == chatID.rawValue,
              reply.hasGeneration, reply.generation == state.generation.rawValue,
              reply.hasLastIncludedSequence, reply.lastIncludedSequence == state.lastIncludedSequence.rawValue,
              reply.hasCommittedCursor, reply.committedCursor.rawValue == state.committedCursor.rawValue else {
            throw AppDaemonFailure(code: .unavailable, message: "Chat sync checkpoint does not match the snapshot")
        }
        return snapshot
    }

    /// The redacted daemon snapshot over gRPC. The reply carries the FULL
    /// legacy snapshot envelope as bytes, and — when the daemon served a
    /// real export — the binding the reset acknowledgement must echo. A
    /// decode failure or an unsupported envelope version is a typed failure
    /// the coordinator maps to a snapshot outcome.
    func chatDiagnosticSnapshot(_ request: ChatDiagnosticSnapshotRequest) async throws -> ChatDaemonDiagnosticExport {
        let reply = try await session.call { client in try await client.getChatDiagnostics(.with {
            if let chat = request.chat { $0.chatID.value = chat.rawValue }
            $0.version = UInt32(request.version)
        }) }
        guard !reply.snapshotEnvelope.isEmpty else {
            throw AppDaemonFailure(
                code: .invalidEnvelope,
                message: "Invalid GetChatDiagnostics reply: no snapshot envelope")
        }
        let envelope: ChatDiagnosticSnapshotEnvelope
        do {
            envelope = try JSONDecoder().decode(
                ChatDiagnosticSnapshotEnvelope.self,
                from: Data(reply.snapshotEnvelope))
        } catch {
            throw AppDaemonFailure(code: .invalidEnvelope, message: "Invalid chat diagnostics snapshot")
        }
        do {
            try envelope.validatingVersion()
        } catch {
            throw AppDaemonFailure(
                code: .capabilityMismatch,
                message: "Chat diagnostics snapshot version is unsupported")
        }
        let binding = reply.exportReference.isEmpty
            ? nil
            : ChatDaemonDiagnosticExportBinding(
                processIdentity: reply.processIdentity,
                exportReference: reply.exportReference)
        return ChatDaemonDiagnosticExport(envelope: envelope, binding: binding)
    }

    /// Acknowledge a written export. The request echoes the binding the
    /// daemon handed out with the export, so the daemon drains its ring only
    /// for the export that actually reached its destination.
    func resetChatDiagnostics(
        _ request: ChatDiagnosticResetRequest,
        acknowledging binding: ChatDaemonDiagnosticExportBinding
    ) async throws {
        try await session.call { client in try await client.resetChatDiagnostics(.with {
            $0.processIdentity = binding.processIdentity
            $0.exportReference = binding.exportReference
            $0.version = UInt32(request.version)
            if let chat = request.chat { $0.chatID.value = chat.rawValue }
        }) }
    }

    func resolveChatPermission(_ request: ChatPermissionResolveRequest) async throws {
        try await session.call { client in try await client.resolveChatPermission(.with {
            $0.wikiID.value = request.wikiID.rawValue
            $0.chatID.value = request.chatID.rawValue
            if let requestID = request.requestID { $0.requestID = requestID.rawValue }
            // The decision rides the offered option the caller picked: the
            // daemon's runtime applies the option's own kind (allow, deny,
            // cancel), so an option-based denial still binds through the
            // approve arm exactly like the legacy boundary resolving by
            // option alone.
            $0.approve = .with {
                if !request.optionId.isEmpty { $0.optionID = request.optionId }
            }
        }) }
    }

    func setChatConfigOption(_ request: ChatConfigOptionRequest) async throws {
        try await session.call { client in try await client.setChatConfigOption(.with {
            $0.wikiID.value = request.wikiID.rawValue
            $0.chatID.value = request.chatID.rawValue
            $0.optionID = request.option
            $0.valueID = request.value
        }) }
    }
}

/// App-side coordinator for daemon-hosted chat sessions (Phase C4).
///
/// Owns the per-chat `RemoteChatSession` registry, routes chat event envelopes
/// demuxed by `DaemonQueueEventSink`, wraps the five current chat XPC commands behind
/// typed Swift methods, and rehydrates sessions from the daemon's live state.
/// This is the replacement for the per-wiki chat `AgentLauncher` — after C4
/// the app no longer runs chat in-process; the daemon owns every chat session.
///
/// Injected via the SwiftUI environment (see `ChatDaemonCoordinatorKey`).
/// The environment value is `nil` while transport starts or reconnects.
/// `ChatDetailView` renders a reconnecting state because the daemon is the
/// single chat owner and the app has no local fallback.
///
/// **Live indicator aggregate:** the coordinator tracks the set of chatIDs the
/// daemon reports as running (from `chatState` envelopes), even for chats the
/// app has not opened. `isChatGenerating(_:)` / `anyChatGenerating` back the sidebar
/// + chats-list "responding…" indicators that previously read
    /// the session's `chatID` / `runState`.
@MainActor
@Observable
public final class ChatDaemonCoordinator {

    private let client: ChatDaemonCommands
    private let eventSink: DaemonQueueEventSink
    private let diagnosticTrace: ChatDiagnosticTrace
    private let providersConfigurationDirectory: URL?

    /// chat key → mirror session. The draft (.newChat) state uses `.draft`.
    private var sessions: [ChatSessionKey: RemoteChatSession] = [:]

    /// chat id → the daemon export binding from the most recent successful
    /// GetChatDiagnostics. The reset acknowledgement must echo it. A chat
    /// with no binding (the daemon served no export) sends no reset: there
    /// is nothing to acknowledge, and an unbound reset could not prove which
    /// export it closes out.
    private var diagnosticExportBindings: [ChatID: ChatDaemonDiagnosticExportBinding] = [:]

    /// chat id → owning wiki, recorded wherever the coordinator learns the
    /// pairing (session creation, rehydration). `route(chatID:update:)` only
    /// receives a chat id, so this map is how a tool-call completion reaches
    /// the wiki whose store must reload.
    ///
    /// Internal (not private) so tests can register an Observation tracker on
    /// it: `session(wikiID:for:)` runs inside view bodies, and a test must be
    /// able to prove a repeated lookup does not publish a mutation here.
    var chatWikiIDs: [ChatID: WikiID] = [:]

    /// Fired when a chat update carries a tool call that just reached a
    /// TERMINAL state for a chat whose owning wiki is known. An agent's shell
    /// tool may have committed writes to the wiki database from OUTSIDE this
    /// process (e.g. a `wikictl` run) — writes the app's own store events
    /// cannot see. The app wires this through
    /// ``WikiChangeBridge/noteSuspectedExternalWrite(forWikiID:)`` so the
    /// on-screen model reloads exactly like a cross-process change
    /// notification would have made it. Without this hint the sidebar and the
    /// chat link resolver stay stale until the next launch.
    var onSuspectedExternalWrite: (@MainActor (WikiID) -> Void)?

    /// Tool-call ids whose TERMINAL state already fired the hint above, keyed
    /// by chat (tool-call ids are unique per chat, not globally). One hint per
    /// tool call — later updates keep carrying the same terminal item, and a
    /// rehydrate replays committed rows, so the set collapses all repeats.
    /// Bounded per chat; on overflow the chat's set resets, which can re-hint
    /// at most once — a reload is idempotent.
    private var notedTerminalToolCallIDs: [ChatID: Set<ToolCallID>] = [:]
    private static let toolCallDedupCapacityPerChat = 512

    /// chatIDs the daemon currently reports as **generating** (from `chatState`
    /// envelopes), regardless of whether the app has an open session for them.
    /// Lets the sidebar badge a chat the daemon is answering (e.g. one started
    /// via `wikictl`) that the user hasn't opened here.
    ///
    /// Deliberately NOT `isRunning`. For an interactive chat session
    /// `AgentLauncher.isRunning` means "the agent process is alive **across
    /// turns**" (see its declaration: "SPAWN COMMIT: process is alive.
    /// isRunning = true (process alive across turns)"), so it stays true while
    /// the session sits idle waiting for your next message. `isGenerating` is
    /// the per-turn flag — set when a message is sent, cleared on the terminal
    /// `.result`/`.messageStop` — and `AgentLauncher` states the contract
    /// outright: "Every UI spinner / Stop affordance keys off this rather than
    /// the raw `isRunning`."
    private var generatingChatIDs: Set<ChatID> = []

    /// Bumped whenever `generatingChatIDs` changes, so SwiftUI views that badge
    /// chats (the sidebar list) re-render when a chat starts or stops
    /// answering. The set is private and read only inside `isChatGenerating(_:)`,
    /// which the table data source calls *outside* SwiftUI's tracked body — so
    /// a dedicated observable signal is the only way the sidebar learns a chat
    /// finished (otherwise the "responding…" badge sticks forever).
    public private(set) var runningStateToken: Int = 0

    private var routerTask: Task<Void, Never>?
    private var providerConfigObserver: ProviderConfigChangeObserver?

    init(
        client: ChatDaemonCommands,
        eventSink: DaemonQueueEventSink,
        diagnosticTrace: ChatDiagnosticTrace = ChatDiagnostics.appTrace,
        providersConfigurationDirectory: URL? = nil
    ) {
        // Intentionally non-`public` — `DaemonQueueEventSink` is internal, so
        // the coordinator can only be constructed from within the WikiFS module
        // (the app wires it in `WikiFSApp`; tests inject a stub `ChatDaemonCommands`).
        self.client = client
        self.eventSink = eventSink
        self.diagnosticTrace = diagnosticTrace
        self.providersConfigurationDirectory = providersConfigurationDirectory
        startRouting()
        providerConfigObserver = ProviderConfigChangeObserver { [weak self] in
            self?.reloadProviderConfigurationIfNeeded()
        }
    }

    // MARK: - Session registry

    /// Get-or-create the `RemoteChatSession` for a chat id. `nil` chatID
    /// returns the shared draft-state session (the `.newChat` composer).
    ///
    /// Called from view bodies (`WikiDetailView.chatSurface`), so it must not
    /// mutate observable state when nothing changed: an unconditional
    /// `chatWikiIDs[chatID] = wikiID` fired a mutation notification on every
    /// body evaluation, which invalidated the calling view each frame and
    /// pegged the main thread re-rendering the chat surface (2026-10-03
    /// live regression). Write only when the pairing actually changes.
    public func session(wikiID: WikiID, for chatID: ChatID?) -> RemoteChatSession {
        let key: ChatSessionKey = chatID.map(ChatSessionKey.chat) ?? .draft
        if let chatID, chatWikiIDs[chatID] != wikiID {
            chatWikiIDs[chatID] = wikiID
        }
        if let existing = sessions[key] { return existing }
        let session = providersConfigurationDirectory.map {
            RemoteChatSession(chatID: key, providersConfigurationDirectory: $0)
        } ?? RemoteChatSession(chatID: key)
        wireSessionCallbacks(session, wikiID: wikiID)
        sessions[key] = session
        return session
    }

    /// Reload every known draft, idle, restored, and live mirror after a
    /// committed provider-sidecar generation becomes visible.
    func reloadProviderConfigurationIfNeeded() {
        for session in sessions.values {
            let loaded = AgentProvidersConfig.loadOrSeed(
                from: session.resolveProvidersContainerDirectory())
            guard loaded.generation != session.providerConfiguration.generation else { continue }
            session.refreshProvidersConfig()
        }
    }

    /// Activation repair for notifications missed while the app was suspended.
    func applicationDidBecomeActive() {
        reloadProviderConfigurationIfNeeded()
    }

    /// Builds the redacted app/daemon diagnostic artifact for an existing chat.
    /// Request failures become an explicit app-side snapshot event so exports
    /// explain whether the daemon half was unavailable, malformed, or old.
    /// A served export's binding is retained for the acknowledgement.
    func diagnosticSnapshot(for chatID: ChatID?) async -> ChatDiagnosticMergedSnapshot {
        let correlation = chatID.map { ChatDiagnosticCorrelation.Value(rawValue: $0.rawValue) }
        let app = diagnosticTrace.snapshot(
            chat: correlation,
            summary: ["sync": "app-coordinator", "chat": correlation?.rawValue ?? "draft"]
        )
        guard let chatID else { return ChatDiagnosticSnapshotMerge.merge(app: app, daemon: nil) }
        do {
            let export = try await client.chatDiagnosticSnapshot(.init(chat: correlation))
            diagnosticExportBindings[chatID] = export.binding
            return ChatDiagnosticSnapshotMerge.merge(app: app, daemon: export.envelope)
        } catch let failure as AppDaemonFailure {
            diagnosticExportBindings[chatID] = nil
            let outcome: ChatDiagnosticOutcome
            switch failure.code {
            case .deadlineExceeded: outcome = .timeout
            case .invalidEnvelope: outcome = .decodeFailure
            case .capabilityMismatch: outcome = .versionFailure
            default: outcome = .failed
            }
            _ = diagnosticTrace.record(
                stage: .syncAcceptance,
                outcome: outcome,
                payload: .init(correlation: .init(chat: correlation), detail: "daemon-diagnostic-snapshot")
            )
            let updated = diagnosticTrace.snapshot(chat: correlation)
            return ChatDiagnosticSnapshotMerge.merge(app: updated, daemon: nil)
        } catch {
            diagnosticExportBindings[chatID] = nil
            _ = diagnosticTrace.record(
                stage: .syncAcceptance,
                outcome: .failed,
                payload: .init(correlation: .init(chat: correlation), detail: "daemon-diagnostic-snapshot")
            )
            return ChatDiagnosticSnapshotMerge.merge(app: diagnosticTrace.snapshot(chat: correlation), daemon: nil)
        }
    }

    /// Requests the app/daemon snapshot through the normal coordinator path,
    /// then writes the redacted artifact to the caller-provided destination.
    /// A written artifact immediately retires both fingerprint epochs. The
    /// daemon reset still drains both rings on success; a failed reset retains
    /// retry evidence without reusing an exported fingerprint key.
    func copyDiagnostics(
        for chatID: ChatID?,
        write: (Data) throws -> Void
    ) async throws {
        let snapshot = await diagnosticSnapshot(for: chatID)
        let exporter = ChatDiagnosticExporter(trace: diagnosticTrace)
        try await exporter.copy(snapshot, write: write)
        try await acknowledgeDaemonDiagnosticExport(for: chatID, exporter: exporter)
        exporter.resetAfterSuccessfulExport()
    }

    /// Writes the same redacted coordinator snapshot as JSONL for explicit
    /// diagnostic collection. Full-content ACP artifacts remain the separate
    /// debug-folder workflow owned by the chat runtime.
    func writeDiagnosticsJSONL(
        for chatID: ChatID?,
        to url: URL
    ) async throws {
        let snapshot = await diagnosticSnapshot(for: chatID)
        let exporter = ChatDiagnosticExporter(trace: diagnosticTrace)
        try await exporter.writeJSONL(snapshot, to: url)
        try await acknowledgeDaemonDiagnosticExport(for: chatID, exporter: exporter)
        exporter.resetAfterSuccessfulExport()
    }

    /// Acknowledge the daemon half of a completed export by echoing the
    /// binding the daemon handed out with it. Without a binding the daemon
    /// served no export (or its snapshot failed) — there is nothing to
    /// acknowledge, so no reset is sent and only the local epoch retires.
    /// A failed reset retains retry evidence without reusing an exported
    /// fingerprint key.
    private func acknowledgeDaemonDiagnosticExport(
        for chatID: ChatID?,
        exporter: ChatDiagnosticExporter
    ) async throws {
        guard let chatID, let binding = diagnosticExportBindings[chatID] else { return }
        do {
            try await client.resetChatDiagnostics(
                .init(chat: .init(rawValue: chatID.rawValue)),
                acknowledging: binding)
        } catch {
            exporter.rotateFingerprintKeyPreservingRecords()
            throw error
        }
        diagnosticExportBindings[chatID] = nil
    }

    /// Drop the cached session for a chat (e.g. when retargeting the tab to a
    /// fresh draft). The daemon's own session is unaffected.
    public func discard(chatID: ChatID?) {
        let key = chatID.map(ChatSessionKey.chat) ?? .draft
        sessions.removeValue(forKey: key)
        if let chatID {
            // The chat's tool-call dedup state dies with its mirror; a future
            // mirror for the same chat rebuilds it from live updates.
            notedTerminalToolCallIDs.removeValue(forKey: chatID)
        }
    }

    /// Replace the draft session with a fresh one (used by "start new chat").
    public func resetDraft() {
        let session = RemoteChatSession(chatID: .draft)
        sessions[.draft] = session
    }

    func stop() {
        routerTask?.cancel()
        routerTask = nil
        providerConfigObserver?.stop()
        providerConfigObserver = nil
        // The coordinator is being torn down (transport replacement or quit):
        // drop every chat's dedup state along with it.
        notedTerminalToolCallIDs.removeAll()
        // Outstanding export bindings die with the coordinator; a rebuilt
        // coordinator re-exports before it acknowledges.
        diagnosticExportBindings.removeAll()
    }

    // MARK: - Event routing

    private func startRouting() {
        routerTask?.cancel()
        routerTask = Task { [weak self] in
            guard let self else { return }
            for await (chatID, update) in self.eventSink.chatEnvelopes {
                self.route(chatID: chatID, update: update)
            }
        }
    }

    /// chatID arrives in wire form (a `ChatID`) off the daemon's envelope
    /// stream — the sink already decoded it from the envelope's `chatID`
    /// field, so nothing past here handles a raw chat-id string.
    private func route(chatID: ChatID, update: ChatSyncUpdate) {
        setChatGenerating(chatID, generating: update.projection.isAnswering)
        sessions[.chat(chatID)]?.ingest(update)
        noteSuspectedExternalWriteIfNeeded(chatID: chatID, update: update)
    }

    /// Any terminal tool call can follow committed writes, including failure
    /// or cancellation. Request a refresh once per call. Later updates and
    /// rehydration can carry the same transcript item again.
    private func noteSuspectedExternalWriteIfNeeded(chatID: ChatID, update: ChatSyncUpdate) {
        guard let wikiID = chatWikiIDs[chatID] else { return }
        var notedForChat = notedTerminalToolCallIDs[chatID] ?? []
        if notedForChat.count >= Self.toolCallDedupCapacityPerChat {
            // Overflow resets the chat's set rather than growing without
            // bound; the worst case is one duplicate (idempotent) reload.
            notedForChat = []
        }
        var didNoteTerminal = false
        for item in update.projection.transcriptOverlay {
            guard case .toolCall(let call) = item, call.status.isTerminal else { continue }
            if notedForChat.insert(call.toolCallID).inserted {
                didNoteTerminal = true
            }
        }
        guard didNoteTerminal else { return }
        notedTerminalToolCallIDs[chatID] = notedForChat
        DebugLog.agent(
            "ChatDaemonCoordinator: terminal tool call(s) in chat \(chatID.rawValue.prefix(8)) — suggesting wiki \(wikiID.rawValue.prefix(8)) refresh")
        onSuspectedExternalWrite?(wikiID)
    }

    // MARK: - Sidebar liveness aggregate

    /// The single mutator for `generatingChatIDs`. Updates the set and bumps
    /// `runningStateToken` **only when membership actually changes**, so every
    /// transition flows through one place (both the event-router `route()` and
    /// `rehydrate()`). Centralizing this guarantees the observable signal
    /// always fires — forgetting the token bump in a new call site would
    /// silently stick the sidebar "responding…" badge.
    private func setChatGenerating(_ chatID: ChatID, generating: Bool) {
        let didChange = generating
            ? generatingChatIDs.insert(chatID).inserted
            : generatingChatIDs.remove(chatID) != nil
        if didChange { runningStateToken &+= 1 }
    }

    /// True while the daemon is actively answering this chat. Backs the sidebar
    /// + chats-list "responding…" indicator.
    ///
    /// Keys off `isGenerating`, never `isRunning` — see `generatingChatIDs` for
    /// why (an interactive session's process stays alive between turns, so
    /// `isRunning` would pin the badge on for the life of the session).
    public func isChatGenerating(_ chatID: ChatID) -> Bool {
        if generatingChatIDs.contains(chatID) { return true }
        if let s = sessions[.chat(chatID)], s.runState.isAnswering { return true }
        return false
    }

    /// True if any chat is currently being answered on the daemon. Backs the
    /// app-level "is the agent busy" check (the ⌘Q confirmation).
    public var anyChatGenerating: Bool {
        if !generatingChatIDs.isEmpty { return true }
        return sessions.values.contains { $0.runState.isAnswering }
    }

    // MARK: - Commands (wrap DaemonWorkloadClient)

    /// Submit one typed turn through the daemon's unified chat-submit path.
    /// The daemon creates a chat for draft submissions and decides whether an
    /// existing chat is warm, dead, or persisted-only.
    @discardableResult
    public func submitTurn(_ request: ChatSubmitRequest) async throws -> ChatID {
        try await client.submitChatTurn(request)
    }

    /// Stop/cancel the active chat turn. Errors are logged (best-effort).
    public func stop(wikiID: WikiID, chatID: ChatID) async {
        do { try await client.stopChat(wikiID: wikiID, chatID: chatID) }
        catch { DebugLog.agent("ChatDaemonCoordinator.stop failed for \(chatID.rawValue): \(error)") }
    }

    /// Resolve a pending permission request (approve/reject). Errors logged.
    /// The request identity comes from the live projection the mirror
    /// session hydrated: the daemon derives it when the permission is
    /// raised, and the resolve must echo it so the decision binds to the
    /// pending request the daemon actually has.
    func resolvePermission(wikiID: WikiID, chatID: ChatID, intent: ChatPermissionResolutionIntent) async {
        let requestID = sessions[.chat(chatID)]?.pendingPermissions.first?.requestID
        do {
            try await client.resolveChatPermission(
                ChatPermissionResolveRequest(
                    wikiID: wikiID,
                    chatID: chatID,
                    optionId: intent.optionID.rawValue,
                    approve: intent.isApproval,
                    requestID: requestID
                )
            )
        } catch {
            DebugLog.agent("ChatDaemonCoordinator.resolvePermission failed for \(chatID.rawValue): \(error)")
        }
    }

    /// Set the thinking-effort config option on a live chat session via the
    /// daemon's `setChatConfigOption` XPC method. Errors are logged (the UI
    /// already flipped optimistically; a `chatState` envelope reconciles).
    public func setThinkingEffort(
        wikiID: WikiID,
        chatID: ChatID,
        optionID: ChatConfigurationOptionID,
        valueID: ChatConfigurationValueID
    ) async {
        do {
            try await client.setChatConfigOption(ChatConfigOptionRequest(
                wikiID: wikiID,
                chatID: chatID,
                option: optionID.rawValue,
                value: valueID.rawValue))
        } catch {
            DebugLog.agent("ChatDaemonCoordinator.setThinkingEffort failed for \(chatID.rawValue): \(error)")
        }
    }

    // MARK: - Rehydration

    /// Wire the session's config-option callback to route through the daemon's
    /// `setChatConfigOption` XPC method. Called when a session is created so
    /// `RemoteChatSession.setThinkingEffort` delegates to the daemon instead
    /// of being a local-only optimistic flip. Skipped for the draft session
    /// (no real chatID to target).
    private func wireSessionCallbacks(_ session: RemoteChatSession, wikiID: WikiID) {
        // The draft has no daemon-side session to target, and now says so in
        // the type: `.draft` has no `ChatID`.
        guard let chatID = session.chatID.chatID else { return }
        let client = self.client
        session.onSetChatConfigOption = { option, value in
            do {
                try await client.setChatConfigOption(
                    ChatConfigOptionRequest(wikiID: wikiID, chatID: chatID, option: option, value: value))
            } catch {
                DebugLog.agent("RemoteChatSession.onSetChatConfigOption failed for \(chatID): \(error)")
            }
        }
        session.onRequestAuthoritativeSnapshot = {
            try await client.chatSessionState(wikiID: wikiID, chatID: chatID)
        }
    }

    /// Rehydrate a session from the daemon's live state. Call on view appear
    /// and whenever the active chat changes so the mirror reflects the
    /// daemon's live controller (or the persisted rows once evicted).
    public func rehydrate(wikiID: WikiID, chatID: ChatID) async {
        chatWikiIDs[chatID] = wikiID
        let session = self.session(wikiID: wikiID, for: chatID)
        do {
            let state = try await client.chatSessionState(wikiID: wikiID, chatID: chatID)
            session.hydrate(from: state)
            setChatGenerating(chatID, generating: state.projection.isAnswering)
        } catch {
            // A rehydrate failure (e.g. the daemon evicted the session, so
            // `chatSessionState` throws `noSession`) is non-fatal — but the
            // mirror must actively RELINQUISH its liveness claim, not merely
            // keep its last-known state. Otherwise a session that never got a
            // successful hydrate stays flagged live with zero events, and
            // `ChatDetailView` renders that empty stream instead of the
            // persisted transcript.
            session.markNotLive()
            setChatGenerating(chatID, generating: false)
            DebugLog.agent("ChatDaemonCoordinator.rehydrate failed for \(chatID): \(error) — marked not live")
        }
    }

    // MARK: - Testing hooks

    /// Direct event injection (tests). Routes exactly like a daemon envelope.
    func ingestForTesting(_ envelope: QueueEventEnvelope) {
        guard let chatID = envelope.chatID else { return }
        do {
            route(chatID: chatID, update: try envelope.decodedChatSyncUpdate())
        } catch {
            DebugLog.agent("ChatDaemonCoordinator.ingestForTesting rejected chat sync update for \(chatID): \(error)")
        }
    }
}

// MARK: - Environment key

import SwiftUI

private struct ChatDaemonCoordinatorKey: EnvironmentKey {
    /// `nil` while the daemon transport starts or reconnects.
    static let defaultValue: ChatDaemonCoordinator? = nil
}

extension EnvironmentValues {
    /// The app-wide chat daemon coordinator. It is nil while transport recovers.
    var chatDaemonCoordinator: ChatDaemonCoordinator? {
        get { self[ChatDaemonCoordinatorKey.self] }
        set { self[ChatDaemonCoordinatorKey.self] = newValue }
    }
}
#endif
