import Foundation
import WikiFSCore

/// POSIX shell quoting for prompt-injected command lines. One helper so every
/// absolute path / argument the app renders into an agent prompt is quoted the
/// same tested way (`plans/sandbox-agent.md` §"Prompted absolute-command
/// integrity"). Single-quote form: wrap in `'…'` and escape embedded single
/// quotes as `'\''` — safe for every POSIX shell including `/bin/sh`.
public enum ShellQuoting {
    /// Quote `raw` for literal use in a POSIX shell command line.
    public static func quote(_ raw: String) -> String {
        guard !raw.isEmpty else { return "''" }
        guard raw.rangeOfCharacter(from: CharacterSet(charactersIn: "|&;<>()$`\\\"' \t\n*?[#~=%") ) != nil else {
            return raw
        }
        return "'" + raw.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Quote and join a full argv into one shell command line.
    public static func commandLine(executable: String, arguments: [String]) -> String {
        ([executable] + arguments).map { quote($0) }.joined(separator: " ")
    }
}

/// Shell-neutral discovery of the user's environment `PATH`.
///
/// The GUI app inherits the launchd-minimal PATH, which usually lacks
/// `/opt/homebrew/bin` and user runtime installs (Bun, uv, rbenv shims). The
/// fix is one login-shell hop — but the shell must be the ACCOUNT'S configured
/// login shell (`SHELL`, else the passwd record), never a hard-coded `/bin/zsh`:
/// a bash or fish user's startup files are the truth for their machine. The
/// hop is ISOLATED to environment discovery — agent scripts never depend on
/// login-shell startup semantics (`plans/sandbox-agent.md`).
///
/// The resolver degrades gracefully: an unknown shell, a failed hop, or an
/// output `PathPreflight.isPlausiblePATH` rejects returns nil and the caller
/// falls back to the inherited process PATH. Injectable `runProcess` for tests.
public enum UserEnvironmentPath {
    /// The result of one lookup: the resolved PATH, or nil (caller falls back).
    public static func userPATH(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        uid: uid_t = getuid(),
        runProcess: (AsyncProcessRequest) async throws -> AsyncProcessResult = AsyncProcessRunner.run
    ) async -> String? {
        guard let shell = configuredShell(environment: environment, uid: uid) else {
            return nil
        }
        return await loginShellPATH(shellPath: shell, runProcess: runProcess)
    }

    /// The account's configured login shell. Forwards to
    /// `PathPreflight.configuredShell`.
    public static func configuredShell(
        environment: [String: String],
        uid: uid_t = getuid()
    ) -> String? {
        PathPreflight.configuredShell(environment: environment, uid: uid)
    }

    /// The login-shell PATH for `shellPath`. Forwards to
    /// `PathPreflight.loginShellPATH(shellPath:using:)`.
    public static func loginShellPATH(
        shellPath: String,
        runProcess: (AsyncProcessRequest) async throws -> AsyncProcessResult = AsyncProcessRunner.run
    ) async -> String? {
        await PathPreflight.loginShellPATH(shellPath: shellPath, using: runProcess)
    }
}

/// The typed per-run capability context for one agent run.
///
/// One value identifies everything a run's scripts and prompts need to be
/// correct WITHOUT trusting the adapter's nested tool cwd or preserved
/// environment:
///
/// - the canonical timestamped scratch directory (the ACP session cwd),
/// - the scratch-local temp roots (`<scratch>/.tmp`, and the optional zsh
///   compatibility prefix `<scratch>/.tmp/zsh`) that `TMPDIR`/`TMPPREFIX`
///   point at,
/// - the active typed wiki id and the trusted absolute `wikictl` helper path,
/// - the effective `PATH` (helper directory first, then the user's resolved
///   environment PATH).
///
/// Environment values exported from this context (`WIKI_DB`, `WIKICTL`,
/// `WIKI_SCRATCH`, `PATH`, `TMPDIR`, `TMPPREFIX`) are CONVENIENCES for adapters
/// that preserve them — never capabilities. Correctness flows from the
/// absolute paths injected into every operation prompt
/// (`promptContextSection()`); the Seatbelt profile remains the security
/// boundary. No executable stored in agent-writable scratch is ever generated
/// or trusted.
///
/// The exception is the §7 scoped-run credential pair
/// (`WIKI_DAEMON_RUN_ENDPOINT` / `WIKI_DAEMON_RUN_CAPABILITY`): those are
/// CAPABILITIES, exported only when the trusted host issued a lease, never
/// rendered into prompts, and required for every command when present — the
/// CLI fails typed rather than falling back to the ordinary endpoint.
///
/// `Sendable` + `Equatable`: built once per run/preparation on the main actor,
/// then captured by backend profiles and prompt builders.
public struct AgentRunContext: Sendable, Equatable {
    /// The canonical timestamped scratch directory (the ACP session cwd).
    public let scratchDirectory: URL
    /// `<scratch>/.tmp` — the relocated `TMPDIR` for the run's child processes.
    public let tempDirectory: URL
    /// `<scratch>/.tmp/zsh` — the defensive zsh `TMPPREFIX`. zsh keeps its own
    /// temp-prefix default (`/tmp/zsh…`) for heredocs and process substitution,
    /// independent of `TMPDIR`; relocation is set for compatibility with
    /// adapters/runtimes that happen to launch zsh (the observed rbenv-init
    /// heredoc failure) — it does NOT select zsh or require zsh syntax.
    public let zshTempPrefix: URL
    /// The active wiki's typed id (routes `--wiki` and `WIKI_DB`).
    public let wikiID: WikiID
    public let workspaceID: WorkspaceID?
    /// The trusted ABSOLUTE path of the bundled `wikictl` helper.
    public let wikictlPath: String
    /// The user-environment PATH this run resolved (already falls back to the
    /// inherited process PATH when the login-shell hop fails).
    public let userPATH: String
    /// The RAW login-shell PATH resolution for this run — nil when the
    /// login-shell hop failed (issue #1368). Unlike ``userPATH`` (which bakes
    /// in the inherited-process fallback so ``effectivePATH`` always has a
    /// value), this keeps the failed hop distinguishable: the ACP spawn seam
    /// (`ACPBackend.resolveSpawnConfig`) injects `PATH` into the child
    /// environment from THIS value only, so an absent resolution leaves the
    /// child's `PATH` unset rather than silently inheriting the daemon's
    /// minimal one.
    public let resolvedLoginShellPATH: String?
    /// Absolute scratch path of the staged `WIKI_STATE.md` snapshot, when the
    /// operation stages one.
    public let stateFilePath: String?
    /// Absolute scratch paths of the staged raw source(s), when any.
    public let stagedSourcePaths: [String]
    /// The scoped daemon-run credentials for THIS managed run (§7), when the
    /// trusted host issued a lease. Exported through DEDICATED environment
    /// keys (`WIKI_DAEMON_RUN_ENDPOINT` / `WIKI_DAEMON_RUN_CAPABILITY`) that
    /// ride the protected overwrite set — provider hints cannot strip or
    /// replace them. Deliberately NOT part of `promptContextSection()` or
    /// `diagnosticDescription`: the capability is a secret, and the CLI reads
    /// it from the environment at execution time.
    public let scopedRun: AgentScopedRunCredentials?

    /// The scratch-relative leaf the temp roots live under.
    public static let tempRelocationLeaf = ".tmp"
    /// The temp-relative leaf of the zsh compatibility prefix.
    public static let zshTempPrefixLeaf = "zsh"

    public init(
        scratchDirectory: URL,
        wikiID: WikiID,
        wikictlDirectory: String,
        userPATH: String,
        resolvedLoginShellPATH: String? = nil,
        stateFilePath: String? = nil,
        stagedSourcePaths: [String] = [],
        scopedRun: AgentScopedRunCredentials? = nil,
        workspaceID: WorkspaceID? = nil
    ) {
        self.scratchDirectory = scratchDirectory
        self.tempDirectory = scratchDirectory
            .appendingPathComponent(Self.tempRelocationLeaf, isDirectory: true)
        self.zshTempPrefix = scratchDirectory
            .appendingPathComponent(Self.tempRelocationLeaf, isDirectory: true)
            .appendingPathComponent(Self.zshTempPrefixLeaf, isDirectory: true)
        self.wikiID = wikiID
        self.wikictlPath = URL(fileURLWithPath: wikictlDirectory, isDirectory: true)
            .appendingPathComponent("wikictl", isDirectory: false).path
        self.userPATH = userPATH
        self.resolvedLoginShellPATH = resolvedLoginShellPATH
        self.stateFilePath = stateFilePath
        self.stagedSourcePaths = stagedSourcePaths
        self.scopedRun = scopedRun
        self.workspaceID = workspaceID
    }

    /// The directory holding the trusted helper (the PATH head).
    public var wikictlDirectory: String {
        (wikictlPath as NSString).deletingLastPathComponent
    }

    /// The `--wiki`-family selector arguments trusted invocations carry. One
    /// argument list feeds the exported environment, the trusted prompt
    /// invocations, and the agent-facing RUN ENVIRONMENT block. Since the
    /// fixture-binary split (plans/cli-domain-commands.md §"The fixture
    /// binary") there is exactly one selector form — `--wiki <wiki-id>`: every
    /// wikictl command resolves through the daemon's registry, and the
    /// explicit-database selector lives only in the build-only
    /// `wikictl-fixture` binary the app never renders.
    public var wikiSelectorArguments: [String] {
        ["--wiki", wikiID.rawValue]
    }

    // MARK: - PATH assembly

    /// Build the effective run PATH: the helper directory FIRST, then the
    /// user's resolved environment path, deduplicated without changing
    /// first-hit order. Pure and injectable for tests.
    public static func assemblePATH(helperDirectory: String, userPath: String) -> String {
        let entries = [helperDirectory] + userPath.split(separator: ":", omittingEmptySubsequences: true).map(String.init)
        var seen = Set<String>()
        var ordered: [String] = []
        for entry in entries where !entry.isEmpty {
            if seen.insert(entry).inserted {
                ordered.append(entry)
            }
        }
        return ordered.joined(separator: ":")
    }

    public var effectivePATH: String {
        Self.assemblePATH(helperDirectory: wikictlDirectory, userPath: userPATH)
    }

    // MARK: - Environment

    /// The protected run keys this context overwrites AFTER provider
    /// environment is merged, so provider hints cannot redirect wiki routing,
    /// the scratch, or temp relocation. Order in the returned array is the
    /// overwrite order (irrelevant — the keys are disjoint).
    ///
    /// §7: the scoped-run credential keys ride the SAME protected set when a
    /// lease was issued — a provider `env.WIKI_DAEMON_RUN_CAPABILITY` hint
    /// cannot forge or replace the trusted capability, and the keys cannot be
    /// silently dropped by the merge.
    public var protectedEnvironment: [String: String] {
        var keys = [
            EnvironmentKey.wikictl: wikictlPath,
            EnvironmentKey.wikiScratch: scratchDirectory.path,
            EnvironmentKey.path: effectivePATH,
            EnvironmentKey.tmpDir: tempDirectory.path,
            EnvironmentKey.tmpPrefix: zshTempPrefix.path,
            // The wiki selector. `wikictl` rejects WIKI_DB_PATH outright since
            // the fixture-binary split, so the registry form is the only form
            // a run can export.
            EnvironmentKey.wikiDB: wikiID.rawValue,
        ]
        keys[EnvironmentKey.workspace] = workspaceID?.rawValue
        if let scopedRun {
            for (key, value) in scopedRun.childEnvironment {
                keys[key] = value
            }
        }
        return keys
    }

    /// Named constants for the env keys this type owns. Same pattern as
    /// `HintKey` — the raw literals live in exactly one place.
    public enum EnvironmentKey {
        public static let wikiDB = "WIKI_DB"
        public static let workspace = "WIKI_WORKSPACE"
        public static let wikictl = "WIKICTL"
        public static let wikiScratch = "WIKI_SCRATCH"
        public static let path = "PATH"
        public static let tmpDir = "TMPDIR"
        public static let tmpPrefix = "TMPPREFIX"
    }

    /// The full child environment for one spawn: the base (inherited process)
    /// environment, merged with the provider's hints LAST (provider wins
    /// inside its own namespace), then the protected run keys overwrite
    /// everything — so `env.WIKI_DB`, `env.WIKI_SCRATCH`, … in provider
    /// config cannot redirect the run. Pure; injectable `baseEnvironment`
    /// for tests.
    ///
    /// `PATH` is the one protected key with a carve-out (issue #1368): an
    /// EXPLICIT `PATH` in the provider's spawn environment — a
    /// user-configured `env.PATH` in agent-providers.json, or the
    /// login-shell `PATH` the spawn seam injected from
    /// ``resolvedLoginShellPATH`` — keeps every entry it named; it becomes
    /// the tail under the trusted helper head (`assemblePATH`) instead of
    /// being discarded. Explicit configuration beats host injection, and the
    /// injected login-shell `PATH` replaces the daemon's inherited one.
    public func environment(
        providerEnvironment: [String: String],
        baseEnvironment: [String: String]
    ) -> [String: String] {
        var env = baseEnvironment
        for (key, value) in providerEnvironment {
            env[key] = value
        }
        // The host also owns the absence of a workspace.
        env.removeValue(forKey: EnvironmentKey.workspace)
        for (key, value) in protectedEnvironment {
            env[key] = value
        }
        // #1368: an explicit `PATH` from the provider's spawn environment
        // (user `env.PATH`, or the seam-injected login-shell `PATH`) keeps
        // every entry it named — it becomes the tail under the trusted
        // helper head instead of being discarded by the protected-key
        // overwrite above.
        if let explicitPATH = providerEnvironment[EnvironmentKey.path] {
            env[EnvironmentKey.path] = Self.assemblePATH(
                helperDirectory: wikictlDirectory,
                userPath: explicitPATH)
        }
        return env
    }

    // MARK: - Trusted wiki command

    /// The structured trusted wiki command head: absolute helper + the typed
    /// selector arguments. Callers append their subcommand arguments; render a
    /// shell-safe string only at the prompt boundary (`renderedWikiCommand`).
    public func wikiCommand(_ arguments: [String]) -> [String] {
        [wikictlPath] + wikiSelectorArguments + arguments
    }

    /// The trusted wiki invocation rendered as ONE shell-safe command line for
    /// prompt injection (paths with spaces survive — `ShellQuoting`).
    public func renderedWikiCommand(_ arguments: [String]) -> String {
        ShellQuoting.commandLine(
            executable: wikictlPath,
            arguments: wikiSelectorArguments + arguments)
    }

    /// The bare trusted invocation prefix (helper + selector arguments),
    /// rendered shell-safe — the form prompts splice subcommands onto.
    public var renderedWikiInvocation: String {
        ShellQuoting.commandLine(executable: wikictlPath, arguments: wikiSelectorArguments)
    }

    /// The selector, rendered as the agent types it at the start of a
    /// `wikictl` command line (e.g. `` `--wiki <id>` `` or
    /// `` `--database-path '/abs/file.sqlite'` ``).
    public var renderedWikiSelector: String {
        wikiSelectorArguments.map { ShellQuoting.quote($0) }.joined(separator: " ")
    }

    // MARK: - Prompt injection

    /// The run-capability block injected into EVERY operation prompt (one-shot,
    /// ingest phase, interactive chat turn). Absolute, self-sufficient: the
    /// agent's correctness must not depend on nested-tool cwd, `PATH`,
    /// `WIKI_DB`, or `WIKICTL` propagation — adapters have been observed
    /// moving the tool cwd and dropping env vars.
    public func promptContextSection() -> String {
        var lines: [String] = [
            "RUN ENVIRONMENT (authoritative for this run):",
            "- Scratch workspace (the ONLY directory you should write files in): \(scratchDirectory.path)",
            "- Temp files: use paths under \(tempDirectory.path) (TMPDIR already points here; a zsh-compatible TMPPREFIX also lives under the scratch temp directory).",
        ]
        if let stateFilePath {
            lines.append("- Wiki state snapshot (read this first): \(stateFilePath)")
        }
        if !stagedSourcePaths.isEmpty {
            lines.append("- Staged source file(s): \(stagedSourcePaths.joined(separator: ", "))")
        }
        lines.append("""
        - Wiki tool (PREFERRED FORM — bare `wikictl` is FIRST on your PATH): \
        `wikictl \(renderedWikiSelector) <subcommand> …`. The selector goes \
        BEFORE the subcommand; use it exactly as rendered (it is `--wiki <id>` \
        for this run). The `--wiki=<id>` spelling is also accepted.
        """)
        lines.append("""
        - Wiki tool (GUARANTEED FALLBACK — TRUSTED ABSOLUTE INVOCATION; use it \
        verbatim, splicing your subcommand and flags after it, when bare \
        `wikictl` is not found): \(renderedWikiInvocation) … The absolute path \
        contains a SPACE — keep the single quotes exactly as rendered.
        """)
        lines.append("""
          Bare `wikictl`, `$WIKICTL`, `$WIKI_DB`, and your PATH are \
          conveniences that an adapter may drop — the absolute form above always works. Never generate \
          or execute a script stored inside the scratch workspace as if the app vouched for it.
        """)
        return lines.joined(separator: "\n")
    }

    /// Non-secret diagnostics: requested session cwd + capability paths. Never
    /// the whole environment, never credentials.
    public var diagnosticDescription: String {
        "runContext cwd=\(scratchDirectory.path) tmp=\(tempDirectory.path) wiki=\(wikiID.rawValue) wikictl=\(wikictlPath)"
    }

    /// A copy of this context re-rooted at a derived scratch directory (the
    /// fallback-provider sub-scratch). Everything else — wiki id, trusted
    /// helper, resolved user PATH (raw and fallback-applied), and the scoped
    /// run credentials — is inherited so the derived run keeps the same
    /// capability contract (§5: the lease belongs to the MANAGED SESSION, so
    /// provider fallback keeps the run's lease; revocation happens at run
    /// teardown). Fallback run directories get INDEPENDENT temp roots under
    /// their own scratch.
    public func withScratch(_ newScratch: URL) -> AgentRunContext {
        AgentRunContext(
            scratchDirectory: newScratch,
            wikiID: wikiID,
            wikictlDirectory: wikictlDirectory,
            userPATH: userPATH,
            resolvedLoginShellPATH: resolvedLoginShellPATH,
            stateFilePath: stateFilePath,
            stagedSourcePaths: stagedSourcePaths,
            scopedRun: scopedRun,
            workspaceID: workspaceID)
    }

    /// Create the scratch temp directories the relocated `TMPDIR` (and the
    /// defensive zsh `TMPPREFIX`) point at. MUST run before the child spawns —
    /// under the sandbox a missing temp root is a denied write at first use.
    /// Best-effort: failures surface later as the child's own write errors.
    public func createTempDirectories() {
        let fm = FileManager.default
        DebugLog.trying("createRunTempDirectories", operation: {
            try fm.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        })
        DebugLog.trying("createRunZshTempPrefix", operation: {
            try fm.createDirectory(at: zshTempPrefix, withIntermediateDirectories: true)
        })
    }
}
