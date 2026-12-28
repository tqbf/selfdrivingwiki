// pattern: Imperative Shell

#if os(macOS)
import ACPModel
import Foundation
import Observation
import WikiFSCore
import WikiFSEngine

/// App-side observable mirror over reducer-owned chat client state. Transcript
/// consumers bind `displayTranscript`, never launcher-shaped event arrays.
@MainActor
@Observable
public final class RemoteChatSession {
    static let committedHistoryPageSize = 200
    private static let authoritativeSnapshotRetryDelays: [Duration] = [
        .milliseconds(50),
        .milliseconds(100),
        .milliseconds(250),
    ]

    public let chatID: ChatSessionKey
    public let instanceID = UUID()

    public private(set) var syncState: ChatClientSyncState?
    private(set) var displayTranscript: ChatDisplayTranscript = .empty
    /// Projection input for the presentation layer: the same merged items and
    /// validated active content block that produce `displayTranscript`, kept as
    /// one snapshot so the view can append local echo rows and re-project.
    private(set) var displayProjectionInput: TranscriptProjectionInput = .empty
    public private(set) var runState: ChatRunState = .idle
    public var syncStatus: ChatClientSyncStatus? { syncState?.syncStatus }

    /// Turn identities this session already knows authoritatively or through
    /// its own optimistic overlay: committed rows, overlay user messages, the
    /// active turn, and queued turns. The presentation drops a view-local
    /// outgoing echo as soon as its turn appears here, which is exactly when
    /// authoritative data has taken over rendering that turn.
    var knownTurnIDs: Set<ChatTurnID> {
        guard let syncState else { return [] }
        var ids = Set<ChatTurnID>()
        ids.formUnion(syncState.committedItems.compactMap { $0.item.turnID })
        if let projection = syncState.projection {
            for item in projection.transcriptOverlay {
                guard case .message(let message) = item, message.role == .user else { continue }
                ids.insert(message.turnID)
            }
            ids.formUnion(projection.queuedTurns.map(\.submission.turnID))
            if let activeTurn = projection.activeTurn {
                ids.insert(activeTurn.turnID)
            }
        }
        return ids
    }

    public var exitStatus: Int32?
    public var runningKind: WikiOperation.Kind?
    public var runStartedAt: Date?
    public var preflightError: String?
    public var pendingPermissions: [PendingPermission] = []
    public var thinkingOption: ThinkingEffortOption?
    public var stderr: String = ""
    public var lastActivityAt: Date?
    public var currentProcessID: Int32?

    public var onSetChatConfigOption: (@Sendable (String, String) async -> Void)?
    public var onRequestAuthoritativeSnapshot: (@Sendable () async throws -> ChatSyncSnapshot)?
    public var onLoadCommittedHistoryPage: (@MainActor @Sendable (ChatTranscriptCursor?) async throws -> ChatTranscriptPage)?

    public private(set) var runTotalUsage: SessionUsage?

    public var logFileURL: URL? { syncState?.projection?.runMetadata.logFileURL }
    public var debugFolderURL: URL? { syncState?.projection?.runMetadata.debugFolderURL }
    public var availableThinkingOptions: [ThinkingEffortOption.Choice] {
        thinkingOption?.choices ?? []
    }

    public var pendingModelOverride: (providerId: ProviderID, modelId: ModelID?)?
    /// Draft-only configured thinking intent before a persisted chat row exists.
    public var pendingConfiguredThinkingOptionID: ChatConfigurationValueID?

    /// Cached provider configuration observed by the composer. This changes
    /// only at session creation or after an atomic Settings save; it must not
    /// be decoded from disk while SwiftUI evaluates `ChatDetailView.body`.
    public private(set) var providerConfiguration: AgentProvidersConfig

    @ObservationIgnored private var snapshotRequestTask: Task<Void, Never>?
    @ObservationIgnored private var snapshotRetryTask: Task<Void, Never>?
    @ObservationIgnored private var snapshotRetryAttempt = 0
    @ObservationIgnored private var historyLoadTask: Task<Void, Never>?
    @ObservationIgnored private var historyLoadTarget: ChatTranscriptCursor = .zero
    @ObservationIgnored private let providersConfigurationDirectory: URL

    public convenience init(chatID: ChatSessionKey) {
        self.init(
            chatID: chatID,
            providersConfigurationDirectory: Self.resolveProvidersContainerDirectory()
        )
    }

    /// Internal injection keeps the file-backed cache deterministic in the
    /// app-target regression suite without widening the public session API.
    init(chatID: ChatSessionKey, providersConfigurationDirectory: URL) {
        let directory = providersConfigurationDirectory.standardizedFileURL
        self.chatID = chatID
        self.syncState = chatID.chatID.map { ChatClientSyncState(chatID: $0) }
        self.providersConfigurationDirectory = directory
        self.providerConfiguration = AgentProvidersConfig.loadOrSeed(from: directory)
    }

    func markNotLive() {
        runState = .idle
    }

    func ingest(_ update: ChatSyncUpdate) {
        guard update.projection.chatID == chatID.chatID else { return }
        ChatDiagnostics.observe(
            stage: .syncAcceptance,
            correlation: .init(
                chat: .init(rawValue: update.projection.chatID.rawValue),
                generation: .init(rawValue: update.projection.generation.rawValue),
                updateSequence: .init(UInt64(max(0, update.projection.lastIncludedSequence.rawValue)))
            ),
            detail: "live-update"
        )
        apply(.applyUpdate(update))
    }

    func ingest(_ envelope: QueueEventEnvelope) {
        guard envelope.chatID == chatID.chatID else { return }
        do {
            ingest(try envelope.decodedChatSyncUpdate())
        } catch {
            DebugLog.agent("RemoteChatSession.ingest rejected envelope for \(chatID): \(error)")
        }
    }

    func hydrate(from snapshot: ChatSyncSnapshot) {
        clearAuthoritativeSnapshotRetryBackoff()
        apply(.applySnapshot(snapshot))
    }

    func optimisticSubmit(_ submission: ChatTurnSubmission) {
        apply(.optimisticSubmit(submission))
    }

    func optimisticSubmitFailed(turnID: ChatTurnID) {
        apply(.optimisticSubmitFailed(turnID))
    }

    private func apply(_ action: ChatClientSyncAction) {
        guard let state = syncState else { return }
        let reduction = ChatClientSyncReducer.reduce(state, action)
        ChatDiagnostics.observe(
            stage: .syncReconciliation,
            outcome: reduction.state.syncStatus == .synchronized ? .accepted : .recovered,
            correlation: .init(chat: .init(rawValue: state.chatID.rawValue)),
            detail: "client-sync"
        )
        syncState = reduction.state
        if reduction.state.syncStatus == .synchronized {
            clearAuthoritativeSnapshotRetryBackoff()
        }
        projectDisplayState()
        runEffects(reduction.effects)
    }

    private func projectDisplayState() {
        guard let syncState else {
            displayTranscript = .empty
            displayProjectionInput = .empty
            runState = .idle
            exitStatus = nil
            runningKind = nil
            runStartedAt = nil
            preflightError = nil
            pendingPermissions = []
            thinkingOption = nil
            stderr = ""
            lastActivityAt = nil
            currentProcessID = nil
            runTotalUsage = nil
            return
        }

        let items = syncState.displayTranscriptItems
        let activeContentBlock = syncState.projection.flatMap { projection in
            projection.activeContentBlock.flatMap { block in
                ChatDisplayActiveContentBlock(validating: block, among: items)
            }
        }
        displayTranscript = ChatDisplayProjection.project(
            items: items,
            activeContentBlock: activeContentBlock
        ).transcript
        // Assigned before the projection early-return below: a projection-nil
        // session still carries committed items the presentation can render.
        displayProjectionInput = TranscriptProjectionInput(
            items: items,
            activeContentBlock: activeContentBlock
        )

        guard let projection = syncState.projection else {
            runState = .idle
            exitStatus = nil
            runningKind = nil
            runStartedAt = nil
            preflightError = nil
            pendingPermissions = []
            thinkingOption = nil
            stderr = ""
            lastActivityAt = nil
            currentProcessID = nil
            runTotalUsage = nil
            return
        }

        runState = Self.runState(from: projection)
        exitStatus = nil
        runningKind = projection.runMetadata.runKindRaw.flatMap(WikiOperation.Kind.init(rawValue:))
        runStartedAt = projection.runMetadata.runStartedAt
        preflightError = projection.runMetadata.preflightError
        pendingPermissions = projection.pendingPermission.map { [Self.pendingPermission(from: $0)] } ?? []
        thinkingOption = projection.runMetadata.thinkingOption
        stderr = projection.diagnostics.stderr
        lastActivityAt = projection.diagnostics.lastActivityAt
        currentProcessID = projection.diagnostics.currentProcessID
        runTotalUsage = projection.usage
    }

    private func runEffects(_ effects: [ChatClientSyncEffect]) {
        for effect in effects {
            switch effect {
            case .requestAuthoritativeSnapshot:
                requestAuthoritativeSnapshotIfNeeded()
            case .loadCommittedHistory(let cursor):
                scheduleCommittedHistoryLoad(to: cursor)
            }
        }
    }

    private func requestAuthoritativeSnapshotIfNeeded() {
        guard snapshotRequestTask == nil else { return }
        guard let loader = onRequestAuthoritativeSnapshot else { return }
        snapshotRequestTask = Task { [weak self] in
            do {
                let snapshot = try await loader()
                await MainActor.run {
                    self?.snapshotRequestTask = nil
                    self?.clearAuthoritativeSnapshotRetryBackoff()
                    self?.hydrate(from: snapshot)
                }
            } catch {
                await MainActor.run {
                    self?.snapshotRequestTask = nil
                    let sessionKey = self.map { String(describing: $0.chatID) } ?? "unknown"
                    DebugLog.agent("RemoteChatSession snapshot request failed for \(sessionKey): \(error)")
                    self?.scheduleAuthoritativeSnapshotRetryIfNeeded()
                }
            }
        }
    }

    private func scheduleAuthoritativeSnapshotRetryIfNeeded() {
        guard syncState?.syncStatus != .synchronized else { return }
        guard snapshotRetryTask == nil else { return }
        guard snapshotRetryAttempt < Self.authoritativeSnapshotRetryDelays.count else { return }

        let delay = Self.authoritativeSnapshotRetryDelays[snapshotRetryAttempt]
        snapshotRetryAttempt += 1
        snapshotRetryTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                await MainActor.run {
                    self?.snapshotRetryTask = nil
                }
                return
            }
            await MainActor.run {
                self?.snapshotRetryTask = nil
                self?.requestAuthoritativeSnapshotIfNeeded()
            }
        }
    }

    private func clearAuthoritativeSnapshotRetryBackoff() {
        snapshotRetryTask?.cancel()
        snapshotRetryTask = nil
        snapshotRetryAttempt = 0
    }

    private func scheduleCommittedHistoryLoad(to target: ChatTranscriptCursor) {
        historyLoadTarget = max(historyLoadTarget, target)
        guard historyLoadTask == nil else { return }
        historyLoadTask = Task { [weak self] in
            await self?.drainCommittedHistoryLoads()
        }
    }

    private func drainCommittedHistoryLoads() async {
        defer {
            historyLoadTask = nil
            historyLoadTarget = .zero
        }

        guard let loader = onLoadCommittedHistoryPage else { return }

        while Task.isCancelled == false,
              let syncState,
              syncState.loadedCommittedCursor < historyLoadTarget {
            let afterCursor: ChatTranscriptCursor? = syncState.loadedCommittedCursor == .zero
                ? nil
                : syncState.loadedCommittedCursor
            let page: ChatTranscriptPage
            do {
                page = try await loader(afterCursor)
            } catch {
                DebugLog.store("RemoteChatSession.loadCommittedHistory failed for \(chatID): \(error)")
                return
            }
            guard Task.isCancelled == false else { return }

            let loadedCursor = page.nextCursor
                ?? page.items.last?.cursor
                ?? syncState.loadedCommittedCursor
            apply(.appendCommittedHistory(items: page.items, loadedCursor: loadedCursor))
            historyLoadTarget = max(historyLoadTarget, page.checkpoint)
            if loadedCursor >= historyLoadTarget || loadedCursor == syncState.loadedCommittedCursor {
                return
            }
        }
    }

    /// The authoritative daemon attention for this chat, if a projection has
    /// arrived. Reads the server projection rather than a second client state.
    public var attention: ChatAttentionState {
        syncState?.projection?.attention ?? .none
    }

    /// Durable daemon turns still waiting to be dispatched.
    public var daemonQueuedTurnIDs: [ChatTurnID] {
        syncState?.projection?.queuedTurns.map(\.submission.turnID) ?? []
    }

    public var activeTurn: ChatTurnSnapshot? {
        syncState?.projection?.activeTurn
    }

    /// True when no daemon work remains for this chat, so a locally queued
    /// message may be sent. A terminal active row is compatible with
    /// readiness: the turn is finished, not pending. A promoted daemon
    /// follower is not ready, because it must finish first.
    ///
    /// Cancellation and its failure attentions are never ready: the cancelled
    /// turn still owns pending status until its settlement commits.
    ///
    /// A settled cancellation closes the runtime, so its projection is not
    /// live and the run state is `.idle`, not `.warm`. That closed projection
    /// is ready too: the next submit starts a fresh runtime (#1443). Only an
    /// `.idle` with no projection at all is not ready, because the daemon
    /// state is not known yet.
    public var isReadyForLocalQueueDrain: Bool {
        switch runState {
        case .warm:
            break
        case .idle:
            guard syncState?.projection != nil else { return false }
        case .queued, .answering, .cancelling:
            return false
        }
        switch attention {
        case .cancellationPersistenceFailed, .runtimeCleanupFailed:
            return false
        case .none, .permissionRequired, .turnFailed, .interruptedTurn:
            break
        }
        guard daemonQueuedTurnIDs.isEmpty else { return false }
        guard let activeTurn else { return true }
        return activeTurn.state.isTerminal
    }

    private static func runState(from projection: ChatSyncProjection) -> ChatRunState {
        guard projection.isLive else { return .idle }
        guard let activeTurn = projection.activeTurn else { return .warm }
        switch activeTurn.state {
        case .queued:
            return .queued
        case .submitting, .responding, .awaitingPermission:
            return .answering
        case .cancelling:
            return .cancelling
        case .terminal:
            return .warm
        }
    }

    private static func pendingPermission(from request: ChatPendingPermissionRequest) -> PendingPermission {
        PendingPermission(
            toolCallId: request.toolCallID,
            title: request.title,
            toolName: nil,
            inputSummary: request.message,
            options: request.options.map { permissionOption(from: $0) },
            requestID: request.requestID
        )
    }

    private static func permissionOption(from option: ChatPermissionOption) -> PermissionOption {
        let kind: String = switch option.behavior {
        case .allow:
            "allow_once"
        case .deny:
            "reject_once"
        case .cancel:
            "cancel"
        }
        return PermissionOption(kind: kind, name: option.label, optionId: option.id.rawValue)
    }

    // MARK: - Provider config surface

    public static func resolveProvidersContainerDirectory() -> URL {
        DebugLog.trying("resolve providers container", operation: { try DatabaseLocation.appGroupContainerDirectory() })
            ?? FileManager.default.temporaryDirectory
    }

    public func resolveProvidersContainerDirectory() -> URL {
        providersConfigurationDirectory
    }

    public func providersConfig() -> AgentProvidersConfig {
        providerConfiguration
    }

    /// Refreshes the observable cache after Settings has atomically saved the
    /// shared sidecar. Calling this outside `body` keeps render work pure.
    public func refreshProvidersConfig() {
        providerConfiguration = AgentProvidersConfig.loadOrSeed(
            from: providersConfigurationDirectory
        )
    }

    public func resolveSelectedProvider() -> AgentProvider {
        providersConfig().selectedProvider()
    }

    public func selectedModelId(forProvider providerId: ProviderID) -> ModelID? {
        providersConfig().selectedModelId(forProvider: providerId)
    }

    @discardableResult
    public func toggleFavoriteModel(_ modelId: ModelID, forProvider providerId: ProviderID) -> AgentProvidersConfig {
        let dir = providersConfigurationDirectory
        let updated = providersConfig().togglingFavoriteModel(modelId, forProvider: providerId)
        providerConfiguration = updated
        Task { @MainActor [weak self] in
            do {
                self?.providerConfiguration = try await AgentProvidersConfigStore(directory: dir).mutate {
                    $0.togglingFavoriteModel(modelId, forProvider: providerId)
                }
            } catch {
                DebugLog.store("RemoteChatSession.toggleFavoriteModel save failed (provider=\(providerId.rawValue) model=\(modelId.rawValue)): \(error)")
                self?.refreshProvidersConfig()
            }
        }
        return updated
    }

    // MARK: - Mid-session thinking effort

    public func setThinkingEffort(
        _ valueID: ChatConfigurationValueID,
        configOptionID: ChatConfigurationOptionID?
    ) {
        let resolvedConfigID = thinkingOption.map {
            ChatConfigurationOptionID(rawValue: $0.configId)
        } ?? configOptionID
        guard let resolvedConfigID else { return }
        DebugLog.agent("RemoteChatSession.setThinkingEffort: value=\(valueID.rawValue) configId=\(resolvedConfigID.rawValue)")
        if let option = thinkingOption {
            thinkingOption = option.withCurrentValue(valueID.rawValue)
        }
        let callback = onSetChatConfigOption
        Task { await callback?(resolvedConfigID.rawValue, valueID.rawValue) }
    }

    // MARK: - Per-chat debug/log URL resolution

    public func debugFolderURL(forChat id: String) -> URL? {
        AgentLauncher.debugFolderURLStatic(forChat: id)
    }

    public func logFileURL(forChat id: String) -> URL? {
        AgentLauncher.logFileURLStatic(forChat: id)
    }

    // MARK: - Wiring

    func installHistoryLoader(
        _ loader: @escaping @MainActor @Sendable (ChatTranscriptCursor?) async throws -> ChatTranscriptPage
    ) {
        onLoadCommittedHistoryPage = loader
        guard let syncState,
              let committedCursor = syncState.projection?.committedCursor,
              syncState.loadedCommittedCursor < committedCursor else { return }
        // Rehydration may accept a daemon snapshot before the detail view mounts
        // and installs its store-backed loader. The initial history effect has
        // nowhere to load from in that ordering, so resume the accepted cursor
        // now instead of waiting for another daemon update that may never come.
        scheduleCommittedHistoryLoad(to: committedCursor)
    }

    // MARK: - Reset

    func startNewChat() {
        reset()
    }

    func reset() {
        syncState = chatID.chatID.map { ChatClientSyncState(chatID: $0) }
        displayTranscript = .empty
        displayProjectionInput = .empty
        runState = .idle
        exitStatus = nil
        runningKind = nil
        runStartedAt = nil
        preflightError = nil
        pendingPermissions = []
        thinkingOption = nil
        pendingModelOverride = nil
        pendingConfiguredThinkingOptionID = nil
        runTotalUsage = nil
        stderr = ""
        lastActivityAt = nil
        currentProcessID = nil
        snapshotRequestTask?.cancel()
        snapshotRequestTask = nil
        snapshotRetryTask?.cancel()
        snapshotRetryTask = nil
        snapshotRetryAttempt = 0
        historyLoadTask?.cancel()
        historyLoadTask = nil
        historyLoadTarget = .zero
    }
}
#endif
