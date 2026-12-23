#if os(macOS)
import Foundation
import ACP
import ACPModel
import WikiFSCore

/// The ACP (Agent Client Protocol) backend — a second `AgentBackend` conformer
/// per `plans/acp-backend-and-permissions.md`. The app is ACP-only.
///
/// The app is the ACP **client**; it launches any ACP agent subprocess over
/// JSON-RPC/stdio (`wiedymi/swift-acp`) and consumes per-turn `session/update`
/// notifications, translating them into backend-neutral `AgentEvent`s. Writes
/// are mediated structurally by `session/request_permission` — the
/// always-ask/yolo lever — implemented here behind a `PermissionPolicy` + the
/// `ACPPermissionDelegate` `ClientDelegate`.
///
/// **Turn-boundary contract** (the port's hard requirement, see
/// `AgentBackend.swift`): every turn MUST end with `.messageStop`. ACP does NOT
/// send an explicit turn-end *notification*; the turn ends when the
/// `session/prompt` **request** returns (carrying `stopReason`). So `send`
/// synthesizes `.messageStop` from the prompt's completion / `stopReason`
/// (`.endTurn`/`.maxTokens`/`.refusal`/`.cancelled`/`.maxTurnRequests` →
/// `.messageStop`), keying turn end off the
/// `message_stop` wire line. The launcher releases the generation gate / edit
/// lock / transcript flush off `AgentEvent.endsGeneration`.
///
/// **Concurrency shape** (validated against `swift-concurrency-pro`):
/// - `ACPBackend` is an `actor`; it owns a map of `ACPSession` records. The
///   `Client` (itself an actor, hence `Sendable`) and `SessionId` are `Sendable`
///   and may cross isolation boundaries — so the per-turn drain Task can hold
///   them without `@unchecked Sendable`.
/// - `send` returns an `AsyncStream` whose `onStart` spawns a detached
///   `Task` that runs `client.sendPrompt` (which **blocks until the whole turn
///   is done**) and, in the same Task, drains `client.notifications` for this
///   session's `session/update`s. The stream finishes when the prompt task
///   completes — synthesizing `.messageStop` — or errors. We do NOT await
///   `sendPrompt` inline (that would deadlock the consumer: notifications can't
///   be delivered until the consumer drains, and the consumer can't drain until
///   `send` returns the stream).
/// - The cancellation bridge (`onTermination`) cancels the prompt task and
///   sends `session/cancel`.
/// - `.unbounded` buffering — the `@MainActor` consumer drains promptly and
///   tokens must never be dropped (same invariant as the CLI backend).
///
/// **Spike scope:** not wired into the launcher/UI yet (a later slice). No
/// live-agent end-to-end testing; the translator + permission policy are
/// unit-tested with no subprocess.
public actor ACPBackend: AgentBackend {

    /// How the configured ACP agent subprocess is spawned. Pluggable (NOT locked
    /// to the Zed adapter) — the user points at any ACP agent via `AgentProvider`.
    /// Resolved from `BackendProfile` (`providerHints`/`model`)
    /// so the path + the auth key stay backend-internal concerns, matching how
    /// the launcher's `CLIProfile` carries.
    ///
    /// Slice 3: now also carries the configured API key (for agents that require
    /// auth), threaded in via `providerHints["acpAgentApiKey"]`.
    struct AgentSpawnConfig: Sendable {
        let executablePath: String
        let arguments: [String]
        let workingDirectory: String?
        /// The Keychain-backed API key for agents that require auth. nil when no
        /// key is configured (→ a `missingCredentials` preflight error IF the
        /// agent advertises `authMethods`).
        let apiKey: String?
        /// Extra environment merged over the inherited process environment (+ the
        /// `WIKI_DB`/`WIKICTL`/`PATH` vars `start()` sets from
        /// `profile.cli`) when spawning the subprocess. Sourced from
        /// `providerHints`' `env.`-prefixed entries — the same convention
        /// `AgentProvider.env` is threaded through by
        /// `AgentBackendFactory.providerHints` (Phase 2,
        /// `plans/acp-multi-provider.md`). Empty for providers with no extra env.
        let environment: [String: String]

        init(
            executablePath: String,
            arguments: [String] = [],
            workingDirectory: String? = nil,
            apiKey: String? = nil,
            environment: [String: String] = [:]
        ) {
            self.executablePath = executablePath
            self.arguments = arguments
            self.workingDirectory = workingDirectory
            self.apiKey = apiKey
            self.environment = environment
        }
    }

    /// One live ACP session: the client (actor), the ACP session id, the
    /// permission delegate (which holds the pending-permissions map + policy),
    /// and the models the agent advertised at `session/new`. All fields are
    /// `Sendable`, so this record can be read off-actor by the per-turn drain
    /// Task and by the launcher's model-cache capture.
    private struct ACPSession: Sendable {
        let client: Client
        let sessionId: SessionId
        let permissionDelegate: ACPPermissionDelegate
        /// The models the agent advertised (`session/new` →
        /// `NewSessionResponse.models`). nil when the agent didn't advertise a
        /// list (older agents). Captured at start so the launcher can cache them
        /// per-provider for the model picker (#329).
        ///
        /// `var` (not `let`) so per-stage-model-selection's `applyModelIfNeeded`
        /// (§4.5) can refresh `currentModelId` in place after a successful
        /// `setModel` — HIGH #1: previously the `setModel` return was discarded
        /// and `modelsInfo.currentModelId` reported the pre-`setModel`
        /// advertised default forever, so `sessionUsage(for:)` / `summary.json`
        /// / the debug artifact all lied about which model actually ran.
        /// `ModelsInfo` is a `public struct` value type in `ACPModel`, so
        /// reassigning a fresh copy with the applied id is value-type-safe
        /// (no cross-session bleed); see `AgentProviderModelCache.swift` for the
        /// pure `ACPModelSelectionResolver` decision that drives the refresh.
        var modelsInfo: ModelsInfo?
        /// The config options the agent advertised (`session/new` →
        /// `NewSessionResponse.configOptions`), e.g. the `thought_level`
        /// select (high/medium/low). nil when the agent advertises none. Captured
        /// at start so the launcher can surface the current thinking effort in
        /// the chat toolbar + Activity window (#566). Updated in-place when a
        /// `.configOptionUpdate` notification arrives (the session record is a
        /// struct stored in the actor's `sessions` map, so we reassign).
        var configOptions: [SessionConfigOption]?
        /// Session-lifetime notification fanout (cause 6 fix,
        /// `plans/acp-stall-recovery.md` §1b). Replaces the per-turn
        /// re-acquisition of `client.notifications`.
        let notificationFanout: NotificationFanout
        /// The session-lifetime drain task (owns the single `client.notifications`
        /// iterator). Cancelled in `cancel`.
        let drainTask: Task<Void, Never>?
        /// The system prompt, injected into the first turn's user message so it
        /// reaches the agent regardless of whether it reads CLAUDE.md/AGENTS.md
        /// from cwd (Claude Code does; OpenCode, Hermes, Pi may not). The file
        /// writes in `deliverSystemPrompt` are the complementary delivery path.
        let systemPrompt: String
        /// Flipped after the first `send` injects `systemPrompt`. ACP sessions
        /// carry context across turns, so one injection suffices.
        var systemPromptInjected: Bool
    }

    private var sessions: [String: ACPSession] = [:]

    /// A launched + initialized + authenticated subprocess with no active session,
    /// or one that has sessions opened on it. This is the warm-process state from
    /// `plans/acp-session-efficiency.md` Phase 1: the process lifecycle (launch +
    /// initialize + authenticate) is separated from the session lifecycle
    /// (newSession + setModel), so multiple sessions can be created and closed on
    /// one subprocess without killing it. Cleared in `cancel()`.
    ///
    /// The notification drain + stderr forwarding are process-lifetime tasks owned
    /// here — started in `startProcess()`, cancelled in `cancel()`. Each
    /// `createSession()` creates an `ACPSession` that subscribes to the same
    /// `NotificationFanout`. `closeSession()` does NOT finish the fanout (only
    /// `cancel()` does) — safe because the generation gate serializes turns, so at
    /// most one session is actively prompting at a time.
    private struct WarmProcess: Sendable {
        let runContext: AgentRunContext?
        let client: Client

        func requireMatchingRouting(_ requested: AgentRunContext?) throws {
            guard runContext?.workspaceID == requested?.workspaceID,
                  runContext?.scopedRun == requested?.scopedRun
            else { throw ACPBackendError.runRoutingMismatch }
        }
        let permissionDelegate: ACPPermissionDelegate
        let initResponse: InitializeResponse
        let notificationFanout: NotificationFanout
        let drainTask: Task<Void, Never>
        let stderrTask: Task<Void, Never>?
        /// Whether the agent advertised `sessionCapabilities.close` at `initialize`
        /// time. If not supported, `closeSession()` degrades to a no-op (the
        /// session context is freed when the process eventually terminates).
        let canCloseSession: Bool
        /// Phase 2: whether the agent advertised `sessionCapabilities.resume`
        /// (fastest crash recovery — restores the session without history replay).
        let canResume: Bool
        /// Phase 2: whether the agent advertised `loadSession: true`
        /// (slower fallback — replays history as notifications).
        let canLoadSession: Bool
        /// Phase 2: whether the agent advertised `sessionCapabilities.list`
        /// (used for the optional health-check ping in death detection).
        let canListSessions: Bool
        /// Phase 2: set to false when the subprocess dies (sendPrompt error or
        /// `kill(pid, 0) != 0`). When false, `resume()` spawns a new process.
        var processIsAlive: Bool
        /// Whether the agent advertised `sessionCapabilities.fork` at `initialize`
        /// time (Phase 3, `plans/acp-session-efficiency.md` §4). If not supported,
        /// `forkSession()` returns `nil` and the caller falls back to a fresh
        /// `createSession()` (current behavior — no context inheritance but no
        /// correctness risk).
        let canForkSession: Bool
    }

    private var warmProcess: WarmProcess?

    /// #727: the provider id this backend was spawned for (threaded in via
    /// `HintKey.acpProviderId` from the launcher). nil until `start()` is
    /// called. Used by the `send()` catch block to pass to
    /// `ProviderQuotaDetector` for family disambiguation.
    private var providerId: ProviderID?

    /// The per-run debug logger (verbose ACP wire trace). Created in
    /// `startProcess()` from `profile.debugLogURL`. nil when debug logging is
    /// disabled or the folder can't be created. Captured into off-actor tasks
    /// (drain/prompt/permission) — it's `Sendable`.
    private var debugLogger: DebugRunLogger?

    /// Phase 2: the ACP `SessionId` of the last active session, tracked for
    /// crash recovery. Set in `createSession()`, cleared in `closeSession()`
    /// (intentional close — not a crash) and `cancel()` (full teardown).
    /// `resume()` also sets this to the resumed session's ID.
    private var resumableSessionId: SessionId?

    /// Phase 2: the last `onExit` callback from `start()`/`createSession()`,
    /// saved so `resume()` can re-bind it on a new subprocess.
    private var savedOnExit: (@Sendable (Int) -> Void)?

    /// Phase 4: per-session usage trackers (cumulative token/cost from
    /// `UsageUpdate` + `SessionPromptResponse.usage`). Keyed by
    /// `SessionHandle.id`. Created in `createSession()` /
    /// `registerResumedSession()`; cleaned up in `closeSession()` / `cancel()`.
    /// Read by `sessionUsage(for:)` / `contextUsage(for:)` after a turn drains.
    private var usageStates: [String: SessionUsageState] = [:]

    /// #544 live progress: optional per-run callback invoked from the
    /// notification drain loop on every `usage_update` with the session's
    /// current `SessionUsage` snapshot. Installed by the launcher at run start
    /// (it downcasts the backend to `ACPBackend` and sets this); cleared in
    /// `cancel()`. The callback hops to the main actor in the caller's
    /// `onLiveUsage` closure before emitting to the queue. nil when live
    /// progress isn't requested (non-ACP backends, test stubs).
    ///
    /// The snapshot carries the current session's `SessionUsageState` totals —
    /// cumulative token counts + the latest context window + cost. It does NOT
    /// carry `modelId`/`providerLabel`/`thinkingLevel` (those live on the
    /// session record + the launcher's config); the launcher enriches the
    /// snapshot before forwarding to the queue. For the full cross-phase run
    /// total, the launcher accumulates `runTotalUsage` at each phase's end via
    /// `capturePhaseUsage`. The Activity window shows the live snapshot during
    /// the run and the merged total on completion.
    public var liveUsageCallback: (@Sendable (SessionHandle, SessionUsage) -> Void)?

    /// #544 live progress: async setter for `liveUsageCallback` — actor-isolated
    /// mutation must hop to the actor. The launcher calls this from its
    /// `installLiveUsageCallback` (which runs off the ACP actor). Passing nil
    /// detaches the callback (used in `cancel()`).
    public func setLiveUsageCallback(_ cb: (@Sendable (SessionHandle, SessionUsage) -> Void)?) {
        liveUsageCallback = cb
    }

    /// The injected permission policy (yolo vs alwaysAsk). Defaults to `yolo`
    /// — the safe default per the design doc's caveat (always-ask enforcement
    /// depends on the agent emitting `request_permission`, which not all do).
    private let permissionPolicy: PermissionPolicy

    /// #606: the per-session auto-reject budget for deferred permission
    /// requests. nil = no timer (interactive chat — current behavior); non-nil
    /// = a stuck permission auto-rejects after this `Duration` so an unattended
    /// pipeline (ingest/lint) can't stall for the full 1800s ceiling. Threaded
    /// into `ACPPermissionDelegate` at `startProcess`.
    private let permissionBudget: Duration?

    /// The client capabilities advertised at `initialize`. fs read/write +
    /// terminal (the structural second gate from the design doc).
    private let capabilities: ClientCapabilities

    /// Hard ceiling on total turn duration — backstop against a chatty agent
    /// that streams forever without finishing.
    private let turnCeilingTimeout: TimeInterval

    /// #1364: maximum notification silence before the turn watchdog declares
    /// an idle stall and recovers the turn. nil (default) disables idle
    /// monitoring — the interactive-chat configuration. The queued lanes
    /// (ingest/lint) pass `TurnLivenessPolicy.idleStallTimeout(for:)` (300s)
    /// so a wedged phase cannot sit with a frozen event count for a full
    /// ceiling. Read per poll from the session fanout's activity timestamp.
    private let idleStallTimeout: TimeInterval?

    /// Watchdog poll interval (seconds).
    private let watchdogPollInterval: TimeInterval

    /// #615: drain-end grace timeout for recovering a hung `sendPrompt`. Armed
    /// ONLY inside the per-turn drain task's post-`for-await` exit path, gated
    /// by `!Task.isCancelled` (i.e. ONLY when the per-turn subscription ended
    /// via fanout-finish — transport closed / subprocess died — NOT via the
    /// normal `defer { drainTask.cancel() }` that fires when `sendPrompt`
    /// returns). On a normal streaming turn the drain loop is still iterating
    /// when the prompt completes, so this timer is never even created. Sleeps
    /// `drainGraceTimeout` as a buffer for the ACP SDK to surface the broken
    /// transport as a thrown error (handled by the existing catch path); if the
    /// SDK neither returns nor throws within the buffer (the #615 symptom),
    /// `TurnRecoveryGrace.arm()` synthesizes the recovery events + finishes the
    /// continuation. Defaults to `.seconds(3)`. See `plans/615-turn-completion-hang.md`.
    private let drainGraceTimeout: Duration

    /// Phase 4: maximum number of executor sessions to run concurrently via
    /// `withTaskGroup`. Defaults to `1` (serial executors — current behavior)
    /// which is the safe conservative default. Values `> 1` enable parallel
    /// execution: N source files are processed concurrently on N forked
    /// sessions of the same subprocess. This requires the agent to handle
    /// concurrent `session/prompt` calls on different sessions, plus Phase 3's
    /// `forkSession` for the parallel-fork pattern.
    private let maxConcurrentExecutors: Int

    init(
        permissionPolicy: PermissionPolicy = .bypass,
        budget: Duration? = nil,
        capabilities: ClientCapabilities = ACPBackend.defaultCapabilities,
        turnCeilingTimeout: TimeInterval = TurnLivenessPolicy.defaultCeilingTimeout,
        idleStallTimeout: TimeInterval? = nil,
        watchdogPollInterval: TimeInterval = TurnLivenessPolicy.defaultPollInterval,
        drainGraceTimeout: Duration = .seconds(3),
        maxConcurrentExecutors: Int = 1,
        resolveBunRuntime: @escaping @Sendable () async -> RuntimeCommandResolution? = ACPBackend.defaultResolveBunRuntime,
        probeExecutable: @escaping @Sendable (URL) -> RuntimeExecutableProbeOutcome = RuntimeFileProbe.probe,
        recentSandboxDenials: @escaping @Sendable (Date, [String]) async -> [String] = ACPBackend.defaultSandboxDenials
    ) {
        self.permissionPolicy = permissionPolicy
        self.permissionBudget = budget
        self.capabilities = capabilities
        self.turnCeilingTimeout = turnCeilingTimeout
        self.idleStallTimeout = idleStallTimeout
        self.watchdogPollInterval = watchdogPollInterval
        self.drainGraceTimeout = drainGraceTimeout
        self.maxConcurrentExecutors = max(1, maxConcurrentExecutors)
        self.resolveBunRuntime = resolveBunRuntime
        self.probeExecutable = probeExecutable
        self.recentSandboxDenials = recentSandboxDenials
    }

    /// The #1409 production denial query: one bounded unified-log `log show`
    /// over the launch window (same reporter the model probe uses).
    static let defaultSandboxDenials: @Sendable (Date, [String]) async -> [String] = { since, tokens in
        await SandboxDenialReporter.recentDenials(since: since, tokens: tokens)
    }

    /// Resolves the bun runtime used to canonicalize JS-adapter launches
    /// (#1257 Level 1). The default goes through the same login-shell locator
    /// the extractor runtimes use, so the app knows one runtime, not the
    /// user's node/npm state. The full resolution (including the pinned
    /// executable identity) is retained so reuse can verify the binary has
    /// not been swapped underneath the cached path.
    static let defaultResolveBunRuntime: @Sendable () async -> RuntimeCommandResolution? = {
        guard let name = ExtractorRuntimeName(rawValue: "bun") else { return nil }
        guard case .resolved(let resolution) = await RuntimeCommandLocator().locate(name) else {
            return nil
        }
        return resolution
    }

    /// The bun resolver for adapter canonicalization (injectable for tests).
    private let resolveBunRuntime: @Sendable () async -> RuntimeCommandResolution?
    /// The identity probe applied to a cached resolution before reuse
    /// (injectable so the memoization contract is testable without a real
    /// file on disk).
    private let probeExecutable: @Sendable (URL) -> RuntimeExecutableProbeOutcome
    /// #1409 injectable seam: the bounded unified-log denial query run when
    /// the chat launch/initialize window fails (production default pins
    /// `SandboxDenialReporter.recentDenials`). Same shape as the probe's
    /// seam so both failure paths share one reporter.
    private let recentSandboxDenials: SandboxDenialReporter.DenialQuery

    /// Memoized bun resolution lifecycle. `notAttempted` defers the
    /// (potentially slow, login-shell) locate until an adapter-shaped launch
    /// actually needs it; `inFlight` parks the shared locate so concurrent
    /// starts run exactly one; `resolved(nil)` negative-caches a failed
    /// resolution for this backend — an accepted deviation from the locator's
    /// never-cache-failures contract, because backends are retained and the
    /// npx fallback still works (a bun installed later is picked up by the
    /// next backend); `resolved(.some)` keeps the pinned identity, re-probed
    /// before every reuse so a swapped binary invalidates the cache.
    private enum BunResolutionState {
        case notAttempted
        case inFlight(Task<RuntimeCommandResolution?, Never>)
        case resolved(RuntimeCommandResolution?)
    }

    private var bunResolutionState: BunResolutionState = .notAttempted

    /// The memoized bun resolution, or nil when unresolvable (the original
    /// command runs unchanged; the caller logs that fallback). Concurrent
    /// callers share one locate; a stale cached identity (binary replaced
    /// under the cached path) re-resolves exactly once. Internal (not
    /// private) so the memoization contract — positive memo, negative memo,
    /// stale-identity re-resolve-once — is directly testable through the
    /// injected resolver/probe seams without spawning a process.
    func resolvedBunResolution() async -> RuntimeCommandResolution? {
        let resolutionTask: Task<RuntimeCommandResolution?, Never>
        switch bunResolutionState {
        case .notAttempted:
            let task = Task { await self.resolveBunRuntime() }
            bunResolutionState = .inFlight(task)
            resolutionTask = task
        case .inFlight(let task):
            resolutionTask = task
        case .resolved(.some(let resolution))
        where Self.resolutionStillValid(resolution, probing: probeExecutable):
            return resolution
        case .resolved(.some):
            // Stale: the binary under the cached path was replaced.
            // Re-resolve exactly once below.
            let task = Task { await self.resolveBunRuntime() }
            bunResolutionState = .inFlight(task)
            resolutionTask = task
        case .resolved(.none):
            return nil
        }
        let resolved = await resolutionTask.value
        // Generation guard (committee round 2): a stale waiter — one whose
        // await resumed after a newer locate was parked — must not clobber
        // the newer in-flight state. Task is Equatable (identity-based), so
        // this commits only if our generation is still current.
        if case .inFlight(let current) = bunResolutionState, current == resolutionTask {
            bunResolutionState = .resolved(resolved)
        }
        return resolved
    }

    /// The locator's documented contract: the pinned identity is verified
    /// before reuse, so a replaced or rewritten executable is not silently
    /// exec'd across a memoized resolution.
    private static func resolutionStillValid(
        _ resolution: RuntimeCommandResolution,
        probing probe: @Sendable (URL) -> RuntimeExecutableProbeOutcome
    ) -> Bool {
        guard case .identity(let identity) = probe(resolution.executableURL) else {
            return false
        }
        return identity == resolution.identity
    }

    /// `fs` read/write + `terminal` — mirrors paseo's `BASE_ACP_CLIENT_CAPABILITIES`
    /// (acp-agent.ts:232). The client performs file writes / terminal commands
    /// on the agent's behalf, which is a second structural gate on top of
    /// `request_permission`.
    static let defaultCapabilities = ClientCapabilities(
        fs: FileSystemCapabilities(readTextFile: true, writeTextFile: true),
        terminal: true
    )

// MARK: - AgentBackend

    public func start(
        profile: BackendProfile,
        systemPrompt: String,
        onExit: @escaping @Sendable (Int) -> Void
    ) async throws -> SessionHandle {
        DebugLog.agent("ACPBackend.start: enter providerHints=\(profile.providerHints)")
        // #727: capture the provider id so the send catch block can pass it
        // to ProviderQuotaDetector for family disambiguation.
        // Hint-dict boundary: providerHints is [String: String] (env-style) —
        // wrap the raw String as ProviderID here.
        if let pid = profile.providerHints[HintKey.acpProviderId.rawValue] {
            providerId = ProviderID(rawValue: pid)
        }
        // Warm-subprocess reuse (Phase 1, plans/acp-session-efficiency.md): if a
        // warm process already exists (spawned by a prior `start()` call on this
        // backend), skip the expensive launch+initialize+authenticate and just
        // create a new session on it. This is how the multi-phase ingest
        // orchestrator achieves one subprocess across all phases.
        if warmProcess == nil {
            try await startProcess(profile: profile, onExit: onExit)
        }
        return try await createSession(profile: profile, systemPrompt: systemPrompt, onExit: onExit)
    }

    /// Launch + initialize + authenticate the agent subprocess and start the
    /// process-lifetime notification drain + stderr forwarding. Returns nothing
    /// — call `createSession()` to open an ACP session on the warm process.
    ///
    /// This is the process-lifecycle half of the split `start()` (Phase 1,
    /// `plans/acp-session-efficiency.md` §2.1). The session-lifecycle half is
    /// `createSession()`. The drain + fanout started here are process-lifetime
    /// (cancelled in `cancel()`, NOT in `closeSession()`), because the
    /// generation gate serializes turns so at most one session is actively
    /// prompting at a time.
    private func startProcess(
        profile: BackendProfile,
        onExit: @escaping @Sendable (Int) -> Void
    ) async throws {
        guard var spawn = Self.resolveSpawnConfig(from: profile) else {
            DebugLog.agent("ACPBackend.startProcess: FAIL noAgentConfigured")
            throw ACPBackendError.noAgentConfigured
        }

        // Fail-closed seatbelt gate FIRST (committee round 2): when a sandbox
        // is requested, the front-end is verified before anything else —
        // including bun canonicalization, which shells out to a login shell.
        // "Sandbox unavailable" must mean nothing ran at all, not merely that
        // no agent was exec'd. The verdict itself is the pure
        // `launchPolicyViolation` check so tests can pin the decision without
        // driving a launch.
        #if os(macOS)
        if let violation = Self.launchPolicyViolation(
            profile: profile,
            sandboxUsable: Self.sandboxExecutableIsUsable(at: SandboxProfile.sandboxExecutablePath)) {
            DebugLog.agent("ACPBackend.startProcess: sandbox front-end unusable — refusing to spawn (fail closed)")
            throw violation
        }
        #endif

        // #1257 Level 1: JS-adapter shapes (npx / npm exec|x / bunx, and bun x
        // launches) are canonicalized to run through the resolved absolute bun
        // as the package runner — moving the package cache off ~/.npm (the
        // first-chat EPERM). Scope note (committee round 2): this
        // canonicalizes the RUNNER and the cache; the adapter process itself
        // may still exec Node via its own shebang unless `--bun` is adopted
        // (follow-up). The shape gate runs first: non-adapter launches never
        // pay for the locate. An unresolvable bun — or adapter flags/spec
        // forms the rewrite cannot translate — keeps the configured command
        // (negative-cached per backend, logged here) — the npx path still
        // works.
        let configuredSpawn = spawn
        let configuredDescription = spawn.executablePath + " "
            + spawn.arguments.joined(separator: " ")
        var usedCanonicalBun = false
        var bunResolutionUsed: RuntimeCommandResolution?
        if Self.isJSAdapterLaunch(
            executablePath: spawn.executablePath,
            arguments: spawn.arguments) {
            if let resolution = await resolvedBunResolution(),
               let canonical = Self.canonicalizedSpawn(
                    spawn,
                    resolvedBunPath: resolution.executableURL.path) {
                DebugLog.agent(
                    "ACPBackend.startProcess: adapter canonicalized " +
                    "\(configuredDescription) → " +
                    "\(canonical.executablePath) \(canonical.arguments.joined(separator: " "))")
                spawn = canonical
                usedCanonicalBun = true
                bunResolutionUsed = resolution
            } else {
                DebugLog.agent(
                    "ACPBackend.startProcess: launching configured " +
                    "\(configuredDescription) unchanged (bun unresolved, or adapter " +
                    "runner flags not translatable)")
            }
        }
        // A start cancelled while waiting on the shared bun locate must not
        // continue toward process launch (committee round 2).
        try Task.checkCancellation()

        // Create the verbose debug logger (complete ACP wire trace) from the
        // profile's debugLogURL. Returns nil (no-op) when disabled or the
        // folder can't be created — the run proceeds regardless.
        self.debugLogger = DebugRunLogger(folderURL: profile.debugLogURL)

        let client = Client()
        // The permission delegate owns the always-ask/yolo policy. It is the
        // `ClientDelegate` that the agent's `session/request_permission` lands on.
        // #606: `permissionBudget` arms the auto-reject timer — nil (chat)
        // means no timer; non-nil (ingest/lint) auto-rejects after the budget.
        let permissionDelegate = ACPPermissionDelegate(policy: permissionPolicy, debugLogger: debugLogger, budget: permissionBudget)
        await client.setDelegate(permissionDelegate)

        DebugLog.agent("ACPBackend.startProcess: launching \(spawn.executablePath) \(spawn.arguments.joined(separator: " "))")
        // Build the environment so the agent can find wikictl + the wiki DB.
        // The typed `runContext` owns the protected run keys: its values
        // overwrite whatever provider hints supplied (WIKI_DB/WIKICTL/PATH are
        // conveniences, not capabilities; scratch + TMPDIR/TMPPREFIX come only
        // from the run context). WIKI_ROOT is intentionally NOT exported — the
        // mount is optional; wikictl is the primary read surface (#441).
        let env: [String: String]
        if let runContext = profile.runContext {
            env = runContext.environment(
                providerEnvironment: spawn.environment,
                baseEnvironment: ProcessInfo.processInfo.environment)
            DebugLog.agent("ACPBackend.startProcess: \(runContext.diagnosticDescription)")
        } else if let cli = profile.cli {
            env = Self.buildAgentEnv(
                from: cli,
                baseEnv: ProcessInfo.processInfo.environment,
                spawnEnvironment: spawn.environment)
        } else {
            env = ProcessInfo.processInfo.environment.merging(spawn.environment) { _, new in new }
        }

        // Capture the CLI profile's log callbacks so ACP stderr and notifications
        // flow into run.stderr.log / run.jsonl (same hooks the old CLI backend used
        // via onStdoutChunk/onStderrChunk). Without this the log files stay empty
        // and "Reveal Log" opens a blank file.
        let onStdoutChunk = profile.cli?.onStdoutChunk
        let onStderrChunk = profile.cli?.onStderrChunk

        // Seatbelt confinement (issue #1251 — the seam the deleted
        // `OperationCommand.applySandbox` used to own). When the launcher
        // resolved a sandbox, the spawn runs as
        // `sandbox-exec -p <profile> -D k=v ... -- <agent> <args...>`: writes
        // fenced to the wiki DB + scratch + `~/.claude` (+ the provider's
        // config home), the resolved `pdf2md` script exec/read-denied; reads,
        // network, and other exec stay open. Fail closed on macOS: the gate
        // at the top of this function already verified the front-end.
        //
        // Issue #1276 (review CRITICAL): the pinned-bun staleness fallback is
        // decided BEFORE the plan is built, and the plan wraps the FINAL
        // underlying spawn (`effectiveSpawn`). Applying the plan first and
        // falling back to the raw configured command afterwards would strip
        // `sandbox-exec` off the launch on exactly this TOCTOU path.
        var effectiveSpawn = spawn
        if usedCanonicalBun,
           let resolution = bunResolutionUsed,
           !Self.resolutionStillValid(resolution, probing: probeExecutable) {
            DebugLog.agent(
                "ACPBackend.startProcess: resolved bun changed before launch — " +
                "using configured \(configuredDescription) unchanged")
            effectiveSpawn = configuredSpawn
        }

        // §7 one-unit invariant at the TOOL-subprocess layer: the composed
        // child environment pins the adapter stacks' own inherit-full-
        // environment switch when a scoped lease is active, so the dedicated
        // credential keys survive the adapter's exec layer into the agent's
        // wikictl grandchildren. No lease → byte-unchanged environment.
        let escalatedEnvironment = AgentScopedRunToolEnvironment.resolvedEnvironment(
            current: env,
            scopedRun: profile.runContext?.scopedRun,
            executablePath: effectiveSpawn.executablePath,
            arguments: effectiveSpawn.arguments)

        // Issue #1279: the package-runner policy (home allowances + trusted
        // temp root) runs on the EFFECTIVE spawn — post-canonicalization, and
        // post-staleness-fallback — so a canonicalized npx launch receives
        // Bun policy while a declined or reverted one keeps npm policy. The
        // lease URL comes from the profile's typed launch data (never a
        // provider hint), and is present only for strict summarizer
        // snapshots that own one.
        let effectiveRunner = PackageRunnerKind.classify(
            executablePath: effectiveSpawn.executablePath,
            arguments: effectiveSpawn.arguments)

        var spawnExecutablePath = effectiveSpawn.executablePath
        var spawnArguments = effectiveSpawn.arguments
        var spawnEnvironment = escalatedEnvironment
        #if os(macOS)
        if let sandbox = profile.sandbox {
            let plan = Self.sandboxedSpawnPlan(
                invocation: sandbox,
                executablePath: effectiveSpawn.executablePath,
                arguments: effectiveSpawn.arguments,
                environment: escalatedEnvironment,
                scratchDirectory: profile.scratchDirectory,
                packageRunnerTempURL: profile.packageRunnerTempURL)
            spawnExecutablePath = plan.executablePath
            spawnArguments = plan.arguments
            spawnEnvironment = plan.environment
            DebugLog.agent(
                "sandbox: applied — confining agent writes; network + reads open; " +
                "runner=\(String(describing: effectiveRunner)) " +
                "temp=\(spawnEnvironment[Self.tmpRelocationKey] ?? "<unset>"); " +
                "defines=\(plan.defines.map { $0.0 })")
        }
        #else
        if profile.sandbox != nil {
            // Diagnostic-only Linux builds have no seatbelt; the gap is loud.
            DebugLog.agent("sandbox: unavailable on this platform — spawning UNSANDBOXED")
        }
        #endif

        // #733 + #737: capture stderr during the launch/initialize window.
        // The stderr stream is single-consumer (`AsyncStream` — two iterators
        // split elements), so we start ONE stderr task here that both buffers
        // (for launch-failure diagnostics) AND forwards (for the regular log
        // path). On success the buffer is simply discarded; on failure it
        // feeds `launchFailed`. This replaces the post-handshake `stderrTask`.
        let earlyStderrBuffer = EarlyStderrBuffer()
        let stderrTask = Task { [client, onStderrChunk, debugLogger, earlyStderrBuffer] in
            guard let stderrStream = await client.stderrLines() else { return }
            for await line in stderrStream {
                if Task.isCancelled { break }
                earlyStderrBuffer.append(line)
                DebugLog.agent("ACP stderr: \(line)")
                onStderrChunk?(line + "\n")
                debugLogger?.logStderr(line + "\n")
            }
        }

        // #1409: the denial query window starts at the launch attempt.
        let launchStart = Date()
        let initResponse: InitializeResponse
        do {
            try await client.launch(
                agentPath: spawnExecutablePath,
                arguments: spawnArguments,
                workingDirectory: effectiveSpawn.workingDirectory,
                environment: spawnEnvironment
            )

            DebugLog.agent("ACPBackend.startProcess: process launched, sending initialize")
            // Slice 3: initialize, then authenticate if the agent advertises
            // authMethods. The DECISION is a pure helper (`ACPAuthResolver.resolve`)
            // so it's unit-tested directly; here we just execute it. A key is never
            // logged.
            let resp = try await client.initialize(
                protocolVersion: 1,
                capabilities: capabilities,
                clientInfo: ClientInfo(name: "SelfDrivingWiki", title: "Self Driving Wiki", version: GeneratedVersion.appVersion)
            )
            // The early buffer is no longer needed — stderr is flowing to the
            // log callbacks. Discard any buffered lines.
            _ = earlyStderrBuffer.flush()
            initResponse = resp
        } catch {
            // The process either failed to start or died before the ACP
            // handshake completed. Drain the buffered stderr and surface an
            // actionable error (#733 + #737). The underlying launch error's
            // OS status (errno, domain, failing path) rides in `cause`
            // (#1409) — previously it reached only this DebugLog line and
            // the thrown error could be bare ("Failed to launch X.") when
            // the child produced no stderr.
            stderrTask.cancel()
            let stderr = earlyStderrBuffer.flush()
            let hint = Self.launchHint(for: spawn)
            // #1409: surface both the OS-level launch cause and matching
            // Seatbelt denials. The unified-log query is bounded and skipped
            // during cancellation.
            let cause = ACPToolFailureClassification.annotatedSpawnCause(
                error: error,
                stderr: stderr,
                executablePath: spawnExecutablePath,
                operation: "launch \(spawnExecutablePath)")
            var sandboxDenials: [String] = []
            if !Task.isCancelled {
                sandboxDenials = await recentSandboxDenials(
                    launchStart,
                    SandboxDenialReporter.sandboxDenialTokens(
                        executablePath: effectiveSpawn.executablePath,
                        arguments: effectiveSpawn.arguments))
                for denial in sandboxDenials {
                    DebugLog.agent("ACPBackend.startProcess: sandbox denial: \(denial)")
                }
            }
            DebugLog.agent("ACPBackend.startProcess: launch/initialize failed: \(cause)\nstderr: \(stderr ?? "<nil>")")
            throw ACPBackendError.launchFailed(
                executable: spawn.executablePath,
                stderr: stderr,
                cause: cause,
                hint: hint,
                sandboxDenials: sandboxDenials)
        }

        DebugLog.agent("ACPBackend.startProcess: initialize OK agent=\(initResponse.agentInfo?.name ?? "?") authMethods=\(initResponse.authMethods?.count ?? 0)")

        switch ACPAuthResolver.resolve(authMethods: initResponse.authMethods, apiKey: spawn.apiKey) {
        case .skip:
            // Agent needs no auth — proceed straight to newSession.
            DebugLog.agent("ACPBackend.startProcess: agent advertised no authMethods, skipping authenticate")
        case .authenticate(let methodId, let credentials):
            DebugLog.agent("ACPBackend.startProcess: authenticating method=\(methodId)")
            let authResponse = try await client.authenticate(
                authMethodId: methodId,
                credentials: credentials
            )
            guard authResponse.success else {
                throw ACPBackendError.authenticationFailed(authResponse.error)
            }
        case .missingCredentials:
            // The agent advertised authMethods but no API key is configured. Do NOT
            // hard-block: many agents (Hermes via ~/.hermes, Claude via OAuth)
            // authenticate themselves with their own credentials and don't need a
            // client-provided key. Skip client-side `authenticate` and proceed to
            // newSession; if the agent truly requires client creds, the prompt will
            // surface that error (clearer than blocking at start).
            DebugLog.agent("ACPBackend.startProcess: no API key configured — skipping client auth (agent may self-authenticate)")
        }

        // Process-lifetime notification drain (cause 6 fix,
        // `plans/acp-stall-recovery.md` §1b + Phase 1 warm-subprocess change).
        // Acquire `client.notifications` ONCE here and fan events into a
        // process-lifetime `NotificationFanout`. Each turn subscribes to the
        // fanout instead of re-acquiring the SDK stream (AsyncStream is
        // single-consumer — two concurrent iterators split elements, silently
        // dropping notifications). The drain is cancelled in `cancel()`, NOT in
        // `closeSession()` — safe because the generation gate serializes turns.
        let fanout = NotificationFanout()
        let drainTask = Task { [client, fanout, onStdoutChunk] in
            let notifications = await client.notifications
            for await notification in notifications {
                if Task.isCancelled { break }
                // Mirror raw JSON-RPC notification to run.jsonl for debugging.
                if let onStdoutChunk {
                    let line = "{\"method\":\"\(notification.method)\"}\n"
                    onStdoutChunk(line)
                }
                fanout.yield(notification)
            }
            fanout.finish()
        }
        DebugLog.agent("ACPBackend.startProcess: process-lifetime notification drain started")

        // stderr forwarding + buffering is handled by `stderrTask` above
        // (started before launch so it captures launch-failure stderr).

        // Check capabilities for session/close support (Phase 1). If the agent
        // doesn't advertise sessionCapabilities.close, closeSession() degrades
        // to a no-op — the session context is freed when the process terminates.
        // Phase 2: also capture resume / loadSession / list for crash recovery.
        let sessionCaps = initResponse.agentCapabilities.sessionCapabilities
        let canCloseSession = sessionCaps?.close != nil
        let canResume = sessionCaps?.resume != nil
        let canLoadSession = initResponse.agentCapabilities.loadSession == true
        let canListSessions = sessionCaps?.list != nil
        // Check session/fork support (Phase 3, plans/acp-session-efficiency.md §4).
        // If not supported, forkSession() returns nil and the caller falls back
        // to a fresh createSession() (no context inheritance, no correctness risk).
        let canForkSession = sessionCaps?.fork != nil

        warmProcess = WarmProcess(
            runContext: profile.runContext,
            client: client,
            permissionDelegate: permissionDelegate,
            initResponse: initResponse,
            notificationFanout: fanout,
            drainTask: drainTask,
            stderrTask: stderrTask,
            canCloseSession: canCloseSession,
            canResume: canResume,
            canLoadSession: canLoadSession,
            canListSessions: canListSessions,
            processIsAlive: true,
            canForkSession: canForkSession)

        // Wire onExit to the agent process termination. `Client.terminate()` is
        // the teardown; there's no direct terminationHandler on the SDK actor,
        // so we rely on `cancel`/`terminate` to fire onExit. (The launcher's
        // watchdog reconciles against this single completion channel.)
        // Note: with a warm subprocess, `createSession()` may rebind this per
        // session — the last binding wins.
        permissionDelegate.bindOnExit(onExit)

        DebugLog.agent("ACPBackend.startProcess: warm process ready canCloseSession=\(canCloseSession) canResume=\(canResume) canLoadSession=\(canLoadSession) canForkSession=\(canForkSession)")
    }

    /// Create a new ACP session on an already-started (warm) subprocess.
    /// Returns a new `SessionHandle` for the session. The subprocess must
    /// already be launched + initialized + authenticated (via `start()` or
    /// `startProcess()`).
    ///
    /// This is the session-lifecycle half of the split `start()` (Phase 1,
    /// `plans/acp-session-efficiency.md` §2.1). The process-lifecycle half is
    /// `startProcess()`. The orchestrator calls `createSession()` per phase
    /// and `closeSession()` at phase boundaries, keeping the subprocess alive
    /// across phases.
    func createSession(
        profile: BackendProfile,
        systemPrompt: String,
        onExit: @escaping @Sendable (Int) -> Void
    ) async throws -> SessionHandle {
        guard let warm = warmProcess else {
            // No warm process — caller forgot to call start()/startProcess() first.
            // This is a programming error, not a runtime condition.
            throw ACPBackendError.noAgentConfigured
        }
        try warm.requireMatchingRouting(profile.runContext)

        let client = warm.client
        let permissionDelegate = warm.permissionDelegate
        let fanout = warm.notificationFanout

        let workingDir = Self.requestedSessionCWD(for: profile)
            ?? FileManager.default.currentDirectoryPath
        // Deliver the system prompt via the spec-compliant on-disk mechanism
        // (issue #427). ACP's NewSessionRequest has no systemPrompt field — the
        // spec models system context as CLAUDE.md/AGENTS.md in the cwd. The File
        // Provider projection is the production default but is OPTIONAL for
        // unsigned dev builds; this makes delivery reliable regardless. Both
        // files match the projection (same `currentSystemPromptBody()` source).
        Self.deliverSystemPrompt(systemPrompt, to: workingDir)
        DebugLog.agent("ACPBackend.createSession: newSession cwd=\(workingDir)")
        let session = try await client.newSession(workingDirectory: workingDir)
        let sessionId = session.sessionId
        let modelsInfo = session.models
        let configOptions = session.configOptions
        let discoveredCount = modelsInfo?.availableModels.count ?? 0
        let currentModel = modelsInfo?.currentModelId ?? "(none)"
        DebugLog.agent("ACPBackend.createSession: discovered \(discoveredCount) model(s), current=\(currentModel)")
        // Capture the full session/new response (model, capabilities,
        // configOptions) in the debug folder for post-hoc analysis.
        debugLogger?.logSessionNew(session, sessionId: sessionId, workingDirectory: workingDir)
        // #566: capture the config options the agent advertised (e.g. a
        // `thought_level` select). nil when the agent advertises none — the UI
        // hides the Thinking dropdown in that case.
        if let configOptions, !configOptions.isEmpty {
            let ids = configOptions.map { $0.id.value }.joined(separator: ", ")
            DebugLog.agent("ACPBackend.createSession: agent advertised \(configOptions.count) config option(s): \(ids)")
        }

        // #329: if the user picked a model for this provider, apply it right
        // after newSession — BEFORE the first prompt — so the agent uses a
        // valid model instead of its (possibly broken) default. The selection
        // is threaded in via providerHints by the launcher. The DECISION is a
        // pure helper (`ACPModelSelectionResolver.resolve`) so it's unit-tested
        // without a subprocess; here we just execute it. A bad/stale selection
        // falls back to the agent default (no setModel) — never reproduces the
        // 404 the picker exists to prevent.
        //
        // per-stage-model-selection §4.4 (store-then-apply-with-refresh): the
        // store happens FIRST (the `ACPSession` is in the actor's `sessions`
        // map before `applyModelIfNeeded` is called) so the handle the caller
        // already has points at a real record; then `applyModelIfNeeded`
        // resolves against the FRESH `modelsInfo.currentModelId` from
        // `newSession` (an accurate baseline — the createSession path does NOT
        // have the stale-baseline bug), applies `setModel`, AND refreshes the
        // stored `modelsInfo.currentModelId` so downstream reads (the usage
        // tracker, `summary.json`, the per-stage debug artifact) report the
        // APPLIED model. The previous inline block duplicated this logic and
        // never refreshed the stored id (HIGH #1 root).

        let sessionID = UUID().uuidString
        sessions[sessionID] = ACPSession(
            client: client,
            sessionId: sessionId,
            permissionDelegate: permissionDelegate,
            modelsInfo: modelsInfo,
            configOptions: configOptions,
            notificationFanout: fanout,
            drainTask: nil,
            systemPrompt: systemPrompt,
            systemPromptInjected: false
        )

        // Phase 4: create a usage tracker for this session.
        usageStates[sessionID] = SessionUsageState()

        // Apply the (optional) selected stage model + refresh the stored
        // currentModelId on success + write the per-stage `session-setModel`
        // debug artifact. Non-fatal on setModel failure (logs + proceeds,
        // matching the previous inline catch at this site — the agent may
        // still work on its default model; a clearer error surfaces from the
        // prompt if not). On the createSession path, the baseline is the FRESH
        // `modelsInfo.currentModelId` straight from `newSession` above —
        // HIGH #2's stale-baselines bug does NOT exist here.
        await applyModelIfNeeded(
            session: SessionHandle(id: sessionID),
            selectedModelId: profile.providerHints[HintKey.acpSelectedModelId.rawValue],
            stage: nil,  // createSession is also used by chat/lint — no stage label
            baselineCurrentModelId: modelsInfo?.currentModelId,
            advertisedModelIds: modelsInfo?.availableModels.map(\.modelId) ?? [],
            configOptions: configOptions)
        try await applyExecutionAccessIfNeeded(
            session: SessionHandle(id: sessionID),
            access: profile.executionAccess,
            configOptions: configOptions)

        // Rebind onExit so the latest caller's callback fires on process exit.
        // With a warm subprocess, multiple sessions share one permission delegate;
        // the last binding wins (each phase's onExit is phase-tracking telemetry
        // that does NOT call finish() — the orchestrator owns finish()).
        permissionDelegate.bindOnExit(onExit)

        // Phase 2: track the ACP session ID for crash recovery + save the
        // onExit callback so resume() can re-bind it on a new subprocess.
        resumableSessionId = sessionId
        savedOnExit = onExit

        DebugLog.agent("ACPBackend.createSession: session \(sessionId.value) (handle \(sessionID)) ready")
        return SessionHandle(id: sessionID)
    }

    /// Apply `selectedModelId` to an already-created session (the
    /// `createSession` path AND the executor fork path), using
    /// `baselineCurrentModelId` as the resolver's "current" baseline. On a
    /// successful `setModel` it REFRESHES the session's stored
    /// `modelsInfo.currentModelId` to the applied id + writes the NEW
    /// `debug/session-setModel-*.json` artifact recording stage + decision +
    /// baseline + APPLIED id.
    ///
    /// per-stage-model-selection §4.5 (HIGH #2 + MEDIUM): the
    /// `baselineCurrentModelId` is LOAD-BEARING — never feed the stale stored
    /// `modelsInfo.currentModelId` into it on the fork path. The
    /// `ACPModelSelectionResolver` "already current → no-op" guard
    /// (`AgentProviderModelCache.swift:90-92`) is only correct when the
    /// baseline is accurate. On the createSession path the baseline is the
    /// FRESH `modelsInfo` from `newSession`; on the fork path it's the
    /// planner's RESOLVED stage model (NOT the inherited stale id). The
    /// refresh + debug artifact on success close HIGH #1 (the
    /// `modelsInfo.currentModelId` + the debug trace + the usage tracker all
    /// lied about the APPLIED model).
    ///
    /// Non-fatal on `setModel` failure (logs + proceeds, matching the previous
    /// inline catch at this site — the agent may still work on its default
    /// model; a clearer error surfaces from the prompt if not. Mirrors
    /// `ACPBackend.createSession`'s pre-refactor catch block).
    ///
    /// #834: this method tries the config-option model-selection path FIRST
    /// (via `ACPModelSelectionResolver.resolveConfigOptionModel`), for agents
    /// that advertise model selection as a `"model"` config option
    /// (`session/set_config_option`) rather than via `ModelsInfo.availableModels`
    /// (e.g. claude-acp). When `configOptions` carries a `"model"` select, the
    /// selection is validated against its advertised `options` and applied via
    /// `session/set_config_option`; otherwise it returns `nil` and this method
    /// falls through to the unchanged `setModel` path. The two paths are
    /// mutually exclusive per-agent; the config-option path takes precedence.
    func applyModelIfNeeded(
        session sessionHandle: SessionHandle,
        selectedModelId: String?,
        stage: ACPIngestStage?,
        baselineCurrentModelId: String?,
        advertisedModelIds: [String],
        configOptions: [SessionConfigOption]?
    ) async {
        // #834: claude-acp and other config-option agents advertise model
        // selection via a "model" SessionConfigOption
        // (session/set_config_option), NOT via ModelsInfo.availableModels. Try
        // that path FIRST: if the agent advertises a "model" select, resolve
        // against its own options and apply via setConfigOption. Returns nil
        // when there's no "model" option → fall through to the unchanged setModel
        // path below (agents that advertise availableModels, e.g. GLM, keep
        // working exactly as before).
        let stageLabel = stage?.label ?? "session"
        if let configOptions,
           let coDecision = ACPModelSelectionResolver.resolveConfigOptionModel(
               selectedModelId: selectedModelId, configOptions: configOptions) {
            switch coDecision {
            case .useAgentDefault:
                if let session = sessions[sessionHandle.id] {
                    debugLogger?.logSessionSetModel(
                        sessionId: session.sessionId,
                        stage: stageLabel,
                        decision: "useAgentDefault(configOption)",
                        baselineCurrentModelId: baselineCurrentModelId,
                        appliedModelId: nil,
                        setModelError: nil)
                }
                DebugLog.agent("ACPBackend.applyModelIfNeeded: \(stageLabel) keeping agent default (configOption selected=\(selectedModelId ?? "nil") baseline=\(baselineCurrentModelId ?? "nil"))")
                return
            case .applyViaModelConfigOption(let value):
                DebugLog.agent("ACPBackend.applyModelIfNeeded: \(stageLabel) setConfigOption model=\(value) (baseline=\(baselineCurrentModelId ?? "nil"))")
                guard var session = sessions[sessionHandle.id] else {
                    DebugLog.agent("ACPBackend.applyModelIfNeeded: no session for handle \(sessionHandle.id) — setConfigOption model skipped")
                    debugLogger?.logSessionSetModel(
                        sessionId: SessionId("(unknown)"),
                        stage: stageLabel,
                        decision: "applyConfigOption(\(value))",
                        baselineCurrentModelId: baselineCurrentModelId,
                        appliedModelId: nil,
                        setModelError: "no session for handle \(sessionHandle.id)")
                    return
                }
                do {
                    _ = try await session.client.setConfigOption(
                        sessionId: session.sessionId,
                        configId: SessionConfigId("model"),
                        value: SessionConfigValueId(value))
                    // Optimistically patch the stored config option's currentValue
                    // so downstream reads (the usage tracker, the toolbar) reflect
                    // the applied model — mirrors the setModel path's refresh of
                    // modelsInfo.currentModelId + the public setConfigOption's local
                    // flip.
                    session.configOptions = patchConfigOption(
                        in: session.configOptions ?? [],
                        configId: "model",
                        newValue: value)
                    sessions[sessionHandle.id] = session
                    debugLogger?.logSessionSetModel(
                        sessionId: session.sessionId,
                        stage: stageLabel,
                        decision: "applyConfigOption(\(value))",
                        baselineCurrentModelId: baselineCurrentModelId,
                        appliedModelId: value,
                        setModelError: nil)
                    DebugLog.agent("ACPBackend.applyModelIfNeeded: \(stageLabel) setConfigOption model OK applied=\(value) baseline=\(baselineCurrentModelId ?? "nil"))")
                } catch {
                    // Non-fatal (mirrors the setModel error path): the agent's
                    // default may still work; a clearer error surfaces from the
                    // prompt if not. Still write the debug artifact.
                    DebugLog.agent("ACPBackend.applyModelIfNeeded: \(stageLabel) setConfigOption model=\(value) failed: \(error.localizedDescription)")
                    debugLogger?.logSessionSetModel(
                        sessionId: session.sessionId,
                        stage: stageLabel,
                        decision: "applyConfigOption(\(value))",
                        baselineCurrentModelId: baselineCurrentModelId,
                        appliedModelId: nil,
                        setModelError: error.localizedDescription)
                }
                return
            case .apply:
                // Won't happen from resolveConfigOptionModel (it only returns
                // .useAgentDefault / .applyViaModelConfigOption / nil). Exhaustive;
                // fall through to the setModel path below.
                break
            }
        }
        // Resolve: validate + decide whether to call setModel at all.
        let decision = ACPModelSelectionResolver.resolve(
            selectedModelId: selectedModelId,
            currentModelId: baselineCurrentModelId,
            advertisedModelIds: advertisedModelIds)
        switch decision {
        case .apply(let appliedId):
            DebugLog.agent("ACPBackend.applyModelIfNeeded: \(stageLabel) setModel \(appliedId) (baseline=\(baselineCurrentModelId ?? "nil"))")
            // Apply the model. The return (a `SetModelResponse`) carries no
            // load-bearing data — what matters is no error was thrown.
            guard var session = sessions[sessionHandle.id] else {
                DebugLog.agent("ACPBackend.applyModelIfNeeded: no session for handle \(sessionHandle.id) — setModel skipped")
                debugLogger?.logSessionSetModel(
                    sessionId: SessionId("(unknown)"),
                    stage: stageLabel,
                    decision: "apply(\(appliedId))",
                    baselineCurrentModelId: baselineCurrentModelId,
                    appliedModelId: nil,
                    setModelError: "no session for handle \(sessionHandle.id)")
                return
            }
            do {
                _ = try await session.client.setModel(sessionId: session.sessionId, modelId: appliedId)
                // HIGH #1 fix: refresh the stored `modelsInfo.currentModelId`
                // to the APPLIED id so downstream reads (`sessionUsage(for:)`,
                // `summary.json`, the per-stage debug artifact) report the
                // actually-applied model. `ModelsInfo` is a `public struct`
                // value type in `ACPModel`, so reassigning a fresh copy is
                // value-type-safe (no cross-session bleed): each
                // `sessions[id]` record owns its own copy.
                if let oldInfo = session.modelsInfo {
                    session.modelsInfo = ModelsInfo(
                        currentModelId: appliedId,
                        availableModels: oldInfo.availableModels)
                    sessions[sessionHandle.id] = session
                }
                // Write the per-stage post-setModel debug artifact (§9 AC.9
                // assertion target). Mirrors `logSessionNew`'s per-session
                // counter shape so forked executors never overwrite each
                // other's traces.
                debugLogger?.logSessionSetModel(
                    sessionId: session.sessionId,
                    stage: stageLabel,
                    decision: "apply(\(appliedId))",
                    baselineCurrentModelId: baselineCurrentModelId,
                    appliedModelId: appliedId,
                    setModelError: nil)
                DebugLog.agent("ACPBackend.applyModelIfNeeded: \(stageLabel) setModel OK applied=\(appliedId) baseline=\(baselineCurrentModelId ?? "nil")")
            } catch {
                // Non-fatal: the agent's default may still work, and a
                // clearer error will surface from the prompt if not. Still
                // write the debug artifact so the failure is visible.
                DebugLog.agent("ACPBackend.applyModelIfNeeded: \(stageLabel) setModel \(appliedId) failed: \(error.localizedDescription)")
                debugLogger?.logSessionSetModel(
                    sessionId: session.sessionId,
                    stage: stageLabel,
                    decision: "apply(\(appliedId))",
                    baselineCurrentModelId: baselineCurrentModelId,
                    appliedModelId: nil,
                    setModelError: error.localizedDescription)
            }
        case .useAgentDefault:
            // No setModel round-trip — keep the inherited/default model.
            // Still write the debug artifact so a forked executor appears in
            // the per-stage trace (it would have NO `session-new*.json` at
            // all per `forkSession` — §9 / HIGH #1). `appliedModelId` is nil
            // here; the artifact consumer distinguishes "applied=..." (the
            // setModel was sent) from the no-op path by `decision`.
            if let session = sessions[sessionHandle.id] {
                debugLogger?.logSessionSetModel(
                    sessionId: session.sessionId,
                    stage: stageLabel,
                    decision: "useAgentDefault",
                    baselineCurrentModelId: baselineCurrentModelId,
                    appliedModelId: nil,
                    setModelError: nil)
            }
            DebugLog.agent("ACPBackend.applyModelIfNeeded: \(stageLabel) keeping agent default (selected=\(selectedModelId ?? "nil") decision=\(decision) baseline=\(baselineCurrentModelId ?? "nil"))")
        case .applyViaModelConfigOption:
            // Unreachable from `resolve(...)` (it only returns .useAgentDefault /
            // .apply); the config-option path above handles .applyViaModelConfigOption
            // and returns. Present only for switch exhaustiveness — defensive no-op.
            DebugLog.agent("ACPBackend.applyModelIfNeeded: \(stageLabel) unexpected .applyViaModelConfigOption in setModel path — no-op")
            if let session = sessions[sessionHandle.id] {
                debugLogger?.logSessionSetModel(
                    sessionId: session.sessionId,
                    stage: stageLabel,
                    decision: "useAgentDefault(unexpectedConfigOption)",
                    baselineCurrentModelId: baselineCurrentModelId,
                    appliedModelId: nil,
                    setModelError: nil)
            }
        }
    }

    /// Round-5 confirm-or-fall-back: whether a RESUMED session can be trusted
    /// to run on the chat's pinned model after `applyModelIfNeeded`. Pure —
    /// no actor state, no subprocess — so the decision table is unit-tested
    /// directly (`ACPResumeModelConfirmationTests`).
    ///
    /// - `requestedModelId` nil or empty → confirmed: agent-default IS the
    ///   chat's selection (mirrors the resolvers' no-selection posture),
    ///   nothing to verify.
    /// - Otherwise confirmed only when an apply OUTCOME records the requested
    ///   id: the `setModel` path refreshes `modelsInfo.currentModelId` to the
    ///   applied id (#834 HIGH-#1), and the #834 config-option path patches
    ///   the `"model"` select's `currentValue` instead. An agent reporting
    ///   neither signal performed NO mutation (no advertised seam, or
    ///   `.useAgentDefault`) — trusting it would resurrect the stale-model
    ///   bug on model-only switches, which now keep the resume id.
    /// - Picker effort variants (`gpt-5.6-luna[high]`) are compared per the
    ///   RESOLVER PATH that produced each outcome record: the `setModel`
    ///   resolver is exact-only (it requires exact advertised membership, so
    ///   an effort variant it cannot apply reports the old base and must NOT
    ///   confirm), while the config-option resolver prefers the exact
    ///   advertised value and falls back to the base — so only the patched
    ///   config-option value may match the requested id's base form. The base
    ///   form is computed by the resolver's own `baseModelId(fromEffortVariant:)`
    ///   so the rule cannot drift.
    static func resumedSessionModelConfirmed(
        requestedModelId: String?,
        currentModelId: String?,
        appliedConfigOptionValue: String?
    ) -> Bool {
        guard let requestedModelId, !requestedModelId.isEmpty else { return true }
        let requestedBaseId = ACPModelSelectionResolver.baseModelId(
            fromEffortVariant: requestedModelId)
        // A nil outcome records nothing, even when the requested id has no
        // base form (baseModelId returns nil — a nil==nil comparison here
        // would confirm an agent that reported no state at all).
        // `currentModelId` is the setModel path's outcome record and that
        // resolver is EXACT-ONLY: effort-variant normalization applies only
        // to the config-option path's patched value.
        let setModelOutcomeRecordsRequested: Bool
        if let currentModelId {
            setModelOutcomeRecordsRequested = currentModelId == requestedModelId
        } else {
            setModelOutcomeRecordsRequested = false
        }
        let configOptionOutcomeRecordsRequested: Bool
        if let appliedConfigOptionValue {
            configOptionOutcomeRecordsRequested =
                appliedConfigOptionValue == requestedModelId
                || appliedConfigOptionValue == requestedBaseId
        } else {
            configOptionOutcomeRecordsRequested = false
        }
        return setModelOutcomeRecordsRequested
            || configOptionOutcomeRecordsRequested
    }

    /// The `"model"` config select's `currentValue` — the config-option
    /// apply path's outcome record (its `setModel`-path equivalent is
    /// `modelsInfo.currentModelId`, which this option-bearing agents may not
    /// advertise). Pure; mirrors `resolveConfigOptionModel`'s id-OR-category
    /// match. nil when the agent advertises no `"model"` select.
    static func modelConfigOptionCurrentValue(
        in configOptions: [SessionConfigOption]
    ) -> String? {
        guard let option = configOptions.first(where: {
            $0.id.value == "model" || $0.category == "model"
        }), case .select(let select) = option.kind else {
            return nil
        }
        return select.currentValue.value
    }

    public func send(_ turn: TurnInput, into handle: SessionHandle) async -> AsyncStream<AgentEvent> {
        guard var session = sessions[handle.id] else {
            // Session gone (cancelled/finished) — return an empty, finished stream.
            DebugLog.agent("ACPBackend.send: no session for handle \(handle.id) — empty stream")
            return AsyncStream { $0.finish() }
        }
        // Inject the system prompt into the first turn's user text — agent-agnostic
        // delivery (issue #427). The file writes (CLAUDE.md/AGENTS.md in cwd) are
        // the complementary path for agents that read them (Claude Code); this
        // injection guarantees delivery for agents that don't (OpenCode, Hermes,
        // Pi). ACP sessions carry context across turns, so one injection suffices.
        var promptText = turn.userText
        if !session.systemPromptInjected && !session.systemPrompt.isEmpty {
            promptText = Self.injectSystemPrompt(session.systemPrompt, into: turn.userText)
            session.systemPromptInjected = true
            sessions[handle.id] = session
            DebugLog.agent("ACPBackend.send: injected system prompt (\(session.systemPrompt.count) chars) into first turn")
        }
        DebugLog.agent("ACPBackend.send: turn=\"\(turn.userText.prefix(80))\" handle=\(handle.id)")

        let client = session.client
        let sessionId = session.sessionId
        let permissionDelegate = session.permissionDelegate
        let translator = ACPEventTranslator()
        let fanout = session.notificationFanout
        let ceilingTimeout = turnCeilingTimeout
        // #1364: idle-stall bound, captured like ceilingTimeout above so the
        // off-actor watchdog Task closure is a pure capture (nil = disabled —
        // interactive chat).
        let idleStallLimit = idleStallTimeout
        let pollInterval = watchdogPollInterval
        // #615: drain-end grace timeout (captured here so the @Sendable
        // continuation closure below is a pure capture, same actor-isolated-
        // read-before-closure shape as ceilingTimeout/pollInterval above).
        let graceTimeout = drainGraceTimeout
        // Phase 4: per-session usage tracker. Captured by reference into the
        // drain task (UsageUpdate) and prompt task (Usage). Same
        // @unchecked Sendable pattern as TurnCompletionFlag / ProcessHealthFlag.
        let usageState = usageStates[handle.id]
        // Debug: assign this turn's 1-based index and capture the logger for
        // off-actor use in the drain/prompt tasks. nil when debug logging is
        // disabled — all logger calls are no-ops via optional chaining.
        let debugLogger = self.debugLogger
        let debugTurn = debugLogger?.nextTurn()
        debugLogger?.logPromptRequest(text: promptText, sessionId: sessionId, turn: debugTurn ?? 0)

        // `.unbounded` buffering — the @MainActor consumer drains promptly and
        // no events may be dropped (same invariant as the CLI backend).
        return AsyncStream<AgentEvent>(bufferingPolicy: .unbounded) { continuation in
            // Shared flag: once either the prompt task or the watchdog resolves
            // the turn, the other short-circuits (yield/finish to an already-
            // finished continuation are safe no-ops, but this avoids redundant
            // cancelSession calls and confusing duplicate log lines).
            let completionFlag = TurnCompletionFlag()
            // Phase 2: liveness flag — set when sendPrompt throws or the process
            // is detected as dead via `kill(pid, 0)`. Read by the actor after
            // the turn stream finishes to update `warmProcess.processIsAlive`.
            let processHealth = ProcessHealthFlag()
            let turnStartedAt = fanout.activityTimestamp

            // --- Watchdog task ---
            // Polls every `pollInterval`; if the prompt hasn't completed AND
            // the total duration exceeds `ceilingTimeout`, fail the turn:
            // cancelSession best-effort, synthesize turn-end events, finish the
            // continuation. The idle/stall path is DISABLED for interactive
            // chat (`idleStallLimit == nil` — long silent reasoning is
            // legitimate when a user is attending); the queued lanes enable it
            // (#1364): no notification for `idleStallLimit` means the phase
            // process is dead or wedged. Process death is also detected
            // separately by `sendPrompt` throwing.
            let watchdogTask = Task { [client, sessionId, permissionDelegate, completionFlag, processHealth, fanout] in
                while !Task.isCancelled {
                    // Task.sleep only throws CancellationError — expected, not actionable.
                    // swiftlint:disable:next silent_try_optional
                    try? await Task.sleep(for: .seconds(pollInterval))
                    if Task.isCancelled { return }
                    // Phase 2: if the prompt task already detected process death
                    // (sendPrompt threw), short-circuit — no need to evaluate
                    // liveness or send cancelSession to a dead process.
                    if processHealth.died {
                        return
                    }
                    // Read the fanout's activity timestamp per poll (NSLock-
                    // guarded on the @unchecked Sendable fanout — safe from
                    // this off-actor task; the drain/readability paths use the
                    // same lock).
                    let decision = TurnLivenessPolicy.evaluate(
                        now: Date(),
                        promptDone: completionFlag.isDone,
                        turnStartedAt: turnStartedAt,
                        ceilingTimeout: ceilingTimeout,
                        idleTimeout: idleStallLimit,
                        lastActivityAt: fanout.activityTimestamp
                    )
                    switch decision {
                    case .healthy:
                        continue
                    case .ceilingExceeded(let total):
                        DebugLog.agent("ACPBackend: TURN CEILING exceeded (\(Int(total))s), recovering")
                        // Persist the still-live continuation before cancellation
                        // drains it. A subsequent queue retry reads this artifact.
                        let now = Date()
                        debugLogger?.logCeilingKillContext(
                            permissionDelegate.ceilingKillContext(
                                occurredAt: now,
                                totalSeconds: total))
                        completionFlag.markDone()
                        for event in Self.turnEndEvents(error: ACPBackendError.turnCeilingExceeded(totalSeconds: total)) {
                            continuation.yield(event)
                        }
                        continuation.finish()
                        await DebugLog.trying("cancelSession (turn ceiling exceeded)", operation: { try await client.cancelSession(sessionId: sessionId) })
                        return
                    case .idleStallExceeded(let idle):
                        // #1364: mirror of the ceiling-exceeded recovery for the
                        // queued-lane idle bound — the phase process is alive but
                        // silent (or wedged), so cancel and surface an honest
                        // `.stalled` failure reason.
                        DebugLog.agent("ACPBackend: TURN IDLE-STALL exceeded (\(Int(idle))s idle), recovering")
                        completionFlag.markDone()
                        for event in Self.turnEndEvents(error: ACPBackendError.turnIdleStalled(idleSeconds: idle)) {
                            continuation.yield(event)
                        }
                        continuation.finish()
                        await DebugLog.trying("cancelSession (turn idle-stall exceeded)", operation: { try await client.cancelSession(sessionId: sessionId) })
                        return
                    }
                }
            }

            // --- Prompt task ---
            // Runs concurrently with the watchdog. `sendPrompt` BLOCKS until the
            // whole turn completes (returns SessionPromptResponse with
            // stopReason), while notifications stream in via the fanout
            // subscription. The prompt task and watchdog are both cancelled on
            // consumer termination.
            let liveUsageCB = self.liveUsageCallback  // capture once (actor-isolated read)
            // #615: holder for the drain-end grace timer. Declared here (in
            // the continuation closure scope) so BOTH the drain task (sets it
            // when arming `TurnRecoveryGrace`) and `continuation.onTermination`
            // (cancels it on stopAgent) can see it. Mirrors #614's
            // `Pending(timer:)` storage-on-shared-state shape.
            let recoveryRef = RecoveryTimerRef()
            let promptTask = Task { [client, sessionId, fanout, completionFlag, processHealth, promptText, usageState, handle, debugLogger, debugTurn, graceTimeout, recoveryRef] in
                // Subscribe to the session-lifetime fanout (NOT the SDK's
                // `client.notifications` — that's single-consumer; re-acquiring
                // it per turn was cause 6). Turns are serialized by the
                // generation gate, so at most one subscriber is active.
                let updates = fanout.subscribe()
                let drainTask = Task {
                    for await notification in updates {
                        if Task.isCancelled { return }
                        // Debug: write the full notification to turn-N-updates.jsonl.
                        if let debugTurn {
                            debugLogger?.logUpdate(notification, turn: debugTurn)
                        }
                        guard notification.method == "session/update" else { continue }
                        guard let params = notification.params else { continue }
                        let result = ACPBackend.translateNotification(params: params, sessionId: sessionId, translator: translator)
                        DebugLog.agent("ACPBackend: session/update → \(result.events.count) AgentEvent(s)")
                        for event in result.events {
                            continuation.yield(event)
                        }
                        // Phase 4: capture usage_update (context window + cost).
                        // Consumed internally — not surfaced as an AgentEvent.
                        if let usageUpdate = result.usageUpdate {
                            usageState?.captureUsageUpdate(
                                used: usageUpdate.used,
                                size: usageUpdate.size,
                                cost: usageUpdate.cost?.amount,
                                currency: usageUpdate.cost?.currency)
                            // #544 live progress: forward the post-capture
                            // snapshot to the launcher's live-usage callback
                            // so the Activity window updates during the run.
                            // `snapshot()` carries the cumulative token totals +
                            // latest context window + cost; the model id is
                            // attached separately by `buildLiveUsage` (an actor
                            // hop reads the session's currentModelId). The
                            // final cross-phase total arrives via `.usage` at end.
                            if let cb = liveUsageCB {
                                if let snapshot = usageState?.snapshot() {
                                    cb(handle, snapshot)
                                }
                            }
                        }
                        // #566: write the refreshed config options back to the
                        // session record so the `thought_level` current value
                        // the toolbar displays tracks `config_option_update`s.
                        // The drain runs off-actor; hop back to update `sessions`.
                        if let configOptions = result.configOptions {
                            await updateConfigOptions(for: handle, options: configOptions)
                        }
                    }
                    // ── #615: drain loop exited. Distinguish WHY ────────────
                    // (reviewer CRITICAL subtlety — see
                    // `plans/615-turn-completion-hang.md` §3):
                    // - CANCELLED (`Task.isCancelled == true`): the NORMAL path.
                    //   `sendPrompt` returned → success/catch ran `markDone()` →
                    //   the `defer { drainTask.cancel() }` below fired and broke
                    //   the `for await` via cancellation. Notifications were
                    //   still flowing fine when the loop exited — DO NOT arm the
                    //   grace timer (arming here would kill every >3s turn with
                    //   a spurious `.processDiedBeforeResult`).
                    // - FANOUT FINISHED (`Task.isCancelled == false`): the
                    //   process-lifetime drain called `fanout.finish()` because
                    //   `client.notifications` ended (transport closed / process
                    //   died) AFTER streaming a complete response. `sendPrompt`
                    //   is still suspended → the #615 hang. Arm the grace timer
                    //   ONLY here.
                    if Task.isCancelled { return }
                    let recovery = TurnRecoveryGrace(
                        completionFlag: completionFlag,
                        continuation: continuation,
                        processHealth: processHealth,
                        drainGraceTimeout: graceTimeout,
                        debugLogger: debugLogger,
                        debugTurn: debugTurn)
                    let timerTask = Task { await recovery.arm() }
                    recoveryRef.set(timerTask)
                    await timerTask.value
                    // Mirror the watchdog ceiling path (`ACPBackend.swift`'s
                    // `try? await client.cancelSession(...)` in the ceiling
                    // branch): send cancelSession so the SDK unblocks the
                    // suspended `sendPrompt`. Without this, the catch path
                    // never runs (`sendPrompt` never returns), promptTask
                    // leaks holding strong refs (`client`, `sessionId`,
                    // `fanout`, …). If `cancelSession` unblocks `sendPrompt`
                    // (even on a dead transport), the catch path's `guard
                    // !completionFlag.isDone` no-ops (recovery already marked
                    // done) and `promptTask` exits cleanly. Documented
                    // carve-out from the repo write rules (cooperative
                    // lifecycle event, not a hidden failure — mirrors the
                    // existing `try?` call sites at the watchdog ceiling and
                    // `onTermination`).
                    await DebugLog.trying("cancelSession (sendPrompt cancelled)", operation: { try await client.cancelSession(sessionId: sessionId) })
                }
                defer {
                    drainTask.cancel()
                    recoveryRef.cancel()   // belt-and-suspenders teardown of the grace timer
                }

                do {
                    DebugLog.agent("ACPBackend: sending session/prompt (\(promptText.count) chars)")
                    let response = try await client.sendPrompt(
                        sessionId: sessionId,
                        content: [.text(TextContent(text: promptText))]
                    )
                    // Phase 4: capture per-turn final usage (token totals from
                    // SessionPromptResponse.usage). Previously discarded — now
                    // accumulated for budget tracking (#528).
                    if let turnUsage = response.usage {
                        usageState?.captureTurnUsage(
                            inputTokens: turnUsage.inputTokens,
                            outputTokens: turnUsage.outputTokens,
                            totalTokens: turnUsage.totalTokens,
                            cachedReadTokens: turnUsage.cachedReadTokens,
                            thoughtTokens: turnUsage.thoughtTokens)
                    }
                    // If the watchdog already resolved the turn (e.g. it fired
                    // just as sendPrompt returned), skip — continuation is done.
                    guard !completionFlag.isDone else { return }
                    completionFlag.markDone()
                    recoveryRef.cancel()   // ★ #615: cancel the grace timer at the win site (DEFAULT, non-optional)
                    DebugLog.agent("ACPBackend: prompt completed stopReason=\(response.stopReason.rawValue)")
                    if let debugTurn {
                        debugLogger?.logPromptResponse(response, turn: debugTurn)
                    }
                    for event in Self.turnEndEvents(error: nil) {
                        continuation.yield(event)
                    }
                } catch {
                    // If the watchdog already resolved the turn, the error here
                    // is just the fallout from cancelSession — skip it.
                    guard !completionFlag.isDone else { return }
                    completionFlag.markDone()
                    recoveryRef.cancel()   // ★ #615: cancel the grace timer at the win site (DEFAULT, non-optional)
                    // Phase 2: a sendPrompt error often means the subprocess
                    // died (issue #338 — pipe broken / transport closed). Mark
                    // the process health flag so the watchdog short-circuits,
                    // and surface a .processDied error so the caller knows to
                    // attempt resume().
                    processHealth.markDied()
                    // #1364: terminal-transition log for a NATURAL death — this
                    // catch is the only place the backend observes a subprocess
                    // that died on its own (broken pipe / closed transport; the
                    // SDK's Process.terminationHandler is internal and surfaces
                    // no exit status to us). The pid + the transport error is
                    // the death evidence; the launcher's phase-tracked onExit
                    // log correlates the phase by time. No exit status exists
                    // on this path — that is exactly why `finish(status: -1)`
                    // synthesizes one and the validator names it honestly.
                    let deadPid = await client.processIdentifier()
                    DebugLog.agent("ACPBackend: process exit detected pid=\(deadPid.map(String.init) ?? "unknown") reason=sendPrompt error: \(error.localizedDescription)")
                    DebugLog.agent("ACPBackend: prompt failed: \(error.localizedDescription)")
                    if let debugTurn {
                        debugLogger?.logPromptError(error, turn: debugTurn)
                    }
                    // #727: check whether this is a quota-exhaustion error
                    // before yielding the generic turn-failed event. If the
                    // detector returns a signal, map it to
                    // `.quotaExhausted` so the launcher's fallback loop can
                    // mark the provider dead and retry on the next one.
                    let mappedError: Error
                    if let signal = ProviderQuotaDetector.detect(
                        providerId: providerId ?? ProviderID(rawValue: "unknown"),
                        error: error
                    ) {
                        mappedError = ACPBackendError.quotaExhausted(
                            provider: signal.providerId,
                            resetTime: signal.resetTime
                        )
                    } else {
                        mappedError = error
                    }
                    for event in Self.turnEndEvents(error: mappedError) {
                        continuation.yield(event)
                    }
                }
                continuation.finish()
            }

            // Cancellation bridge: if the consumer cancels the for-await loop
            // (stopAgent), cancel both tasks and send session/cancel.
            continuation.onTermination = { @Sendable reason in
                if case .cancelled = reason {
                    promptTask.cancel()
                    watchdogTask.cancel()
                    recoveryRef.cancel()   // ★ #615: tear down the grace timer on stopAgent
                    Task { [client, sessionId] in
                        await DebugLog.trying("cancelSession (stopAgent)", operation: { try await client.cancelSession(sessionId: sessionId) })
                    }
                }
                // .finished: natural turn end, nothing to do.
            }
        }
    }

    /// Phase 2: Resume a session after subprocess death (issue #338). The
    /// caller passes the ACP `SessionId.value` (a String, NOT our internal
    /// `SessionHandle` UUID). Implementation:
    ///
    /// 1. If the warm process is still alive and has this session, return nil
    ///    (no resume needed — the session is still active).
    /// 2. Spawn a new subprocess via `startProcess()` (the old one died).
    /// 3. If the agent supports `sessionCapabilities.resume`: call
    ///    `client.resumeSession(sessionId:cwd:)` — restores the session without
    ///    history replay (fastest).
    /// 4. If resume is not supported but `loadSession` is: call
    ///    `client.loadSession(sessionId:cwd:)` — replays history (slower but
    ///    preserves context).
    /// 5. If neither is supported: return nil — the caller falls back to
    ///    `start()` (fresh session, no context, logged as context lost).
    ///
    /// On success, a new `ACPSession` record is created for the resumed
    /// session (same ACP `SessionId`, new `SessionHandle`).
    public func resume(sessionID: String, profile: BackendProfile) async throws -> SessionHandle? {
        DebugLog.agent("ACPBackend.resume: sessionID=\(sessionID)")

        // 1. If the warm process is alive and has this session, no resume needed.
        if let warm = warmProcess, warm.processIsAlive {
            // Check if this session is still active on the live process.
            // If the process is alive and we have a session record, the session
            // is still usable — no resume.
            if sessions.values.contains(where: { $0.sessionId.value == sessionID }) {
                try warm.requireMatchingRouting(profile.runContext)
                DebugLog.agent("ACPBackend.resume: process alive + session active — no resume needed")
                return nil
            }
        }

        // 2. Mark the old warm process as dead (if not already) and clean it up.
        // The old process's drain/fanout are dead; we need a fresh subprocess.
        if let oldWarm = warmProcess {
            DebugLog.agent("ACPBackend.resume: tearing down dead warm process")
            oldWarm.drainTask.cancel()
            oldWarm.stderrTask?.cancel()
            oldWarm.notificationFanout.finish()
            // Best-effort: try to terminate the old client (may already be dead).
            await oldWarm.client.terminate()
            warmProcess = nil
        }

        // 3. Spawn a new subprocess. startProcess() re-initializes +
        //    re-authenticates. Re-bind the saved onExit callback if we have one.
        let onExit: @Sendable (Int) -> Void = savedOnExit ?? { _ in }
        try await startProcess(profile: profile, onExit: onExit)

        guard let newWarm = warmProcess else {
            DebugLog.agent("ACPBackend.resume: startProcess failed to create warm process")
            return nil
        }

        let client = newWarm.client
        let cwd = Self.requestedSessionCWD(for: profile)
            ?? FileManager.default.currentDirectoryPath
        let acpSessionId = SessionId(sessionID)

        // 4. Attempt resume → load → give up (fallback chain).
        if newWarm.canResume {
            // Fastest path: resumeSession restores context without replay.
            do {
                DebugLog.agent("ACPBackend.resume: attempting resumeSession sessionId=\(sessionID) cwd=\(cwd)")
                let response = try await client.resumeSession(
                    sessionId: acpSessionId,
                    cwd: cwd
                )
                DebugLog.agent("ACPBackend.resume: resumeSession succeeded models=\(response.models?.availableModels.count ?? 0)")
                return try await registerResumedSession(
                    acpSessionId: acpSessionId,
                    warm: newWarm,
                    modelsInfo: response.models,
                    configOptions: response.configOptions,
                    executionAccess: profile.executionAccess
                )
            } catch {
                // Resume failed (session GC'd, protocol error). Fall through to
                // loadSession if supported.
                DebugLog.agent("ACPBackend.resume: resumeSession failed: \(error.localizedDescription) — trying fallback")
            }
        }

        if newWarm.canLoadSession {
            // Slower path: loadSession replays history as notifications.
            do {
                DebugLog.agent("ACPBackend.resume: attempting loadSession sessionId=\(sessionID) cwd=\(cwd)")
                let response = try await client.loadSession(
                    sessionId: acpSessionId,
                    cwd: cwd
                )
                DebugLog.agent("ACPBackend.resume: loadSession succeeded models=\(response.models?.availableModels.count ?? 0)")
                // loadSession may return a new sessionId (some agents), or nil.
                let resumedId = response.sessionId ?? acpSessionId
                return try await registerResumedSession(
                    acpSessionId: resumedId,
                    warm: newWarm,
                    modelsInfo: response.models,
                    configOptions: response.configOptions,
                    executionAccess: profile.executionAccess
                )
            } catch {
                DebugLog.agent("ACPBackend.resume: loadSession failed: \(error.localizedDescription) — giving up")
            }
        }

        // 5. Neither resume nor load is supported (or both failed).
        // Return nil — the caller falls back to start() (fresh session, no
        // context). Log that context was lost so it's visible in Console.
        DebugLog.agent("ACPBackend.resume: agent does not support resume or load — context lost, caller should use fresh start")
        return nil
    }

    /// Phase 2: Helper to register a resumed session in the `sessions` map.
    /// Creates a new `SessionHandle` for an existing ACP session (resumed or
    /// loaded), stores the `resumableSessionId`, and returns the handle.
    /// The resumed session inherits the warm process's client, fanout, and
    /// permission delegate.
    private func registerResumedSession(
        acpSessionId: SessionId,
        warm: WarmProcess,
        modelsInfo: ModelsInfo?,
        configOptions: [SessionConfigOption]? = nil,
        executionAccess: AgentExecutionAccess
    ) async throws -> SessionHandle {
        let sessionID = UUID().uuidString
        sessions[sessionID] = ACPSession(
            client: warm.client,
            sessionId: acpSessionId,
            permissionDelegate: warm.permissionDelegate,
            modelsInfo: modelsInfo,
            configOptions: configOptions,
            notificationFanout: warm.notificationFanout,
            drainTask: nil,
            systemPrompt: "",
            systemPromptInjected: false  // resumed session already has context
        )
        // Phase 4: create a usage tracker for this resumed session.
        usageStates[sessionID] = SessionUsageState()
        try await applyExecutionAccessIfNeeded(
            session: SessionHandle(id: sessionID),
            access: executionAccess,
            configOptions: configOptions)
        resumableSessionId = acpSessionId
        DebugLog.agent("ACPBackend.resume: resumed session \(acpSessionId.value) (handle \(sessionID)) ready")
        return SessionHandle(id: sessionID)
    }

    /// Apply a provider-advertised full-access mode before the session receives
    /// its first tool call. A provider without this mode keeps its default.
    private func applyExecutionAccessIfNeeded(
        session: SessionHandle,
        access: AgentExecutionAccess,
        configOptions: [SessionConfigOption]?
    ) async throws {
        guard let configuration = ACPExecutionAccessResolver.configuration(
            for: access,
            options: configOptions ?? []
        ) else {
            return
        }

        try await setConfigOption(
            sessionHandle: session,
            configId: configuration.configID,
            value: configuration.value)
        DebugLog.agent("ACPBackend: applied full-access session mode before first tool call")
    }

    /// Phase 2: Check if the subprocess is alive. Used by the orchestrator to
    /// decide whether to call `resume()` or proceed normally. Returns false if
    /// there's no warm process, or if `kill(pid, 0)` returns non-zero.
    func isProcessAlive() async -> Bool {
        guard let warm = warmProcess, warm.processIsAlive else { return false }
        guard let pid = await warm.client.processIdentifier(), pid > 0 else {
            return false
        }
        // `kill(pid, 0)` sends signal 0 — a liveness probe that returns 0 if
        // the process exists, or sets errno if it doesn't.
        return kill(pid, 0) == 0
    }

    /// Phase 2: The ACP session ID of the last active session, for crash
    /// recovery. nil if no session was created or the last session was
    /// intentionally closed (`closeSession`) or cancelled.
    func currentResumableSessionId() -> SessionId? {
        return resumableSessionId
    }

    public func cancel(_ session: SessionHandle) async {
        let record = sessions.removeValue(forKey: session.id)
        // Phase 4: clean up the usage tracker.
        usageStates.removeValue(forKey: session.id)
        // Phase 2: clear crash-recovery state — this is a full teardown, not
        // a crash. No session should be resumed from a cancelled run.
        resumableSessionId = nil
        savedOnExit = nil
        // #544 live progress: detach the live-usage callback so a cancelled
        // run never forwards stale snapshots to a new run.
        liveUsageCallback = nil
        // No session record? Could be a warm-subprocess cancel where the session
        // was already closed via closeSession but the process is still alive.
        // Tear down the warm process if present.
        if record == nil {
            DebugLog.agent("ACPBackend.cancel: no session for handle \(session.id)")
        }
        DebugLog.agent("ACPBackend.cancel: cancelling session=\(record?.sessionId.value ?? "(none)") handle=\(session.id)")
        // Drain any in-flight always-ask continuations BEFORE tearing down, so a
        // pending `request_permission` never leaks its `CheckedContinuation`
        // (leaked continuations warn/trap at task end). The agent receives a
        // `cancelled` outcome for each, which it treats as denied.
        record?.permissionDelegate.cancelAllPending()

        // Tear down the warm process (drain + stderr + fanout + terminate).
        // This is the full teardown — the warm subprocess is killed.
        if let warm = warmProcess {
            DebugLog.agent("ACPBackend.cancel: tearing down warm process")
            warm.drainTask.cancel()
            warm.stderrTask?.cancel()
            warm.notificationFanout.finish()
            // Cancel any in-flight prompt for the session being torn down.
            if let record {
                await DebugLog.trying("cancelSession (warm termination)", operation: { try await warm.client.cancelSession(sessionId: record.sessionId) })
            }
            await warm.client.terminate()
            // #1364: log the terminal transition BEFORE firing the bound
            // onExit — this is the backend's process-exit choke point. Without
            // it, a teardown/signal death leaves no pid or cause in the log.
            let exitPid = await warm.client.processIdentifier()
            DebugLog.agent("ACPBackend: process exited pid=\(exitPid.map(String.init) ?? "unknown") status=0 reason=cancel (intentional teardown)")
            warm.permissionDelegate.fireOnExit(status: 0)
            warmProcess = nil
        } else if let record {
            // No warm process (pre-Phase-1 path or process already gone) —
            // cancel + terminate via the session's own client reference.
            await DebugLog.trying("cancelSession (no warm process)", operation: { try await record.client.cancelSession(sessionId: record.sessionId) })
            await record.client.terminate()
            let exitPid = await record.client.processIdentifier()
            DebugLog.agent("ACPBackend: process exited pid=\(exitPid.map(String.init) ?? "unknown") status=0 reason=cancel (intentional teardown, no warm process)")
            record.permissionDelegate.fireOnExit(status: 0)
        }
        // Clear the debug logger — a new run creates a fresh one via a new
        // `startProcess` call. The debug files on disk remain for "Reveal
        // Debug Folder" after the run.
        debugLogger = nil
    }

    /// Process-level shutdown (issue #1276): tear down the warm subprocess
    /// (and every open session's records) WITHOUT a session handle. The
    /// process-level contract cached-backend owners call — dropping the
    /// backend reference terminates nothing, and `cancel(_:)` is
    /// session-scoped. Idempotent: with no warm process and no sessions this
    /// is a no-op.
    public func shutdown() async {
        // Drain any in-flight always-ask continuations for every open session
        // BEFORE tearing down, so a pending `request_permission` never leaks
        // its `CheckedContinuation`.
        for record in sessions.values {
            record.permissionDelegate.cancelAllPending()
        }
        sessions.removeAll()
        usageStates.removeAll()
        resumableSessionId = nil
        savedOnExit = nil
        liveUsageCallback = nil
        if let warm = warmProcess {
            DebugLog.agent("ACPBackend.shutdown: terminating warm process")
            warm.drainTask.cancel()
            warm.stderrTask?.cancel()
            warm.notificationFanout.finish()
            await warm.client.terminate()
            // #1364: mirror of cancel()'s terminal-transition log — shutdown is
            // the process-level teardown path (#1276).
            let exitPid = await warm.client.processIdentifier()
            DebugLog.agent("ACPBackend: process exited pid=\(exitPid.map(String.init) ?? "unknown") status=0 reason=shutdown (intentional teardown)")
            warm.permissionDelegate.fireOnExit(status: 0)
            warmProcess = nil
        }
        debugLogger = nil
    }

    /// Close a session WITHOUT terminating the subprocess. Frees the session's
    /// context and resources but keeps the agent process alive for the next
    /// `start()` / `createSession()` to create a new session on the same
    /// subprocess.
    ///
    /// This is the Phase 1 change from `plans/acp-session-efficiency.md`:
    /// separate the session lifecycle (per-phase) from the process lifecycle
    /// (per-run). The orchestrator calls `closeSession` at phase boundaries
    /// and `cancel` only at run end.
    ///
    /// Checks `sessionCapabilities.close` (captured at `initialize` time). If
    /// not supported, falls back to cancelling the session via `cancelSession`
    /// without closing — the session context will be freed when the process
    /// eventually terminates (leaked memory, not correctness). The session is
    /// removed from the sessions map either way so subsequent `send` calls
    /// return an empty stream (the turn is done).
    func closeSession(_ handle: SessionHandle) async {
        guard let record = sessions.removeValue(forKey: handle.id) else {
            DebugLog.agent("ACPBackend.closeSession: no session for handle \(handle.id) — no-op")
            return
        }
        // Phase 4: clean up the usage tracker for this session.
        usageStates.removeValue(forKey: handle.id)
        // Phase 2: clear the resumable session ID — this was an intentional
        // close (phase boundary), not a crash. We should NOT resume a closed
        // session on a new subprocess.
        if resumableSessionId?.value == record.sessionId.value {
            resumableSessionId = nil
        }
        DebugLog.agent("ACPBackend.closeSession: closing session=\(record.sessionId.value) handle=\(handle.id)")
        // Drain any in-flight always-ask continuations so a pending
        // `request_permission` never leaks its `CheckedContinuation`.
        record.permissionDelegate.cancelAllPending()
        // Cancel any in-flight prompt best-effort.
        await DebugLog.trying("cancelSession (closeSession)", operation: { try await record.client.cancelSession(sessionId: record.sessionId) })
        // If the agent supports session/close, free the session context.
        // Otherwise degrade gracefully — the session context is leaked until
        // the process terminates (fine for Phase 1: one process per run).
        if warmProcess?.canCloseSession ?? false {
            DebugLog.agent("ACPBackend.closeSession: sending session/close")
            do {
                _ = try await record.client.closeSession(sessionId: record.sessionId)
            } catch {
                // closeSession failed — log and proceed; the session is already
                // removed from the map, so no further sends will use it. The
                // context will be freed on process termination.
                DebugLog.agent("ACPBackend.closeSession: session/close failed: \(error.localizedDescription)")
            }
        } else {
            DebugLog.agent("ACPBackend.closeSession: agent does not support session/close — skipping (context freed at terminate)")
        }
        DebugLog.agent("ACPBackend.closeSession: session closed, subprocess stays alive")
    }

    /// Fork a session: creates a new session that inherits the parent's
    /// conversation context but diverges from that point. The parent session
    /// stays unchanged. Used by executors to get the planner's understanding
    /// of the source layout without the reasoning noise (Phase 3,
    /// `plans/acp-session-efficiency.md` §4).
    ///
    /// Checks `sessionCapabilities.fork` (captured at `initialize` time from
    /// the `WarmProcess`). If fork is not supported, returns `nil` — the caller
    /// must fall back to `createSession()` (a fresh session with no inherited
    /// context, which is the current pre-Phase-3 behavior).
    ///
    /// The forked session:
    /// - Shares the same `Client` (subprocess) and `NotificationFanout` as the
    ///   parent — it's the same process, just a new session id.
    /// - Inherits the parent's `systemPrompt` but sets `systemPromptInjected = true`
    ///   because the forked context already contains the injected system prompt.
    /// - Gets its own entry in the `sessions` map under a new `SessionHandle.id`.
    ///
    /// The parent session remains active and must be separately closed via
    /// `closeSession()` when all forks are done.
    ///
    /// - Parameters:
    ///   - parentHandle: The session to fork from (typically the planner session).
    ///   - cwd: The working directory for the forked session. If nil, uses the
    ///     warm process's working directory.
    /// - Returns: A new `SessionHandle` for the forked session, or `nil` if fork
    ///   is not supported.
    func forkSession(
        from parentHandle: SessionHandle,
        cwd: String? = nil,
        executionAccess: AgentExecutionAccess = .standard,
        runContext: AgentRunContext? = nil
    ) async throws -> SessionHandle? {
        guard let warm = warmProcess else {
            DebugLog.agent("ACPBackend.forkSession: no warm process — cannot fork")
            return nil
        }
        try warm.requireMatchingRouting(runContext)
        guard warm.canForkSession else {
            DebugLog.agent("ACPBackend.forkSession: agent does not support session/fork — returning nil (caller falls back to createSession)")
            return nil
        }
        guard let parent = sessions[parentHandle.id] else {
            DebugLog.agent("ACPBackend.forkSession: no parent session for handle \(parentHandle.id) — returning nil")
            return nil
        }

        let workingDir = cwd ?? FileManager.default.currentDirectoryPath

        DebugLog.agent("ACPBackend.forkSession: forking session=\(parent.sessionId.value) cwd=\(workingDir)")
        let response = try await warm.client.forkSession(
            sessionId: parent.sessionId,
            cwd: workingDir
        )
        let forkedSessionId = response.sessionId
        DebugLog.agent("ACPBackend.forkSession: forked → session=\(forkedSessionId.value)")

        // Some agents fork only the persisted transcript and never hold the
        // new session live (claude-agent-acp 0.88.0: the first prompt then
        // fails with "Session not found"). Resume — or load — the forked id
        // so the agent holds it before the first prompt. For an agent that
        // already holds the fork live, resume returns that same session. A
        // failure here throws, and the caller falls back to a fresh start.
        let activated = try await activateForkedSession(
            forkedSessionId, warm: warm, cwd: workingDir)

        // The forked session inherits the parent's conversation context —
        // including the already-injected system prompt. Mark it as injected so
        // `send()` doesn't re-inject it on the first turn.
        let sessionID = UUID().uuidString
        let forkConfigOptions = activated.configOptions ?? parent.configOptions
        sessions[sessionID] = ACPSession(
            client: warm.client,
            sessionId: forkedSessionId,
            permissionDelegate: warm.permissionDelegate,
            modelsInfo: activated.modelsInfo ?? parent.modelsInfo,
            configOptions: forkConfigOptions,
            notificationFanout: warm.notificationFanout,
            drainTask: nil,
            systemPrompt: parent.systemPrompt,
            systemPromptInjected: true
        )
        try await applyExecutionAccessIfNeeded(
            session: SessionHandle(id: sessionID),
            access: executionAccess,
            configOptions: forkConfigOptions)

        DebugLog.agent("ACPBackend.forkSession: forked session \(forkedSessionId.value) (handle \(sessionID)) ready")
        return SessionHandle(id: sessionID)
    }

    /// Makes a forked session live on the warm process: `session/resume`
    /// when the agent advertises it, else `session/load`. Returns the
    /// session's models and config options when the agent reports them
    /// (nil fields keep the parent's). When the agent advertises neither,
    /// the fork response is trusted as a live session.
    private func activateForkedSession(
        _ sessionId: SessionId,
        warm: WarmProcess,
        cwd: String
    ) async throws -> (modelsInfo: ModelsInfo?, configOptions: [SessionConfigOption]?) {
        if warm.canResume {
            DebugLog.agent("ACPBackend.forkSession: resuming forked session=\(sessionId.value)")
            let response = try await warm.client.resumeSession(sessionId: sessionId, cwd: cwd)
            return (response.models, response.configOptions)
        }
        if warm.canLoadSession {
            DebugLog.agent("ACPBackend.forkSession: loading forked session=\(sessionId.value)")
            let response = try await warm.client.loadSession(sessionId: sessionId, cwd: cwd)
            return (response.models, response.configOptions)
        }
        DebugLog.agent("ACPBackend.forkSession: agent supports neither resume nor load — using the fork response as-is")
        return (nil, nil)
    }

    // MARK: - Debug logging

    /// Write the run-level summary to `debug/summary.json`. Called by the
    /// launcher after a run completes (in `finish()`). No-op when debug logging
    /// is disabled. The logger already owns the file writes; this reuses the
    /// same instance so all debug files land in the same folder.
    func writeDebugSummary(_ summary: DebugRunSummary) {
        debugLogger?.logSummary(summary)
    }

    // MARK: - Usage tracking (Phase 4)

    /// Cumulative token usage and cost for a session. Returns nil if the
    /// session is gone (closed/cancelled) or never existed. Read after each
    /// phase's stream drains — the orchestrator accumulates this into a
    /// per-run total for budget-aware ingestion (#528).
    ///
    /// The returned struct is a snapshot: it reflects all `usage_update`
    /// notifications and `SessionPromptResponse.usage` values captured so far.
    func sessionUsage(for sessionHandle: SessionHandle) async -> SessionUsage? {
        guard let snapshot = usageStates[sessionHandle.id]?.snapshot() else { return nil }
        // Enrich with the session's current model id (the actual model used),
        // if the agent advertised one. Provider label is attached by the
        // launcher's capturePhaseUsage (it knows the configured provider).
        let session = sessions[sessionHandle.id]
        let modelId = session?.modelsInfo?.currentModelId
        // Resolve the human-readable model name (e.g. "Claude Sonnet 4.5")
        // from the agent's advertised `availableModels`, matching `modelId`.
        // Falls back to `nil` when the agent didn't advertise a list, no entry
        // matches, or the name is empty. Used by the per-model usage breakdown
        // (#583).
        let rawModelName = modelId.flatMap { id in
            session?.modelsInfo?.availableModels.first { $0.modelId == id }?.name
        }
        let modelName: String? = (rawModelName?.isEmpty == false) ? rawModelName : nil
        // #566: surface the active `thought_level` value (if advertised) in the
        // Activity window between the model id and the token counts.
        let thinkingLevel = session.flatMap { Self.currentThoughtLevel(from: $0.configOptions) }
        return SessionUsage(
            inputTokens: snapshot.inputTokens,
            outputTokens: snapshot.outputTokens,
            totalTokens: snapshot.totalTokens,
            cachedReadTokens: snapshot.cachedReadTokens,
            thoughtTokens: snapshot.thoughtTokens,
            cost: snapshot.cost,
            currency: snapshot.currency,
            contextUsed: snapshot.contextUsed,
            contextSize: snapshot.contextSize,
            providerLabel: nil,
            modelId: modelId,
            modelName: modelName,
            thinkingLevel: thinkingLevel)
    }

    /// Read the current value through the same ACP extractor used by probing,
    /// live snapshots, notifications, and runtime confirmation.
    private static func currentThoughtLevel(
        from configOptions: [SessionConfigOption]?
    ) -> String? {
        guard let configOptions else { return nil }
        return ThinkingEffortOption.extract(from: configOptions)?.currentValueID.rawValue
    }

    /// The current context window usage for a session — `used` tokens consumed
    /// out of `size` total. Returns nil if the session is gone or no
    /// `usage_update` has been received yet. The orchestrator checks this to
    /// proactively manage context windows (64% → artifact write; 80% → close +
    /// fresh session).
    func contextUsage(for sessionHandle: SessionHandle) async -> (used: Int, size: Int)? {
        usageStates[sessionHandle.id]?.contextUsage()
    }

    /// Whether the context window has exceeded 80% — the orchestrator checks
    /// this after each turn to decide whether to close + restart the session
    /// (context rot pollutes quality at high usage ratios).
    func isContextCritical(for sessionHandle: SessionHandle) async -> Bool {
        usageStates[sessionHandle.id]?.contextCritical ?? false
    }

    // MARK: - Parallel executors config (Phase 4)

    /// Phase 4: maximum number of concurrent executor sessions. `1` = serial
    /// (current behavior); `> 1` = parallel via `withTaskGroup`. Requires Phase 3
    /// (`forkSession`) + an agent that supports concurrent `session/prompt`.
    func maxConcurrentExecutorCount() -> Int {
        maxConcurrentExecutors
    }

    /// The turn ceiling (seconds) this backend was constructed with. #609:
    /// `TurnLivenessPolicy.ceiling(for:)` decides per context — the launcher
    /// threads the chosen value here, so a stalled ingest turn burns 600s
    /// (queued) rather than 1800s (interactive default). Exposed for tests
    /// (the launcher wiring + the factory threading). Mirrors the
    /// `maxConcurrentExecutorCount()` accessor shape.
    func ceilingTimeout() -> TimeInterval {
        turnCeilingTimeout
    }

    /// The idle-stall timeout (seconds) this backend was constructed with, or
    /// nil when idle monitoring is disabled (interactive chat). #1364:
    /// `TurnLivenessPolicy.idleStallTimeout(for:)` decides per context — the
    /// launcher threads the chosen value here alongside the ceiling. Exposed
    /// for tests, mirroring `ceilingTimeout()` above.
    func idleStallTimeoutValue() -> TimeInterval? {
        idleStallTimeout
    }

    // MARK: - Model discovery (#329)

    /// The models the agent advertised for a session (`session/new` →
    /// `ModelsInfo.availableModels`), captured at start. The launcher reads this
    /// right after `backend.start` to cache them per-provider for the model
    /// picker. Empty when the agent didn't advertise a list (older agents) or
    /// the handle is gone (cancelled/finished).
    func availableModels(for sessionHandle: SessionHandle) async -> [ModelInfo] {
        guard let session = sessions[sessionHandle.id] else { return [] }
        return session.modelsInfo?.availableModels ?? []
    }

    /// Complete captured model metadata, including the agent's current/default
    /// model id. Used with the same config-option snapshot to enrich the durable
    /// provider catalog after a live session starts.
    func modelsInfo(for sessionHandle: SessionHandle) async -> ModelsInfo? {
        sessions[sessionHandle.id]?.modelsInfo
    }

    /// ACP implementation identity from the initialize handshake. This remains
    /// unknown when the agent omitted `agentInfo`.
    func agentFingerprint() async -> ACPAgentFingerprint? {
        warmProcess?.initResponse.agentInfo.map {
            ACPAgentFingerprint(
                identity: ACPAgentIdentity(rawValue: $0.name),
                version: ACPAgentVersion(rawValue: $0.version),
                title: $0.title)
        }
    }

    // MARK: - Session config options (#566 — thinking effort)

    /// The config options the agent advertised for a session (`session/new` →
    /// `NewSessionResponse.configOptions` + refreshed by
    /// `config_option_update` notifications). Includes the `thought_level`
    /// select (high/medium/low) when the agent supports it. The launcher / UI
    /// reads this to render the "Thinking" dropdown; an empty return hides the
    /// affordance (agent-dependent capability detection).
    func sessionConfigOptions(for sessionHandle: SessionHandle) async -> [SessionConfigOption] {
        guard let session = sessions[sessionHandle.id] else { return [] }
        return session.configOptions ?? []
    }

    /// Set a config option value on the agent — e.g. the `thought_level`
    /// select (high/medium/low). The agent responds with the refreshed config
    /// option set, which it then broadcasts as a `config_option_update`
    /// notification; `updateConfigOptions(for:options:)` writes that snapshot
    /// back here so the toolbar reflects the new value. Throws if the agent
    /// rejects the value (it propagates the SDK's `ClientError`).
    func setConfigOption(
        sessionHandle: SessionHandle,
        configId: String,
        value: String
    ) async throws {
        guard let session = sessions[sessionHandle.id] else {
            throw ACPBackendError.noAgentConfigured
        }
        let configIdValue = SessionConfigId(configId)
        let valueId = SessionConfigValueId(value)
        DebugLog.agent("ACPBackend.setConfigOption: configId=\(configId) value=\(value) session=\(session.sessionId.value)")
        let response = try await session.client.setConfigOption(
            sessionId: session.sessionId,
            configId: configIdValue,
            value: valueId
        )
        // The response is the authoritative post-write snapshot. Store it
        // immediately; a later config_option_update may refresh it again.
        if var session = sessions[sessionHandle.id] {
            session.configOptions = response.configOptions
            sessions[sessionHandle.id] = session
        }
    }

    /// Merge a refreshed `config_option_update` payload into the session record.
    /// Called off-actor from the per-turn drain task. No-op if the session is
    /// gone (cancelled/finished) — the update is informational, not load-bearing.
    private func updateConfigOptions(
        for handle: SessionHandle,
        options: [SessionConfigOption]
    ) async {
        guard var session = sessions[handle.id] else { return }
        // The notification carries the FULL option set (per ACP spec), so we
        // replace wholesale rather than merge — simplest correct behavior.
        session.configOptions = options
        sessions[handle.id] = session
        if let extracted = ThinkingEffortOption.extract(from: options) {
            DebugLog.agent("ACPBackend: thought_level now \(extracted.currentValueID.rawValue)")
        }
    }

    /// Return a copy of `options` with the select option identified by
    /// `configId` updated to carry `newValue` as its current value. Used for
    /// the optimistic local patch in `setConfigOption`. Options that aren't a
    /// matching `.select`, or whose select options list doesn't contain the
    /// value, are passed through unchanged.
    private func patchConfigOption(
        in options: [SessionConfigOption],
        configId: String,
        newValue: String
    ) -> [SessionConfigOption] {
        options.map { option in
            guard option.id.value == configId else { return option }
            switch option.kind {
            case .select(var select):
                select.currentValue = SessionConfigValueId(newValue)
                return SessionConfigOption(
                    id: option.id,
                    name: option.name,
                    description: option.description,
                    category: option.category,
                    kind: .select(select),
                    _meta: option._meta)
            case .boolean:
                return option
            }
        }
    }

    /// The agent process identifier for a session (SDK fork Fix 4). nil when
    /// the session is gone or the process hasn't launched. The launcher reads
    /// this to populate `currentProcessID` so the watchdog can eventually
    /// `kill(pgid)` a stuck agent.
    func processIdentifier(for sessionHandle: SessionHandle) async -> Int32? {
        guard let session = sessions[sessionHandle.id] else { return nil }
        return await session.client.processIdentifier()
    }

    /// The agent's current model id for a session (`ModelsInfo.currentModelId`),
    /// or nil when the agent didn't advertise one. Read by the launcher to log
    /// the effective model alongside the discovered list.
    func currentModelId(for sessionHandle: SessionHandle) async -> String? {
        guard let session = sessions[sessionHandle.id] else { return nil }
        return session.modelsInfo?.currentModelId
    }

    // MARK: - Permission resolution seam (PermissionResolving)

    /// Resolve a pending permission request (always-ask). The future chat UI
    /// calls this with the user's chosen option id. For the spike this seam is
    /// exercised by tests, not wired to UI. Returns true if a pending request
    /// was resolved, false if no such pending id exists.
    func resolvePermission(sessionHandle: SessionHandle, optionId: String) async -> Bool {
        guard let session = sessions[sessionHandle.id] else { return false }
        return session.permissionDelegate.resolve(optionId: optionId)
    }

    /// The currently-pending permission requests for a session (always-ask
    /// mode). The future UI surfaces these as Approve/Reject affordances.
    func pendingPermissions(sessionHandle: SessionHandle) async -> [PendingPermission] {
        guard let session = sessions[sessionHandle.id] else { return [] }
        return session.permissionDelegate.pendingSnapshot()
    }

    /// Drain all pending always-ask requests for a session (resume each as
    /// cancelled). The launcher calls this on teardown/cancel so no
    /// `CheckedContinuation` leaks. Returns the count drained (for tests).
    @discardableResult
    func cancelAllPending(sessionHandle: SessionHandle) async -> Int {
        guard let session = sessions[sessionHandle.id] else { return 0 }
        return session.permissionDelegate.cancelAllPending()
    }

    // MARK: - Internal

    /// Resolve the agent spawn config from the profile. The executable path comes
    /// from `providerHints["acpAgentPath"]` (or falls back to `profile.model`),
    /// extra args from `providerHints["acpAgentArgs"]`, and the auth API key from
    /// `providerHints["acpAgentApiKey"]`. The args string is tokenized with
    /// `ShellArgv.tokenize`, the shell-aware whitespace tokenizer shared with the
    /// launcher's provider-spawn resolution.
    ///
    /// These hints are sourced from `AgentProvidersConfig` by
    /// `AgentBackendFactory`, and the key is the Keychain-backed secret. NOT
    /// hardcoded to the Zed adapter — the user points at any ACP agent. Returns
    /// nil if no path is configured (→ `noAgentConfigured`).
    ///
    /// Issue #1368: the child environment gets `PATH` from the launch's
    /// already-resolved login-shell `PATH` — `profile.loginShellPATH`, or the
    /// run context's raw per-run resolution when the profile itself carries
    /// none — REPLACING the daemon's inherited PATH (whose minimal
    /// `/usr/bin:/bin`-shape is why `bun x` packages died on
    /// `#!/usr/bin/env node` bins). A provider-configured `env.PATH` still
    /// wins: explicit user config beats host injection, so the injection only
    /// lands when the environment has no `PATH` of its own. No resolution and
    /// no `env.PATH` → `PATH` stays unset (no invented default).
    ///
    /// Internal (not `private`) so `resolveSpawnConfig` — including the Phase 2
    /// `environment` merge from `env.`-prefixed `providerHints` — is directly
    /// unit-testable from `@testable import WikiFSEngine` without spawning a
    /// subprocess (`ACPWiringTests`).
    static func resolveSpawnConfig(from profile: BackendProfile) -> AgentSpawnConfig? {
        let path = profile.providerHints[HintKey.acpAgentPath.rawValue] ?? profile.model
        guard let path, !path.isEmpty else { return nil }
        let args = ShellArgv.tokenize(profile.providerHints[HintKey.acpAgentArgs.rawValue] ?? "")
            .filter { !$0.isEmpty }
        let cwd = profile.scratchDirectory?.path
        let apiKey = profile.providerHints[HintKey.acpAgentApiKey.rawValue]
        var environment: [String: String] = [:]
        for (key, value) in profile.providerHints {
            if let envKey = HintKey.envKey(from: key) {
                environment[envKey] = value
            }
        }
        // #1368: thread the login-shell PATH into the spawn environment —
        // only when the provider did not configure `env.PATH` itself.
        if environment[AgentEnvKey.path] == nil,
           let loginShellPATH = profile.loginShellPATH
               ?? profile.runContext?.resolvedLoginShellPATH {
            environment[AgentEnvKey.path] = loginShellPATH
        }
        return AgentSpawnConfig(
            executablePath: path, arguments: args, workingDirectory: cwd, apiKey: apiKey,
            environment: environment)
    }

    /// The canonical session cwd for a profile: the typed run context's
    /// canonical timestamped scratch when present, else the profile's scratch
    /// directory, else the spawn config's working directory. The launcher
    /// supplies the canonical scratch on EVERY operation profile — the
    /// trailing fallbacks cover legacy/internal profiles only. Internal so
    /// `ACPWiringTests` can pin the preference order without spawning.
    static func requestedSessionCWD(for profile: BackendProfile) -> String? {
        if let runContext = profile.runContext {
            return runContext.scratchDirectory.path
        }
        return profile.scratchDirectory?.path
            ?? Self.resolveSpawnConfig(from: profile)?.workingDirectory
    }

    // MARK: - Seatbelt application (issue #1251)

    /// The scratch-relative leaf the launcher pre-creates for a sandboxed
    /// spawn (`AgentLauncher.createSandboxTmpDir`); the wrapped agent's
    /// `TMPDIR` points here so temp writes land inside the allowlist.
    static let tmpRelocationLeaf = ".tmp"
    static let tmpRelocationKey = "TMPDIR"

    /// The derived plan for a sandbox-confined agent launch. Pure data —
    /// `startProcess` applies it to `client.launch`; tests pin the shape
    /// without spawning. (Not `Equatable`: the defines tuple array has no
    /// synthesized conformance, and no test compares whole plans.)
    ///
    /// Public because it is the typed currency of the shared launch boundary
    /// (issue #1276): `ACPProviderModelProbe`'s public launch seam accepts
    /// ONLY this plan, so a direct SDK launch cannot receive raw values.
    public struct SandboxedSpawnPlan: Sendable {
        public let executablePath: String
        public let arguments: [String]
        public let environment: [String: String]
        /// The profile parameters the effective invocation references (the
        /// base invocation's defines, unchanged by the provider-home extras).
        public let defines: [(String, String)]
    }

    /// Builds the wrapped spawn plan for one agent launch: the executable
    /// becomes `sandbox-exec`, the argv becomes
    /// `-p <profile> -D k=v ... -- <agent> <args...>` with provider config
    /// homes layered into the effective profile, and `TMPDIR` is relocated to
    /// the launch's TRUSTED temp root — `<scratchDirectory>/.tmp` (the leaf
    /// the launcher pre-creates via `createSandboxTmpDir`), except for an
    /// effective Bun launch that carries an allocated
    /// `PackageRunnerTempLease` (issue #1279; see
    /// `effectiveTempDirectoryURL`). Pure; the fail-closed front-end
    /// usability gate runs in `startProcess` before this is consulted.
    ///
    /// The runner classification (and therefore the temp policy and the
    /// package-runner home allowances) runs on the spawn THIS function
    /// receives — `startProcess` passes the post-canonicalization effective
    /// spawn, so a canonicalized `npx` launch gets Bun policy while a
    /// declined one keeps npm policy (issue #1279 AC.5).
    static func sandboxedSpawnPlan(
        invocation: SandboxProfile.SandboxInvocation,
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        scratchDirectory: URL?,
        packageRunnerTempURL: URL? = nil
    ) -> SandboxedSpawnPlan {
        let runner = PackageRunnerKind.classify(
            executablePath: executablePath,
            arguments: arguments)
        let effective = SandboxProfile.invocation(
            invocation,
            addingHomeSubpaths: providerHomeSubpaths(
                executablePath: executablePath,
                arguments: arguments))
        var environment = environment
        // The launch plan's LAST word on temp wins over anything a provider
        // hint merged into `environment` earlier (issue #1279 AC.6): the
        // trusted selection always overwrites a provider-supplied `TMPDIR`.
        if let tempURL = effectiveTempDirectoryURL(
            runner: runner,
            scratchDirectory: scratchDirectory,
            packageRunnerTempURL: packageRunnerTempURL) {
            environment[tmpRelocationKey] = tempURL.path
        }
        return SandboxedSpawnPlan(
            executablePath: SandboxProfile.sandboxExecutablePath,
            arguments: SandboxProfile.wrappedArguments(
                executablePath: executablePath,
                arguments: arguments,
                invocation: effective),
            environment: environment,
            defines: effective.defines)
    }

    /// The pure temp-root policy for one launch (issue #1279): an effective
    /// Bun launch with an allocated package-runner lease uses the lease (bun
    /// stages + execs the adapter under its temp root, and the strict W^X
    /// scratch denies forbid executing from scratch); EVERY other launch
    /// keeps the pre-created `<scratch>/.tmp` leaf. A nil scratch (and no
    /// lease) exports no `TMPDIR` at all — the pre-existing behavior.
    ///
    /// The lease reaches this decision only through
    /// `BackendProfile.packageRunnerTempURL`, and that field is set only by
    /// the strict summarizer runtime for JS-adapter-shaped summarizer
    /// commands — its presence IS the strict-tier gate. Extraction, probes,
    /// chat, and non-strict runs never carry a lease, so their temp policy
    /// is unchanged (issue #1279 AC.3).
    static func effectiveTempDirectoryURL(
        runner: PackageRunnerKind,
        scratchDirectory: URL?,
        packageRunnerTempURL: URL?
    ) -> URL? {
        if runner == .bun, let packageRunnerTempURL {
            return packageRunnerTempURL
        }
        return scratchDirectory?.appendingPathComponent(tmpRelocationLeaf)
    }

    /// True when the configured launch is a JS-adapter shape this backend
    /// canonicalizes: executable basename `npx`, `bunx`, `npm exec`/`npm x`,
    /// or an already-`bun x` launch (that last one is repointed at the
    /// resolved bun so it stops depending on whatever `bun` the PATH had).
    /// Plain provider binaries (claude, codex, gemini, ...) are never
    /// rewritten, and `.cmd`/`.exe` shims are out of scope (macOS-only app).
    static func isJSAdapterLaunch(executablePath: String, arguments: [String]) -> Bool {
        let basename = (executablePath as NSString).lastPathComponent.lowercased()
        if basename == "npx" || basename == "bunx" { return true }
        if basename == "npm", arguments.first == "exec" || arguments.first == "x" { return true }
        if basename == "bun", arguments.first == "x" { return true }
        return false
    }

    /// Rewrites a JS-adapter spawn to run through the resolved absolute bun as
    /// `bun x <package spec...>` (#1257 Level 1): the package runner and
    /// cache stop depending on the user's node/npm state (the adapter process
    /// itself may still exec Node via its own shebang unless `--bun` is
    /// adopted — #1257 follow-up), and the sandbox's provider-home layering
    /// then sees a `bun x` command and layers `~/.bun` instead of `~/.npm`.
    /// Every other `AgentSpawnConfig` field (working directory, API key,
    /// environment) is preserved verbatim.
    ///
    /// Returns `nil` when the launch must keep the configured command:
    /// non-adapter shapes, a nil/empty `resolvedBunPath` (bun unresolvable),
    /// or leading runner flags the rewrite cannot translate (`npx --quiet
    /// pkg`, `npx -p @scope/pkg bin`, `npm exec --prefer-online -- pkg` — a
    /// flag left in place would land in package-spec position and break a
    /// launch that worked before; fail safe instead of guessing). `bunx` and
    /// `bun x` keep their arguments verbatim — they are already bun-family —
    /// and only get repointed at the resolved binary.
    static func canonicalizedSpawn(
        _ spawn: AgentSpawnConfig,
        resolvedBunPath: String?
    ) -> AgentSpawnConfig? {
        guard let resolvedBunPath, !resolvedBunPath.isEmpty,
              isJSAdapterLaunch(
                executablePath: spawn.executablePath,
                arguments: spawn.arguments)
        else {
            return nil
        }
        let basename = (spawn.executablePath as NSString).lastPathComponent.lowercased()
        if basename == "bun" {
            // Already `bun x <spec>` — repoint the binary, keep the argv.
            return AgentSpawnConfig(
                executablePath: resolvedBunPath,
                arguments: spawn.arguments,
                workingDirectory: spawn.workingDirectory,
                apiKey: spawn.apiKey,
                environment: spawn.environment)
        }
        if basename == "bunx" {
            // `bunx <spec>` is `bun x <spec>` — restore the subcommand and
            // repoint; its flags are bun's own and pass verbatim.
            return AgentSpawnConfig(
                executablePath: resolvedBunPath,
                arguments: ["x"] + spawn.arguments,
                workingDirectory: spawn.workingDirectory,
                apiKey: spawn.apiKey,
                environment: spawn.environment)
        }
        var spec = spawn.arguments
        if basename == "npm" {
            // `npm exec [--] <pkg> ...` (and the `npm x` alias) — both flag
            // orders exist.
            spec = strippingLeadingRunnerFlags(Array(spec.dropFirst()))
        } else {
            spec = strippingLeadingRunnerFlags(spec)
        }
        // Fail safe on anything the rewrite cannot translate: leading runner
        // flags (`npx --quiet pkg`, `npx -p @scope/pkg bin`,
        // `npm exec --prefer-online -- pkg`) and spec forms `bun x` cannot
        // execute (`github:org/repo`, `git+ssh://…`, `https://…/pkg.tgz`,
        // `file:../adapter`, `./local-adapter`). A flag left here would land
        // in package-spec position and an exotic spec would fail at launch —
        // both break launches that worked before. The caller falls back to
        // the configured command and logs it.
        guard let head = spec.first, !head.hasPrefix("-"),
              !head.hasPrefix("."), !head.hasPrefix("/"),
              !head.contains(":"), !head.hasSuffix(".tgz")
        else {
            return nil
        }
        return AgentSpawnConfig(
            executablePath: resolvedBunPath,
            arguments: ["x"] + spec,
            workingDirectory: spawn.workingDirectory,
            apiKey: spawn.apiKey,
            environment: spawn.environment)
    }

    /// Drops leading npx/npm-only runner flags and a leading `--` separator
    /// (which `bun x` tolerates but does not document) so the rewritten argv
    /// carries only the package spec and its arguments.
    private static func strippingLeadingRunnerFlags(_ arguments: [String]) -> [String] {
        var result = arguments
        while let first = result.first, first == "-y" || first == "--yes" || first == "--" {
            result = Array(result.dropFirst())
        }
        return result
    }

    /// Fail-closed usability gate for the seatbelt front-end: it must exist as
    /// an executable regular file (symlinks followed — that target is what
    /// gets exec'd). Internal so the tests can pin the real path and the
    /// refusal shapes.
    static func sandboxExecutableIsUsable(at path: String) -> Bool {
        var status = stat()
        guard stat(path, &status) == 0,
              status.st_mode & S_IFMT == S_IFREG,
              status.st_mode & S_IXUSR != 0 else {
            return false
        }
        return true
    }

    /// The pure launch-policy check (issue #1276): a profile that REQUESTS a
    /// sandbox requires a usable seatbelt front-end, and the verdict is
    /// returned instead of thrown so tests can prove the fail-closed decision
    /// BEFORE any launch preparation (bun locate, env build, client setup).
    /// Profiles WITHOUT a sandbox pass — `BackendProfile` is also the type fake
    /// backends and low-level tests use, so an unfenced profile is a policy
    /// decision of the CONSTRUCTOR (audited by
    /// `LLMSpawnSandboxExhaustivenessTests`), not a global rejection here.
    /// `nil` = the launch may proceed.
    static func launchPolicyViolation(
        profile: BackendProfile,
        sandboxUsable: Bool
    ) -> ACPBackendError? {
        #if os(macOS)
        if profile.sandbox != nil && !sandboxUsable {
            return .sandboxUnavailable
        }
        #else
        // Diagnostic-only Linux builds have no seatbelt to verify; the gap is
        // loud (startProcess logs it) and the supported product gate is macOS.
        _ = sandboxUsable
        #endif
        return nil
    }

    /// `~`-relative config-home subpaths the base agent profile does not
    /// already allow, classified from the spawn's executable + argument
    /// arrays. The package-runner caches come from the TYPED
    /// `PackageRunnerKind` (issue #1279) — never a substring scan, so a
    /// package spec that merely contains "npx"/"bun" cannot widen the
    /// allowances: npx/npm → `~/.npm`, `bun x`/`bunx` → `bunHomeSubpaths`, and
    /// uv launches → the bounded uv pair `.cache/uv` + `.local/share/uv`
    /// (the cache/data trees uv's own env contract names; deliberately NOT
    /// `.local` or `$HOME` as a whole, and no `.local/bin` without a
    /// captured Seatbelt denial from a production-shaped cold run).
    /// Provider config homes stay command-token derived: codex writes
    /// `~/.codex`, gemini `~/.gemini`. Unknown commands get no extras — a
    /// denied config-home write surfaces as a visible failure and lands here
    /// as a new mapping entry.
    ///
    /// The security boundary this expresses (issue #1279 AC.13): these homes
    /// are an EXPLICIT writable-and-executable package-runner exception.
    /// Model scratch stays W^X (`SandboxProfile.strictDenyTrailer` is
    /// unchanged); the exception exists because `bun x` legitimately stages
    /// and executes packages from its cache.
    static func providerHomeSubpaths(executablePath: String, arguments: [String]) -> [String] {
        var subpaths: [String] = []
        switch PackageRunnerKind.classify(
            executablePath: executablePath,
            arguments: arguments) {
        case .npm:
            subpaths.append(".npm")
        case .bun:
            subpaths.append(contentsOf: bunHomeSubpaths)
        case .uv:
            subpaths.append(contentsOf: uvHomeSubpaths)
        case .none:
            break
        }
        let fullCommand = ([executablePath] + arguments).joined(separator: " ").lowercased()
        if fullCommand.contains("codex") {
            subpaths.append(".codex")
        }
        if fullCommand.contains("gemini") {
            subpaths.append(".gemini")
        }
        return subpaths
    }

    /// The bounded uv write paths (issue #1279 Phase 3): uv initializes its
    /// package cache under `~/.cache/uv` and its tool data under
    /// `~/.local/share/uv`. Kept as one named constant so the allowance set
    /// is auditable in one place; both subtrees must exist in the effective
    /// profile ONLY for launches `PackageRunnerKind.classify` maps to `.uv`.
    static let uvHomeSubpaths = [".cache/uv", ".local/share/uv"]

    /// The bun write paths: `~/.bun` by default, and `~/.cache/.bun` when the
    /// user sets `XDG_CACHE_HOME=~/.cache` (bun then keeps its install cache
    /// at `$XDG_CACHE_HOME/.bun`). Without the second entry `bun x` fails at
    /// startup with "bun is unable to write files to tempdir: EPERM".
    static let bunHomeSubpaths = [".bun", ".cache/.bun"]

    // MARK: - Launch failure diagnostics (#733 + #737)

    /// Determines the env-var hint for a launch failure based on the spawn
    /// config's command tokens. The hint is driven by what's in the command
    /// array (checking for "claude" or "codex" substrings), NOT hardcoded to
    /// provider IDs — a user could rename a provider id without changing the
    /// command. Returns nil for generic failures (no known provider match).
    ///
    /// - `claude-agent-acp` in the command → `CLAUDE_CODE_EXECUTABLE` (#733)
    /// - `codex` as a command token → `CODEX_PATH` (#737)
    static func launchHint(for spawn: AgentSpawnConfig) -> ProviderEnvHint? {
        // Check the full command — the executable path AND arguments — because
        // `bun x @agentclientprotocol/claude-agent-acp` puts the identifier in
        // the args, not the executable.
        let fullCommand = ([spawn.executablePath] + spawn.arguments)
            .joined(separator: " ")
            .lowercased()

        if fullCommand.contains("claude-agent-acp") || fullCommand.contains("claude") {
            return ProviderEnvHint(
                envVar: "CLAUDE_CODE_EXECUTABLE",
                description: "Claude Code (claude)")
        }
        if fullCommand.contains("codex") {
            return ProviderEnvHint(
                envVar: "CODEX_PATH",
                description: "Codex CLI (codex)")
        }
        return nil
    }

    /// Named constants for the environment-variable keys and values that
    /// `buildAgentEnv` exports into the agent subprocess. Centralizes the raw
    /// string literals so typos are caught at compile time — same pattern as
    /// `HintKey` (issue #509).
    private enum AgentEnvKey {
        static let wikiDB = "WIKI_DB"
        static let wikictl = "WIKICTL"
        static let path = "PATH"
        static let defaultPath = "/usr/bin:/bin"
        static let pathSeparator = ":"
    }

    /// Builds the environment dict for the agent subprocess — the LEGACY path
    /// used only when a profile carries `cli` without the typed `runContext`.
    /// Exports `WIKI_DB`, `WIKICTL`, and prepends the wikictl directory to
    /// `PATH`. These exports are CONVENIENCES for adapters that preserve the
    /// environment: correctness never depends on them (the operation prompt
    /// carries the absolute trusted invocation + scratch paths; adapters have
    /// been observed sanitizing both). `WIKI_ROOT` is intentionally NOT
    /// exported — the mount is optional; wikictl is the primary read surface
    /// (issue #441). The task-prompt path (`WikiOperation.wikiRootLine`) still
    /// gives the agent the resolved mount path inline when available.
    ///
    /// Issue #1368: a `PATH` in the spawn environment (the provider's
    /// `env.PATH`, or the login-shell `PATH` the spawn seam injected)
    /// REPLACES the inherited base PATH before the wikictl head is prepended
    /// — the daemon's minimal PATH is never the tail when a real resolution
    /// exists.
    /// Extracted from `start()` so it is unit-testable without a subprocess.
    static func buildAgentEnv(
        from cli: CLIProfile,
        baseEnv: [String: String],
        spawnEnvironment: [String: String]
    ) -> [String: String] {
        var env = baseEnv
        env[AgentEnvKey.wikiDB] = cli.wikiID.rawValue
        // WIKI_ROOT is intentionally NOT exported — mount is optional; wikictl is the primary read surface (#441).
        env[AgentEnvKey.wikictl] = cli.wikictlDirectory + "/wikictl"
        // #1368: an explicit spawn-environment PATH (provider `env.PATH` or
        // the seam-injected login-shell PATH) replaces the inherited PATH
        // before the helper head lands on top of it.
        let pathBase = spawnEnvironment[AgentEnvKey.path]
            ?? env[AgentEnvKey.path]
            ?? AgentEnvKey.defaultPath
        env[AgentEnvKey.path] = cli.wikictlDirectory + AgentEnvKey.pathSeparator + pathBase
        for (key, value) in spawnEnvironment where key != AgentEnvKey.path {
            env[key] = value
        }
        return env
    }

    /// Filenames the agent reads for system context from its working directory
    /// (spec models system context as `CLAUDE.md`/`AGENTS.md` in cwd). Both are
    /// written by `deliverSystemPrompt` so the agent reads from whichever it
    /// supports.
    private static let systemPromptFilenames = ["CLAUDE.md", "AGENTS.md"]

    /// Delimiter separating the injected system prompt from the user task.
    private static let systemPromptDelimiter = "---"
    /// Header marking the start of the user task beneath the system prompt.
    private static let taskHeader = "# YOUR TASK"

    /// Writes the system prompt to the agent's working directory as both
    /// `CLAUDE.md` and `AGENTS.md` — the spec-compliant delivery mechanism.
    ///
    /// ACP's `NewSessionRequest` has no `systemPrompt` field; the spec models
    /// system context as a `CLAUDE.md` in the cwd (the same path the File
    /// Provider projection uses at the wiki root, but the projection is
    /// optional for unsigned dev builds). Both filenames are written because
    /// the maintainability schema (`plans/llm-wiki.md` Phase D) projects both;
    /// reading from either works.
    ///
    /// No-op when `systemPrompt` is empty (preserves the caller-relying-on-
    /// projection-alone behavior). Internal so it is directly unit-testable
    /// from `@testable import WikiFSEngine` without spawning a subprocess.
    static func deliverSystemPrompt(_ systemPrompt: String, to workingDir: String) {
        guard !systemPrompt.isEmpty else { return }
        let dirURL = URL(fileURLWithPath: workingDir)
        for filename in Self.systemPromptFilenames {
            let url = dirURL.appendingPathComponent(filename)
            do {
                try systemPrompt.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                DebugLog.agent("ACPBackend.deliverSystemPrompt: failed to write \(filename) to scratch dir: \(error.localizedDescription)")
            }
        }
    }

    /// Injects the system prompt into the first user message text — agent-agnostic
    /// delivery (issue #427). Unlike the file writes (`deliverSystemPrompt`),
    /// which require the agent to read `CLAUDE.md`/`AGENTS.md` from cwd (Claude
    /// Code does; OpenCode, Hermes, Pi may not), every ACP agent processes the
    /// `session/prompt` user text, so this is deterministic.
    ///
    /// The system prompt is prepended with a clear delimiter so the agent can
    /// distinguish the steering from the actual user request. Internal so it is
    /// directly unit-testable.
    static func injectSystemPrompt(_ systemPrompt: String, into userText: String) -> String {
        guard !systemPrompt.isEmpty else { return userText }
        return """
        \(systemPrompt)

        \(Self.systemPromptDelimiter)
        \(Self.taskHeader)
        \(userText)
        """
    }

    /// The events synthesized at `session/prompt` completion (the ACP turn
    /// boundary). ACP has NO turn-end *notification*; the turn ends when the
    /// prompt REQUEST returns. On success → just `.messageStop` (the port's
    /// turn-boundary contract). On error → a `.raw` line carrying the message
    /// THEN `.messageStop` so the consumer's for-await still exits and the
    /// launcher's generation gate releases. PURE + unit-tested directly
    /// (`ACPBackendTests.turnEndSynthesis*`) — the spike left this untested.
    static func turnEndEvents(error: Error?) -> [AgentEvent] {
        guard let error else { return [.messageStop] }
        let reason: TurnFailureReason
        if let acpError = error as? ACPBackendError {
            switch acpError {
            case .turnCeilingExceeded(let total):
                reason = .ceilingExceeded(totalSeconds: total)
            case .turnIdleStalled(let idle):
                // #1364: reuses the existing `.stalled` payload — same
                // semantics (idle turn cancelled) as the interactive idle
                // path that produced it before; no new UI surface needed.
                reason = .stalled(idleSeconds: idle)
            case .processDied:
                reason = .agentError(error.localizedDescription)
            case .processDiedBeforeResult:
                reason = .agentError(error.localizedDescription)
            case .quotaExhausted(let provider, let resetTime):
                reason = .quotaExhausted(provider: provider, resetTime: resetTime)
            default:
                reason = .agentError(error.localizedDescription)
            }
        } else {
            reason = .agentError(error.localizedDescription)
        }
        return [.turnFailed(reason: reason), .messageStop]
    }

    /// Decode a `session/update` notification's `params` (`AnyCodable`) into a
    /// `SessionUpdateNotification` scoped to `sessionId`, then translate via the
    /// pure translator. Tolerant: a decode failure yields a `.raw` event rather
    /// than throwing (a malformed update must never crash a turn — same
    /// invariant as `AgentEventParser`).
    ///
    /// Phase 4: also extracts the `UsageUpdate` (if the notification is a
    /// `usage_update`) so the backend can capture context window + cost data.
    /// The translator still returns `[]` for `.usageUpdate` (no AgentEvent —
    /// the data is consumed internally, not displayed in the transcript).
    private static func translateNotification(
        params: AnyCodable,
        sessionId: SessionId,
        translator: ACPEventTranslator
    ) -> (events: [AgentEvent], usageUpdate: UsageUpdate?, configOptions: [SessionConfigOption]?) {
        do {
            let data = try JSONEncoder().encode(params)
            let envelope = try JSONDecoder().decode(SessionUpdateNotification.self, from: data)
            // Scope to our session (the shared notification stream is global).
            guard envelope.sessionId.value == sessionId.value else { return ([], nil, nil) }
            let events = translator.translate(envelope.update)
            // Phase 4: extract the UsageUpdate for context/cost monitoring.
            let usageUpdate = envelope.update.usage
            // #566: extract the refreshed config options from a
            // `config_option_update`. The agent sends these after a
            // `set_config_option` request succeeds (and sometimes unprompted
            // when the model switches variants). The backend writes them back
            // to the session record so the `thought_level` current value the
            // toolbar displays stays in sync.
            let configOptions = envelope.update.configOptions
            return (events, usageUpdate, configOptions)
        } catch {
            return ([.raw("ACP session/update decode error: \(error.localizedDescription)")], nil, nil)
        }
    }
}

/// Thread-safe accumulator for per-session usage data. Captured in the
/// `ACPBackend.send()` continuation closure alongside `TurnCompletionFlag` and
/// `ProcessHealthFlag` — the off-actor drain Task + prompt Task write to it,
/// and the actor reads it via `sessionUsage(for:)` / `contextUsage(for:)` after
/// the turn stream finishes.
///
/// `@unchecked Sendable` with an internal lock — same pattern as
/// `TurnCompletionFlag` and `ProcessHealthFlag`.
private final class SessionUsageState: @unchecked Sendable {
    private let lock = NSLock()

    // Cumulative per-turn token totals (from SessionPromptResponse.usage)
    private var _cumulativeInputTokens = 0
    private var _cumulativeOutputTokens = 0
    private var _cumulativeTotalTokens = 0
    private var _cumulativeCachedReadTokens = 0
    private var _cumulativeThoughtTokens = 0

    // Last streamed usage_update (context window + cost)
    private var _lastContextUsed = 0
    private var _lastContextSize = 0
    private var _lastCost: Double?
    private var _lastCurrency: String?

    // Phase 4 context monitoring thresholds
    private var _contextCritical = false  // >= 80%

    /// Capture a streamed `UsageUpdate` (context window + cost). Called from
    /// the notification drain Task.
    func captureUsageUpdate(
        used: Int,
        size: Int,
        cost: Double?,
        currency: String?
    ) {
        lock.lock()
        _lastContextUsed = used
        _lastContextSize = size
        _lastCost = cost
        _lastCurrency = currency
        // Check context monitoring thresholds
        if size > 0 {
            let ratio = Double(used) / Double(size)
            if ratio >= 0.64 && ratio < 0.80 {
                DebugLog.agent("ACPBackend: context window at \(Int(ratio * 100))% — proactive artifact write recommended")
            } else if ratio >= 0.80 {
                DebugLog.agent("ACPBackend: context window at \(Int(ratio * 100))% — cycling session recommended")
                _contextCritical = true
            }
        }
        lock.unlock()
    }

    /// Capture per-turn final `Usage` (token totals). Called from the prompt
    /// Task after `sendPrompt` returns.
    func captureTurnUsage(
        inputTokens: Int,
        outputTokens: Int,
        totalTokens: Int,
        cachedReadTokens: Int?,
        thoughtTokens: Int?
    ) {
        lock.lock()
        _cumulativeInputTokens += inputTokens
        _cumulativeOutputTokens += outputTokens
        _cumulativeTotalTokens += totalTokens
        if let cached = cachedReadTokens { _cumulativeCachedReadTokens += cached }
        if let thought = thoughtTokens { _cumulativeThoughtTokens += thought }
        lock.unlock()
    }

    /// Read a snapshot of the current cumulative usage. Called from the actor.
    func snapshot() -> SessionUsage {
        lock.lock(); defer { lock.unlock() }
        return SessionUsage(
            inputTokens: _cumulativeInputTokens,
            outputTokens: _cumulativeOutputTokens,
            totalTokens: _cumulativeTotalTokens,
            cachedReadTokens: _cumulativeCachedReadTokens > 0 ? _cumulativeCachedReadTokens : nil,
            thoughtTokens: _cumulativeThoughtTokens > 0 ? _cumulativeThoughtTokens : nil,
            cost: _lastCost,
            currency: _lastCurrency,
            contextUsed: _lastContextUsed,
            contextSize: _lastContextSize
        )
    }

    /// Read the current context window usage ratio. Called from the actor.
    func contextUsage() -> (used: Int, size: Int) {
        lock.lock(); defer { lock.unlock() }
        return (_lastContextUsed, _lastContextSize)
    }

    /// Whether the context window has exceeded 80% — the orchestrator checks
    /// this after each turn to decide whether to close + restart the session.
    var contextCritical: Bool {
        lock.lock(); defer { lock.unlock() }
        return _contextCritical
    }
}

// MARK: - Turn completion flag

/// Mutable flag shared between the prompt task and the watchdog inside a single
/// `ACPBackend.send` turn. Once either marks the turn resolved, the other
/// short-circuits to avoid redundant `cancelSession` calls and confusing log
/// lines. `@unchecked Sendable` with an internal lock — accessed from multiple
/// Tasks inside the `@Sendable` continuation closure.
///
/// #615: also shared by `TurnRecoveryGrace` (the drain-end grace timer), which
/// joins the existing success/catch/watchdog race discipline — every terminal
/// path does `guard !isDone else { return }` → `markDone()` first, so exactly
/// one path yields events + finishes the continuation. `internal` (not
/// `private`) so `@testable import WikiFSEngine` tests can drive
/// `TurnRecoveryGrace` directly with the real `NSLock`-atomic flag — the
/// load-bearing race-safety primitive.
final class TurnCompletionFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _done = false

    var isDone: Bool {
        lock.lock(); defer { lock.unlock() }
        return _done
    }

    func markDone() {
        lock.lock(); _done = true; lock.unlock()
    }
}

/// Phase 2: process-liveness flag shared between the prompt task and the
/// watchdog. Set when `sendPrompt` throws or `kill(pid, 0)` returns non-zero —
/// the process died silently (issue #338). The backend actor reads this after
/// the turn stream finishes (via `markProcessDeadIfNeeded`) to update
/// `warmProcess.processIsAlive` and enable `resume()`.
/// `@unchecked Sendable` with an internal lock.
///
/// #615: also set by `TurnRecoveryGrace.arm()` when recovering a hung
/// `sendPrompt` (transport closed before the result arrived). `internal` (not
/// `private`) so `@testable` tests can assert the recovery path ran `markDied`
/// (the test-tier proxy for "the timer won the race").
final class ProcessHealthFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _died = false

    var died: Bool {
        lock.lock(); defer { lock.unlock() }
        return _died
    }

    func markDied() {
        lock.lock(); _died = true; lock.unlock()
    }
}

// MARK: - Turn-completion recovery (#615)

/// #615: race-safe holder for the drain-end grace timer's `Task`. Constructed
/// before the per-turn drain task (inside the `AsyncStream` continuation
/// closure); set by the drain task's post-`for-await` path when it arms
/// `TurnRecoveryGrace`; cancelled by the success path, the catch path, the
/// `defer` on `promptTask` exit, and `continuation.onTermination` (stopAgent).
/// Mirrors the storage shape of `ACPPermissions.Pending(timer:)` (PR #614):
/// the timer is stored on shared mutable state under an internal lock, and
/// `cancel()` pulls it out + cancels it atomically. The lock guards ONLY the
/// `Task` pointer — the recovery's own race-safety (exactly-one-finish) is
/// enforced by the `completionFlag` (`TurnCompletionFlag`) check-then-mark,
/// not by this holder.
final class RecoveryTimerRef: @unchecked Sendable {
    private let lock = NSLock()
    private var _task: Task<Void, Never>?

    func set(_ task: Task<Void, Never>) {
        lock.lock(); _task = task; lock.unlock()
    }

    func cancel() {
        lock.lock(); _task?.cancel(); _task = nil; lock.unlock()
    }
}

/// #615: drain-end grace recovery. Armed ONLY when the per-turn drain loop
/// finished via fanout-finish (`!Task.isCancelled` after the `for await`) with
/// the prompt still pending — i.e. the transport closed / the subprocess died
/// after streaming a complete response but before the `session/prompt` result
/// arrived. Sleeps `drainGraceTimeout` (a buffer for the ACP SDK to surface the
/// broken transport as a thrown error, which the existing catch path would
/// handle normally; see `plans/615-turn-completion-hang.md` §4) then, if no
/// winner ran, synthesizes the recovery events + finishes the continuation so
/// the launcher's `endsGeneration` branch fires → `setGenerating(false)`,
/// transcript flush, slot release. After recovery, callers SHOULD send
/// `client.cancelSession(sessionId:)` (mirroring the watchdog ceiling path at
/// the watchdog's `try? await client.cancelSession(...)`) so the SDK unblocks
/// the suspended `sendPrompt` — otherwise `promptTask` leaks holding strong
/// refs (`client`, `sessionId`, `fanout`, …).
///
/// Pure / testable: takes only `Sendable` primitives + the existing flag +
/// continuation types. No SDK `Client` dependency — that's why the
/// *integration* of this seam into `send` is validated manually (the
/// test-infrastructure gap documented in `plans/615-turn-completion-hang.md`
/// §7 — the SDK `Client` is a concrete `public actor`, not a protocol, so a
/// fake requires a major refactor out of scope here).
///
/// `internal` (default) — NOT `private`. `@testable import WikiFSEngine`
/// exposes `internal` members but does NOT change the visibility of `private`/
/// `fileprivate` declarations, so a `private` type would be inaccessible from
/// the test module. Mirrors `ACPBackend.turnEndEvents(error:)` (already
/// `internal`).
struct TurnRecoveryGrace: Sendable {
    let completionFlag: TurnCompletionFlag
    let continuation: AsyncStream<AgentEvent>.Continuation
    let processHealth: ProcessHealthFlag
    let drainGraceTimeout: Duration
    let debugLogger: DebugRunLogger?
    let debugTurn: Int?

    /// Sleep `drainGraceTimeout`, then — if no winner ran (`completionFlag`
    /// still pending) — synthesize the recovery: `markDone` (win the race),
    /// `markDied` (so the watchdog short-circuits + the actor updates
    /// `warmProcess.processIsAlive`), log the error (writing `turn-N-response.json`
    /// error variant to `debug/` when enabled), yield `turnEndEvents(error:)`,
    /// and finish the continuation. Returns early on `Task.sleep`
    /// `CancellationError` (the success/catch/`onTermination`/`defer` paths
    /// cancelled the timer first — a cooperative lifecycle event, not a hidden
    /// failure: the repo write rules forbid bare `try?`, but the
    /// `CancellationError` from `Task.sleep` is the documented carve-out, see
    /// `plans/acp-permissions.md` §3 + `plans/615-turn-completion-hang.md` §6).
    func arm() async {
        do {
            try await Task.sleep(for: drainGraceTimeout)
        } catch {
            // CancellationError — success/catch/onTermination cancelled us.
            // Cooperative lifecycle event, not a hidden failure (§3 house-rule
            // carve-out from plans/acp-permissions.md; do NOT use bare try?).
            return
        }
        guard !completionFlag.isDone else { return }   // a winner already ran
        completionFlag.markDone()
        processHealth.markDied()
        DebugLog.agent("ACPBackend: drain ended with prompt still pending — process exited before result (turn \(debugTurn.map(String.init) ?? "?"))")
        if let debugTurn {
            debugLogger?.logPromptError(ACPBackendError.processDiedBeforeResult, turn: debugTurn)
        }
        for event in ACPBackend.turnEndEvents(error: ACPBackendError.processDiedBeforeResult) {
            continuation.yield(event)
        }
        continuation.finish()
    }
}

// MARK: - Errors

enum ACPBackendError: Error, LocalizedError {
    case noAgentConfigured
    case runRoutingMismatch
    /// Issue #1251 fail-closed gate: the profile carried a resolved sandbox
    /// but the seatbelt front-end (`/usr/bin/sandbox-exec`) is missing or not
    /// an executable regular file. No process is spawned — a confined agent
    /// never falls back to running unsandboxed.
    case sandboxUnavailable
    /// The agent advertised `authMethods` but no API key is configured in Settings.
    case missingAPIKey
    /// `Client.authenticate` returned `success: false` (bad/expired key, etc.).
    case authenticationFailed(String?)
    /// The turn exceeded the hard ceiling duration — the agent was still
    /// streaming but took too long. The turn was cancelled.
    case turnCeilingExceeded(totalSeconds: TimeInterval)
    /// #1364: the turn went silent — no `session/update` notification arrived
    /// for `idleSeconds` (queued lanes only; interactive chat disables the
    /// idle bound). The turn was cancelled and recovered like a ceiling kill.
    case turnIdleStalled(idleSeconds: TimeInterval)
    /// Phase 2: the agent subprocess died unexpectedly (issue #338 —
    /// `claude-agent-acp` stays alive but sessions break / the pipe closes).
    /// The turn failed because `sendPrompt` threw. The caller can attempt
    /// `resume()` to recover.
    case processDied
    /// #615: the agent subprocess exited / closed the transport after streaming
    /// a complete response but BEFORE the `session/prompt` result returned. The
    /// turn's answer was likely already shown; the result confirmation never
    /// came. Distinct from `.processDied` (where `sendPrompt` threw); here
    /// `sendPrompt` never resumed. The caller can send the next message (resume
    /// may be available if the agent supports it). Surfaced as a user-visible,
    /// actionable error rather than a silent freeze.
    case processDiedBeforeResult
    /// #727: the provider returned a quota-exhaustion error (Claude
    /// session/weekly/Opus limit, or z.ai/GLM error code 1310/1316/1317/
    /// 1318/1319/1308). The provider is exhausted until `resetTime`; the
    /// launcher should fall through to the next enabled provider in the
    /// stage's chain. `resetTime` is nil when the error did not carry a
    /// timestamp — the coordinator applies a conservative default.
    case quotaExhausted(provider: ProviderID, resetTime: Date?)

    /// #733 + #737: the agent subprocess failed to launch or died before the
    /// ACP handshake completed (e.g. `bun` started but `claude` / `codex` was
    /// not on PATH). `executable` is the resolved binary path; `stderr`
    /// captures whatever the subprocess wrote before dying (may be nil if the
    /// process never started); `cause` carries the underlying OS launch detail;
    /// `hint` carries the provider env-var workaround, and `sandboxDenials`
    /// carries matching Seatbelt denials captured in the launch window.
    case launchFailed(
        executable: String,
        stderr: String?,
        cause: String?,
        hint: ProviderEnvHint?,
        sandboxDenials: [String])

    var errorDescription: String? {
        switch self {
        case .runRoutingMismatch:
            return "The running agent does not match this run’s workspace or scoped credentials."
        case .noAgentConfigured:
            return """
            ACPBackend requires an agent path. Set BackendProfile.providerHints\
            ["\(HintKey.acpAgentPath.rawValue)"] (or `model`) to an ACP agent executable, \
            e.g. /path/to/claude-agent-acp.
            """
        case .missingAPIKey:
            return """
            The ACP agent requires authentication but no API key is configured. \
            Add one in Settings → Agent → ACP Agent.
            """
        case .sandboxUnavailable:
            return """
            The agent sandbox could not be set up, so the run was not started. \
            /usr/bin/sandbox-exec is missing or not executable.
            """
        case .authenticationFailed(let detail):
            let suffix = detail.map { " (\($0))" } ?? ""
            return "ACP agent authentication failed.\(suffix)"
        case .turnCeilingExceeded(let total):
            return """
            ACP agent exceeded the maximum turn duration (\(Int(total))s). \
            The turn was cancelled; try sending again.
            """
        case .turnIdleStalled(let idle):
            return """
            ACP agent produced no activity for \(Int(idle))s. \
            The turn was cancelled; try sending again.
            """
        case .processDied:
            return """
            ACP agent subprocess died unexpectedly. The turn was cancelled; \
            session resume is available if the agent supports it.
            """
        case .processDiedBeforeResult:
            return """
            Claude finished but the connection dropped before the result arrived. \
            Your answer was shown; you can send the next message.
            """
        case .quotaExhausted(let provider, let resetTime):
            let resetStr = resetTime.map { " until \($0)" } ?? ""
            return "Provider \(provider) quota exhausted\(resetStr)."
        case .launchFailed(let executable, let stderr, let cause, let hint, let sandboxDenials):
            var msg = "Failed to launch \(executable)."
            if let cause, !cause.isEmpty {
                msg += "\n\nCause: \(cause)"
            }
            if let stderr, !stderr.isEmpty {
                msg += "\n\n\(stderr)"
            }
            msg = SandboxDenialReporter.appending(msg, denials: sandboxDenials)
            if let hint {
                msg += "\n\nHint: set \(hint.envVar) to the full path of your \(hint.description) binary, or edit the provider's command/env in agent-providers.json."
            }
            return msg
        }
    }
}

/// #733 + #737: an actionable env-var hint surfaced when a provider's
/// subprocess can't find its underlying CLI binary (e.g. `bun` starts but
/// `claude` isn't on PATH). The hint tells the user which env var to set to
/// point at the correct binary path.
public struct ProviderEnvHint: Sendable {
    public let envVar: String
    public let description: String

    public init(envVar: String, description: String) {
        self.envVar = envVar
        self.description = description
    }
}

/// #733 + #737: a thread-safe buffer for early stderr lines captured BEFORE
/// the regular `stderrTask` (which only starts after a successful ACP
/// handshake). The early stderr Task writes lines into this buffer; on launch
/// failure, `flush()` drains them into an error message. On success, the
/// buffer is discarded. Uses `NSObject` + `NSLock` for cheap thread safety
/// — the buffer is a transient, throwaway object, not worth an actor hop.
final class EarlyStderrBuffer: @unchecked Sendable {
    private var lines: [String] = []
    private let lock = NSLock()

    func append(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        lines.append(line)
    }

    /// Drains and returns all buffered lines joined with newlines, or nil
    /// if the buffer was empty. The buffer is cleared after this call.
    func flush() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard !lines.isEmpty else { return nil }
        let joined = lines.joined(separator: "\n")
        lines.removeAll()
        return joined
    }
}
#endif
