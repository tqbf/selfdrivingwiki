import Foundation
import WikiFSCore
#if canImport(WikiFSEngine)
import WikiFSEngine
#endif

#if canImport(WikiFSEngine)

/// The daemon-side transport facade for interactive chat sessions.
///
/// The typed controller owns lifecycle and state. This host retains only the
/// raw XPC adapters that still form a compatibility boundary.
// pattern: Mixed (unavoidable)
// Reason: this transport facade coordinates persistence, controller lifecycle,
// and raw XPC compatibility adapters at the daemon boundary.
// MARK: - Chat runtime construction

/// Everything one chat's runtime needs to be built. The host supplies a fresh
/// launcher per chat so two chats never share backend or task ownership; only
/// the admission gate and provider services are shared.
struct ChatRuntimeConstructionContext: Sendable {
    let chatID: ChatID
    let wikiID: WikiID
    let store: GRDBWikiStore
    let launcher: AgentLauncher
    let providerServices: any AgentProviderServices
    let pushEvent: @Sendable (QueueEventEnvelope) -> Void
    let onSessionID: @Sendable (AcpSessionID?) async -> Void
    let onStateUpdate: @Sendable (ChatStateUpdate) async -> Void
    let onLiveEvents: @Sendable ([AgentEvent]) async -> Void
    let onMessageSummary: @MainActor @Sendable (ChatID) -> Void
}

/// Builds one chat's runtime. Tests inject a controlled runtime through this
/// seam; production uses `DaemonChatHost.defaultRuntimeFactory`.
typealias ChatRuntimeFactory = @Sendable (ChatRuntimeConstructionContext) async throws -> any ChatAgentRuntime

final class DaemonChatHost: @unchecked Sendable {

    // MARK: - Dependencies

    private let containerDirectory: URL
    private let storeResolver: @Sendable (WikiID) -> GRDBWikiStore?
    private let pushEvent: @Sendable (QueueEventEnvelope) -> Void
    private let diagnosticTrace: DaemonChatDiagnostics
    private let providerServices: any AgentProviderServices

    private let launcher: AgentLauncher
    private let makeLauncher: @MainActor @Sendable () -> AgentLauncher
    private let sharedGate: GenerationGate
    private let runtimeFactory: ChatRuntimeFactory
    private let registry = ControllerRegistry()
    private let idleEvictionDelay: Duration

    private static let idleEvictionSeconds = 300
    private static let defaultIdleEvictionDelay: Duration = .seconds(idleEvictionSeconds)

    /// Production runtime: a launcher-backed runtime bound to this chat's own
    /// fresh launcher. Tests replace this through `runtimeFactory`.
    static let defaultRuntimeFactory: ChatRuntimeFactory = { context in
        LauncherChatAgentRuntime(
            chatID: context.chatID,
            wikiID: context.wikiID,
            store: context.store,
            launcher: context.launcher,
            pushEvent: context.pushEvent,
            onSessionID: context.onSessionID,
            onStateUpdate: context.onStateUpdate,
            onLiveEvents: context.onLiveEvents,
            providerServices: context.providerServices,
            onMessageSummary: context.onMessageSummary,
            // Phase 3's typed per-delta controller persistence is the sole
            // owner of compatibility `chat_messages` rows in the daemon path.
            // Wiring the legacy checkpoint sink here would dual-write the same
            // assistant message under a second identity and reopen #982/#990.
            onStreamingCheckpoint: nil
        )
    }

    // MARK: - Init

    @MainActor
    init(
        containerDirectory: URL,
        launcherPair: LauncherPair,
        storeResolver: @escaping @Sendable (WikiID) -> GRDBWikiStore?,
        pushEvent: @escaping @Sendable (QueueEventEnvelope) -> Void,
        diagnosticTrace: DaemonChatDiagnostics = DaemonChatDiagnostics(),
        providerServices: any AgentProviderServices,
        idleEvictionDelay: Duration = DaemonChatHost.defaultIdleEvictionDelay,
        makeLauncher: (@MainActor @Sendable () -> AgentLauncher)? = nil,
        runtimeFactory: ChatRuntimeFactory? = nil
    ) {
        self.containerDirectory = containerDirectory
        self.launcher = launcherPair.launcher
        self.makeLauncher = makeLauncher ?? { launcherPair.launcher }
        self.sharedGate = launcherPair.gate
        self.storeResolver = storeResolver
        self.pushEvent = pushEvent
        self.diagnosticTrace = diagnosticTrace
        self.providerServices = providerServices
        self.idleEvictionDelay = idleEvictionDelay
        self.runtimeFactory = runtimeFactory ?? DaemonChatHost.defaultRuntimeFactory
    }

    // MARK: - Unified submit path

    @discardableResult
    func submitTurn(_ request: ChatSubmitRequest) async throws -> ChatID {
        let trimmed = request.submission.userText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else {
            throw DaemonChatError.emptyMessage
        }
        let resolvedChatID: ChatID
        if let existingChatID = request.chatID {
            resolvedChatID = existingChatID
            // Title an untouched app-created empty chat from its first message,
            // BEFORE the turn enters the durable queue or the ACP controller
            // starts. One conditional UPDATE in the store — a chat the user
            // renamed before sending is never overwritten, and the nil-ID
            // compatibility path below keeps its creation-time title.
            guard let store = storeResolver(request.wikiID) else {
                throw DaemonChatError.noStore(request.wikiID)
            }
            // Write the PROVISIONAL title (first line of the question) in every
            // summarizer mode, so the row never renders untitled after a send.
            // In Model mode the post-turn pass upgrades this exact text to the
            // model-generated title via setChatTitleIf — a manual rename (any
            // other current title) makes that upgrade miss and wins. A message
            // that derives no usable title (#1265) skips the write, leaving the
            // row untitled and retriable on the next send.
            do {
                if let title = ChatSummary.title(fromFirstMessage: request.submission.userText) {
                    try store.setChatTitleIfEmpty(chatID: resolvedChatID, title: title)
                }
            } catch WikiStoreError.chatNotFound {
                // The row is gone (deleted while the daemon held no session).
                // Fail the send now with the truthful error instead of running
                // a turn that cannot be persisted.
                throw WikiStoreError.chatNotFound(resolvedChatID)
            } catch {
                // Best-effort: a title write failure must not block the
                // message send (the turn's own store writes still validate).
                DebugLog.store("DaemonChatHost.setChatTitleIfEmpty failed for \(resolvedChatID.rawValue): \(error)")
            }
        } else {
            guard let store = storeResolver(request.wikiID) else {
                throw DaemonChatError.noStore(request.wikiID)
            }
            // Issue #1265: a message that derives no usable title creates the
            // row genuinely untitled — first-send titling can still name it.
            let title = ChatSummary.title(fromFirstMessage: request.submission.userText) ?? ""
            let config = AgentProvidersConfig.loadOrSeed(from: containerDirectory)
            let thinking = config.resolveThinkingCapability(
                chatOverrideProviderID: request.providerId,
                chatOverrideModelID: request.modelId,
                configuredValueID: request.configuredThinkingOptionID)
            resolvedChatID = try store.createChat(
                kind: .edit,
                title: title,
                modelProviderId: request.providerId,
                modelId: request.modelId,
                configuredThinkingOptionID: request.configuredThinkingOptionID,
                effectiveThinkingOptionID: thinking.effectiveValueID
            ).id
        }

        let controller = try await makeOrGetController(chatID: resolvedChatID, wikiID: request.wikiID)
        do {
            _ = try await controller.submit(request)
            return resolvedChatID
        } catch {
            if request.chatID == nil,
               let store = storeResolver(request.wikiID) {
                do {
                    try store.deleteChat(id: resolvedChatID)
                    let removed = await evictIdleController(chatID: resolvedChatID)
                    if removed == false {
                        // A close may be in flight. Keep a bounded retry for
                        // this now-deleted draft instead of retaining its
                        // controller until an unrelated state update occurs.
                        await scheduleIdleEviction(for: resolvedChatID)
                    }
                } catch {
                    DebugLog.store("DaemonChatHost.submitTurn rollback failed: \(error)")
                }
            }
            throw error
        }
    }

    // MARK: - Start a new chat

    /// Create a `chats` row, seed the first user message, and start an
    /// interactive session. Returns the chat ULID. `providerId`/`modelId`
    /// seed the per-chat model override picked in the composer BEFORE the
    /// chat existed (`ProviderSelector` on a `.draft` session) — nil/nil for
    /// every pre-existing caller.
    func startChat(
        wikiID: WikiID, firstMessage: String,
        providerId: ProviderID? = nil,
        modelId: ModelID? = nil,
        configuredThinkingOptionID: ChatConfigurationValueID? = nil
    ) async throws -> ChatID {
        try await submitTurn(ChatSubmitRequest(
            wikiID: wikiID,
            chatID: nil,
            submission: ChatTurnSubmission(
                commandID: ChatCommandID(rawValue: ULID.generate()),
                turnID: ChatTurnID(rawValue: ULID.generate()),
                userText: firstMessage,
                contextReferences: [],
                submittedAt: Date()
            ),
            providerId: providerId,
            modelId: modelId,
            configuredThinkingOptionID: configuredThinkingOptionID
        ))
    }

    // MARK: - Continue a persisted chat

    /// Continue a chat with a new user turn. Reads the history + `acpSessionId`
    /// from the store, builds the adaptive preamble, and starts a fresh
    /// interactive session writing to the SAME chat row.
    func continueChat(wikiID: WikiID, chatID: ChatID, message: String) async throws {
        _ = try await submitTurn(ChatSubmitRequest(
            wikiID: wikiID,
            chatID: chatID,
            submission: ChatTurnSubmission(
                commandID: ChatCommandID(rawValue: ULID.generate()),
                turnID: ChatTurnID(rawValue: ULID.generate()),
                userText: message,
                contextReferences: [],
                submittedAt: Date()
            )
        ))
    }

    // MARK: - Send a follow-up turn (RC1)

    /// Send a message to an active chat. If the session died between turns
    /// (RC1), re-route to the continueChat path which re-spawns.
    func sendChatMessage(chatID: ChatID, message: String) async throws {
        _ = try await submitTurn(ChatSubmitRequest(
            wikiID: try await resolveWikiID(for: chatID),
            chatID: chatID,
            submission: ChatTurnSubmission(
                commandID: ChatCommandID(rawValue: ULID.generate()),
                turnID: ChatTurnID(rawValue: ULID.generate()),
                userText: message,
                contextReferences: [],
                submittedAt: Date()
            )
        ))
    }

    // MARK: - Stop a chat

    func shutdown() async {
        let controllers = await registry.removeAllForShutdown()
        for controller in controllers {
            await controller.terminateSessionForShutdown()
        }
    }

    /// Stop the active turn and end the session.
    func stopChat(chatID: ChatID) async {
        guard let controller = await registry.controller(for: chatID) else { return }
        await controller.stopSession()
        await scheduleIdleEviction(for: chatID)
    }

    // MARK: - Chat session state (rehydration)

    /// Return the authoritative sync snapshot for a chat. If the daemon still
    /// has a live controller, reads from it; otherwise synthesizes the same
    /// typed projection from persisted state.
    func chatSessionState(chatID: ChatID) async throws -> ChatSyncSnapshot {
        if let controller = await registry.controller(for: chatID) {
            return try await controller.chatSyncSnapshot()
        }
        let wikiID = try await resolveWikiID(for: chatID)
        guard let store = storeResolver(wikiID) else {
            throw DaemonChatError.noStore(wikiID)
        }
        _ = try store.getChat(id: chatID)
        return try Self.persistedOnlySessionState(chatID: chatID, store: store)
    }

    // MARK: - Resolve a pending permission

    /// Forward a permission resolution to the launcher's backend, bound to
    /// the pending permission's request identity. A chat with no live
    /// session, no pending permission, or a stale request identity is a
    /// typed rejection.
    func resolvePermission(
        chatID: ChatID,
        requestID: PermissionRequestID,
        optionID: String?
    ) async throws {
        guard let controller = await registry.controller(for: chatID) else {
            throw DaemonChatError.noSession(chatID.rawValue)
        }
        try await controller.resolvePermission(requestID: requestID, optionID: optionID)
    }

    /// Forward a permission resolution to the launcher's backend (legacy XPC
    /// shape: by option alone; silently ignored without a live session).
    func resolvePermission(chatID: ChatID, optionId: String, approve: Bool) async {
        guard let controller = await registry.controller(for: chatID) else { return }
        await controller.resolvePermission(optionID: optionId)
    }

    // MARK: - Set a config option (C4 follow-up)

    /// Set a config option (e.g. `thought_level`) on the live ACP session for
    /// `chatID`, without restarting it. Forwards to the launcher's generic
    /// `setConfigOption(configId:value:)`, which calls the ACP backend's
    /// `session/set_config_option`. Throws if no live session is held.
    func setChatConfigOption(chatID: ChatID, option: String, value: String) async throws {
        let controller = try await makeOrGetController(
            chatID: chatID,
            wikiID: try await resolveWikiID(for: chatID)
        )
        try await controller.setConfiguration(option: option, value: value)
    }

    // MARK: - Test accessors

    /// Whether the host currently holds a live session for `chatID`.
    func hasLiveSession(_ chatID: ChatID) async -> Bool {
        await registry.controller(for: chatID) != nil
    }

    /// The shared generation gate (for cross-chat serialization tests, RC3).
    /// Must be accessed on the main actor.
    @MainActor var testSharedGenerationGate: GenerationGate? { sharedGate }

    func controllerUsesStreamingCheckpointForTesting(
        chatID: ChatID,
        wikiID: WikiID
    ) async throws -> Bool {
        let controller = try await makeOrGetController(chatID: chatID, wikiID: wikiID)
        return await controller.runtimeUsesStreamingCheckpointForTesting()
    }

    func evictIdleControllerForTesting(chatID: ChatID) async -> Bool {
        await evictIdleController(chatID: chatID)
    }

    /// Drive the post-turn summarizer pass directly (tests): per-message
    /// summaries plus the empty-title refresh.
    func summarizePendingMessagesForTesting(chatID: ChatID, wikiID: WikiID) {
        summarizePendingMessages(chatID: chatID, wikiID: wikiID)
    }

    func liveControllerCountForTesting() async -> Int {
        await registry.count()
    }

    func isIdleEvictionScheduledForTesting(chatID: ChatID) async -> Bool {
        await registry.isIdleEvictionScheduled(for: chatID)
    }

    func idleEvictionTaskCountForTesting(chatID: ChatID) async -> Int {
        await registry.idleEvictionTaskCount(for: chatID)
    }

    private func makeOrGetController(chatID: ChatID, wikiID: WikiID) async throws -> DaemonChatController {
        guard let store = storeResolver(wikiID) else {
            throw DaemonChatError.noStore(wikiID)
        }

        if let existing = await registry.acquireController(for: chatID) {
            await scheduleIdleEviction(for: chatID)
            return existing
        }

        let chatLauncher = await MainActor.run { makeLauncher() }
        let context = ChatRuntimeConstructionContext(
            chatID: chatID,
            wikiID: wikiID,
            store: store,
            launcher: chatLauncher,
            providerServices: providerServices,
            pushEvent: pushEvent,
            onSessionID: { [weak self] sessionID in
                guard let self else { return }
                if let controller = await self.registry.controller(for: chatID) {
                    await controller.didUpdateProviderSessionID(sessionID)
                }
                do {
                    try store.updateChatAcpSessionId(chatID: chatID, acpSessionId: sessionID)
                } catch {
                    DebugLog.store("DaemonChatHost session-id writeback failed: \(error)")
                }
            },
            onStateUpdate: { [weak self] update in
                guard let self else { return }
                if let controller = await self.registry.controller(for: chatID) {
                    await controller.didUpdateCompatibilityState(update)
                }
                if update.isGenerating {
                    await self.registry.cancelIdleEviction(for: chatID)
                } else {
                    await self.scheduleIdleEviction(for: chatID)
                }
            },
            onLiveEvents: { [weak self] events in
                guard let self else { return }
                if let controller = await self.registry.controller(for: chatID) {
                    await controller.didReceiveLiveEvents(events)
                }
            },
            onMessageSummary: { [weak self] chatID in
                guard let self else { return }
                self.summarizePendingMessages(chatID: chatID, wikiID: wikiID)
            }
        )
        let runtime = try await runtimeFactory(context)
        let controller = try DaemonChatController(
            chatID: chatID,
            wikiID: wikiID,
            store: store,
            runtime: runtime,
            pushEvent: pushEvent,
            diagnosticTrace: diagnosticTrace
        )
        let resolvedController = await registry.insertIfAbsent(
            controller,
            chatID: chatID,
            wikiID: wikiID
        )
        // Two concurrent requests can both pass the get-or-create check across
        // the launcher and factory suspensions. Only one controller is
        // installed for the chat. The loser's runtime has never started — the
        // controller starts it on dispatch — so it holds no provider process or
        // event stream and is simply discarded.
        await scheduleIdleEviction(for: chatID)
        return resolvedController
    }

    private func resolveWikiID(for chatID: ChatID) async throws -> WikiID {
        if let wikiID = await registry.wikiID(for: chatID) {
            return wikiID
        }
        let wikiRegistry = WikiRegistry.load(from: containerDirectory)
        for descriptor in wikiRegistry.wikis {
            guard let store = storeResolver(descriptor.id) else { continue }
            do {
                _ = try store.getChat(id: chatID)
                return descriptor.id
            } catch {
                DebugLog.store("DaemonChatHost.resolveWikiID skipped \(descriptor.id.rawValue): \(error)")
                continue
            }
        }
        throw DaemonChatError.noSession(chatID.rawValue)
    }

    private static func persistedOnlySessionState(chatID: ChatID, store: GRDBWikiStore) throws -> ChatSyncSnapshot {
        let generation = ChatSessionGenerationID(rawValue: "persisted-\(chatID.rawValue)")
        let runtimeSnapshot = try DaemonChatController.bootstrapSnapshot(
            chatID: chatID,
            store: store,
            generation: generation
        )
        let committedCursor = try store.chatTranscriptCheckpoint(chatID: chatID)
        return ChatSyncSnapshot(
            projection: ChatSyncProjection.from(
                snapshot: runtimeSnapshot,
                committedCursor: committedCursor,
                pendingPermission: nil,
                runMetadata: .empty,
                usage: nil,
                diagnostics: ChatDiagnosticsState()
            )
        )
    }

    // MARK: - Idle controller eviction

    private func scheduleIdleEviction(for chatID: ChatID) async {
        await registry.scheduleIdleEviction(
            for: chatID,
            after: idleEvictionDelay
        ) { [weak self] chatID in
            guard let self else { return }
            _ = await self.evictIdleController(chatID: chatID)
        }
    }

    private func evictIdleController(chatID: ChatID) async -> Bool {
        let reservation = await registry.reserveForIdleEviction(for: chatID)
        guard case .reserved(let controller) = reservation else {
            return false
        }
        guard await controller.closeIfIdle() else {
            await registry.abandonIdleEviction(for: chatID, controller: controller)
            await scheduleIdleEviction(for: chatID)
            return false
        }
        let removed = await registry.removeIfIdleEvictionReserved(controller, for: chatID)
        if removed == false {
            // A command can revoke our reservation while `closeIfIdle` is
            // awaiting the runtime. The warm path owns a new timer too, but
            // re-arming here keeps direct eviction callers equally safe.
            await scheduleIdleEviction(for: chatID)
        }
        return removed
    }

    // MARK: - Private: message summarization (RC5)

    /// Summarize all unsummarized assistant messages in `chatID` per the
    /// configured summarizer mode. Mirrors `AgentOperationRunner.summarizePendingMessages`
    /// but operates on `GRDBWikiStore` directly (no `WikiStoreModel`).
    ///
    /// RC5: this is the daemon-native generalization of the app's
    /// `summarizePendingMessages` + `runModelSummarization`.
    ///
    private func summarizePendingMessages(
        chatID: ChatID, wikiID: WikiID
    ) {
        guard let store = storeResolver(wikiID) else { return }

        // v54 (#1266): pending summaries are detected on the durable
        // transcript (`chat_transcript_items`), the same rows the outline
        // reads — not on the compatibility `chat_messages` projection.
        let pending: [(cursor: ChatTranscriptCursor, text: String)]
        do {
            pending = try Self.pendingSummaryTargets(chatID: chatID, store: store)
        } catch {
            DebugLog.store("DaemonChatHost.summarizePendingMessages: transcript read failed: \(error)")
            return
        }
        guard !pending.isEmpty else { return }

        let services = providerServices
        Task { @MainActor in
            do {
                let preparation = try await services.prepareSummarization()
                await Self.refreshChatTitle(
                    chatID: chatID,
                    store: store,
                    services: services,
                    preparation: preparation)
                switch preparation {
                case .defaultTruncation:
                    Self.writeDefaultSummaries(
                        chatID: chatID, pending: pending, store: store)
                case .model(let preparation):
                    await Self.runModelSummarization(
                        chatID: chatID,
                        pending: pending,
                        services: services,
                        preparation: preparation,
                        store: store)
                    await services.release(preparation.selection.token)
                case .appleIntelligence:
                    // In process, no snapshot or lease — nothing to release.
                    await Self.runAppleIntelligenceSummarization(
                        chatID: chatID,
                        pending: pending,
                        services: services,
                        store: store)
                }
            } catch AgentProviderRuntimeError.unavailable {
                Self.writeDefaultSummaries(
                    chatID: chatID,
                    pending: pending,
                    store: store)
            } catch {
                DebugLog.agent("DaemonChatHost: summarization preparation failed: \(error)")
            }
        }
    }

    /// Read the full durable transcript (paged) and extract the summarizer's
    /// pending set — unsummarized assistant items with their summarizable
    /// text, keyed by the cursor `updateMessageSummary` writes to.
    private static func pendingSummaryTargets(
        chatID: ChatID, store: GRDBWikiStore
    ) throws -> [(cursor: ChatTranscriptCursor, text: String)] {
        var items: [PersistedChatTranscriptItem] = []
        var after: ChatTranscriptCursor?
        // Page budget: 1000 pages × 200 items is far beyond any real
        // transcript; guards against a concurrent-writer livelock.
        for _ in 0..<1000 {
            let page = try store.readChatTranscriptPage(
                chatID: chatID, after: after, limit: 200)
            items.append(contentsOf: page.items)
            guard let next = page.nextCursor else { break }
            after = next
        }
        return MessageSummarizer.pendingSummaryTargets(from: items)
    }

    /// Upgrade the provisional chat title (durable-chat identity, first-send
    /// titling). The first send writes the first line of the question as a
    /// provisional title in every mode; this pass refines it. In a model-capable
    /// mode (Model via ACP, or Apple Intelligence on-device) the summarizer
    /// generates the title from the opening question and the assistant's first
    /// reply, through the `chat-title-task` prompt, and replaces the UNTOUCHED
    /// provisional text via `setChatTitleIf` — a manual rename makes the
    /// upgrade miss. In Default mode the first-line title is already final;
    /// only a still-empty legacy row gets the fallback write. Best-effort:
    /// every failure is logged and leaves the title as-is.
    @MainActor
    private static func refreshChatTitle(
        chatID: ChatID,
        store: GRDBWikiStore,
        services: any AgentProviderServices,
        preparation: AgentProviderSummaryPreparation
    ) async {
        let chat: ChatSummary
        do {
            chat = try store.getChat(id: chatID)
        } catch {
            DebugLog.store("DaemonChatHost.refreshChatTitle: getChat failed: \(error)")
            return
        }

        let messages: [ChatMessage]
        do {
            messages = try store.chatMessages(chatID: chatID)
        } catch {
            DebugLog.store("DaemonChatHost.refreshChatTitle: chatMessages failed: \(error)")
            return
        }
        // The opening question and the first assistant reply, in store order.
        guard case .userText(let questionText)? = messages.first(where: { msg in
            if case .userText = msg.event { return true }
            return false
        })?.event else { return }
        let answer = messages.lazy.compactMap { MessageSummarizer.textToSummarize(from: $0.event) }.first

        // The provisional text the first send wrote, if derivation produced
        // one (#1265 — a warning-only question leaves the row untitled). A
        // current title that is neither empty nor this text is a manual
        // rename — never touched, and the model call is skipped entirely.
        let provisional = ChatSummary.title(fromFirstMessage: questionText)
        let currentTitle = chat.title.trimmingCharacters(in: .whitespaces)
        guard currentTitle.isEmpty || currentTitle == provisional else { return }

        switch preparation {
        case .model, .appleIntelligence:
            do {
                // The model-capable modes differ only in how the title turn
                // runs — ACP subprocess with a preparation, or the in-process
                // Apple Intelligence engine. The write-back, the nil fallback,
                // and the failure fallback are shared.
                let title: String?
                switch preparation {
                case .model(let prep):
                    title = try await services.modelTitle(
                        question: questionText,
                        answer: answer,
                        preparation: prep)
                case .appleIntelligence:
                    title = await services.appleIntelligenceTitle(
                        question: questionText,
                        answer: answer)
                case .defaultTruncation:
                    title = nil // unreachable — the outer switch excluded it
                }
                if let title {
                    if currentTitle.isEmpty {
                        try store.setChatTitleIfEmpty(chatID: chatID, title: title)
                    } else if let provisional {
                        // Upgrade the untouched provisional text; a rename in
                        // flight makes this miss and keeps the rename.
                        try store.setChatTitleIf(
                            chatID: chatID, expectedTitle: provisional, title: title)
                    }
                } else if currentTitle.isEmpty, let provisional {
                    // The model produced nothing usable — fall back to the
                    // provisional text rather than leaving the row untitled.
                    try store.setChatTitleIfEmpty(chatID: chatID, title: provisional)
                }
            } catch {
                // Issue #1276 strict tier: a launch failure must degrade to
                // the provisional title — the same contract as an unusable
                // reply, never a silent untitled row.
                DebugLog.store("DaemonChatHost.refreshChatTitle: model title failed — falling back to the provisional title: \(error)")
                if currentTitle.isEmpty, let provisional {
                    do {
                        try store.setChatTitleIfEmpty(chatID: chatID, title: provisional)
                    } catch {
                        DebugLog.store("DaemonChatHost.refreshChatTitle: fallback title failed: \(error)")
                    }
                }
            }
        case .defaultTruncation:
            guard currentTitle.isEmpty, let provisional else { return }
            do {
                try store.setChatTitleIfEmpty(chatID: chatID, title: provisional)
            } catch {
                DebugLog.store("DaemonChatHost.refreshChatTitle: fallback title failed: \(error)")
            }
        }
    }

    @MainActor
    private static func writeDefaultSummaries(
        chatID: ChatID,
        pending: [(cursor: ChatTranscriptCursor, text: String)],
        store: GRDBWikiStore
    ) {
        for target in pending {
            let summary = MessageSummarizer.defaultSummary(for: target.text)
            guard !summary.isEmpty else { continue }
            do {
                try store.updateMessageSummary(
                    chatID: chatID, cursor: target.cursor,
                    summary: summary, kind: .defaultTruncation)
            } catch {
                DebugLog.store("DaemonChatHost: summary write failed: \(error)")
            }
        }
    }

    /// Drive model-mode summarization with one frozen preparation per batch.
    @MainActor
    private static func runModelSummarization(
        chatID: ChatID,
        pending: [(cursor: ChatTranscriptCursor, text: String)],
        services: any AgentProviderServices,
        preparation: AgentOperationPreparation,
        store: GRDBWikiStore
    ) async {
        for target in pending {
            let summary: String
            do {
                guard let value = try await services.modelSummary(
                    text: target.text,
                    preparation: preparation) else {
                    // Issue #1276 strict tier: nil is a FAILED summarization
                    // (launch failure, empty reply, preamble-only reply) —
                    // `MessageSummarizer.oneShotReply` swallows the error and
                    // returns nil. Degrade to the truncation summary exactly
                    // like the thrown path; never a silent unsummarized row
                    // (#1279 found this branch skipping the fallback).
                    DebugLog.agent("DaemonChatHost: model summary returned nil — degrading to truncation")
                    Self.writeDefaultSummaries(chatID: chatID, pending: [target], store: store)
                    continue
                }
                summary = value
            } catch {
                // Issue #1276 strict tier: a launch failure must DEGRADE to
                // the default truncation summary — never leave the message
                // unsummarized.
                DebugLog.agent("DaemonChatHost: model summary failed — degrading to truncation: \(error.localizedDescription)")
                Self.writeDefaultSummaries(chatID: chatID, pending: [target], store: store)
                continue
            }
            do {
                try store.updateMessageSummary(
                    chatID: chatID, cursor: target.cursor,
                    summary: summary, kind: .model)
            } catch {
                DebugLog.store("DaemonChatHost.runModelSummarization: write failed: \(error)")
            }
        }
    }

    /// Drive Apple Intelligence summarization for the pending batch. Mirrors
    /// `runModelSummarization` without the preparation and the release: the
    /// AI turn runs in process, so there is no token to retire. The same
    /// strict-tier degradation applies — a nil result (empty reply, error,
    /// timeout) degrades to the truncation summary, never a silent
    /// unsummarized row.
    @MainActor
    private static func runAppleIntelligenceSummarization(
        chatID: ChatID,
        pending: [(cursor: ChatTranscriptCursor, text: String)],
        services: any AgentProviderServices,
        store: GRDBWikiStore
    ) async {
        for target in pending {
            guard let summary = await services.appleIntelligenceSummary(text: target.text) else {
                DebugLog.agent("DaemonChatHost: Apple Intelligence summary returned nil — degrading to truncation")
                Self.writeDefaultSummaries(chatID: chatID, pending: [target], store: store)
                continue
            }
            do {
                try store.updateMessageSummary(
                    chatID: chatID, cursor: target.cursor,
                    summary: summary, kind: .model)
            } catch {
                DebugLog.store("DaemonChatHost.runAppleIntelligenceSummarization: write failed: \(error)")
            }
        }
    }
}

/// Internal only so the daemon-host regression suite can directly exercise
/// reservation revocation; production access remains private to the host.
actor ControllerRegistry {
    private struct Entry {
        let wikiID: WikiID
        let controller: DaemonChatController
        var isIdleEvictionReserved = false
    }

    private struct IdleEvictionTask {
        let token: UUID
        let task: Task<Void, Never>
    }

    enum IdleEvictionReservation {
        case missing
        case alreadyReserved
        case reserved(DaemonChatController)
    }

    private var entries: [ChatID: Entry] = [:]
    private var idleEvictionTasks: [ChatID: IdleEvictionTask] = [:]

    func controller(for chatID: ChatID) -> DaemonChatController? {
        entries[chatID]?.controller
    }

    /// Acquiring a controller for a command revokes a pending eviction before
    /// the caller can await the controller. This prevents an idle timer from
    /// removing a controller between lookup and submit.
    func acquireController(for chatID: ChatID) -> DaemonChatController? {
        guard var entry = entries[chatID] else { return nil }
        entry.isIdleEvictionReserved = false
        entries[chatID] = entry
        idleEvictionTasks.removeValue(forKey: chatID)?.task.cancel()
        return entry.controller
    }

    func wikiID(for chatID: ChatID) -> WikiID? {
        entries[chatID]?.wikiID
    }

    func count() -> Int {
        entries.count
    }

    func removeAllForShutdown() -> [DaemonChatController] {
        let controllers = entries.values.map(\.controller)
        entries.removeAll()
        let tasks = idleEvictionTasks.values.map(\.task)
        idleEvictionTasks.removeAll()
        for task in tasks { task.cancel() }
        return controllers
    }

    func insertIfAbsent(
        _ controller: DaemonChatController,
        chatID: ChatID,
        wikiID: WikiID
    ) -> DaemonChatController {
        if let existing = entries[chatID] {
            return existing.controller
        }
        entries[chatID] = Entry(wikiID: wikiID, controller: controller)
        return controller
    }

    func scheduleIdleEviction(
        for chatID: ChatID,
        after delay: Duration,
        eviction: @escaping @Sendable (ChatID) async -> Void
    ) {
        let token = UUID()
        idleEvictionTasks.removeValue(forKey: chatID)?.task.cancel()
        let task = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch is CancellationError {
                return
            } catch {
                DebugLog.agent("DaemonChatHost idle eviction sleep failed: \(error)")
                return
            }
            await self?.runScheduledIdleEviction(
                for: chatID,
                token: token,
                eviction: eviction
            )
        }
        idleEvictionTasks[chatID] = IdleEvictionTask(token: token, task: task)
    }

    func cancelIdleEviction(for chatID: ChatID) {
        idleEvictionTasks.removeValue(forKey: chatID)?.task.cancel()
    }

    func isIdleEvictionScheduled(for chatID: ChatID) -> Bool {
        idleEvictionTasks[chatID] != nil
    }

    func idleEvictionTaskCount(for chatID: ChatID) -> Int {
        idleEvictionTasks[chatID] == nil ? 0 : 1
    }

    func reserveForIdleEviction(for chatID: ChatID) -> IdleEvictionReservation {
        guard var entry = entries[chatID] else {
            return .missing
        }
        guard entry.isIdleEvictionReserved == false else {
            return .alreadyReserved
        }
        entry.isIdleEvictionReserved = true
        entries[chatID] = entry
        return .reserved(entry.controller)
    }

    /// Test-only observation of the actual reservation state; this is kept
    /// separate from task state because a close may be active after its timer
    /// has fired and been removed.
    func isIdleEvictionReservedForTesting(for chatID: ChatID) -> Bool {
        entries[chatID]?.isIdleEvictionReserved == true
    }

    func abandonIdleEviction(for chatID: ChatID, controller: DaemonChatController) {
        guard var current = entries[chatID], current.controller === controller else { return }
        current.isIdleEvictionReserved = false
        entries[chatID] = current
    }

    func removeIfIdleEvictionReserved(_ controller: DaemonChatController, for chatID: ChatID) -> Bool {
        guard let current = entries[chatID],
              current.controller === controller,
              current.isIdleEvictionReserved else {
            return false
        }
        entries.removeValue(forKey: chatID)
        idleEvictionTasks.removeValue(forKey: chatID)?.task.cancel()
        return true
    }

    private func runScheduledIdleEviction(
        for chatID: ChatID,
        token: UUID,
        eviction: @escaping @Sendable (ChatID) async -> Void
    ) async {
        guard idleEvictionTasks[chatID]?.token == token else { return }
        // The delayed task is complete before the host begins its async
        // reservation/close work. A refusal can now reliably install exactly
        // one replacement timer instead of leaving a completed task recorded.
        idleEvictionTasks.removeValue(forKey: chatID)
        await eviction(chatID)
    }
}

// MARK: - Errors

enum DaemonChatError: Error, LocalizedError {
    case noStore(WikiID)
    case noSession(String)
    case emptyMessage
    case preflightFailed(String)
    case midGeneration
    case shutdownStarted
    case noPendingPermission(String)
    case permissionRequestMismatch

    var errorDescription: String? {
        switch self {
        case .noStore(let id):
            return "No store found for wiki \(id)"
        case .noSession(let id):
            return "No live chat session for \(id)"
        case .emptyMessage:
            return "The chat message is empty"
        case .preflightFailed(let msg):
            return msg
        case .midGeneration:
            return "A turn is currently generating — wait for it to finish"
        case .shutdownStarted:
            return "Chat shutdown has started"
        case .noPendingPermission(let id):
            return "No pending permission request for chat \(id)"
        case .permissionRequestMismatch:
            return "The permission resolution does not match the pending request"
        }
    }
}

#endif // canImport(WikiFSEngine)
