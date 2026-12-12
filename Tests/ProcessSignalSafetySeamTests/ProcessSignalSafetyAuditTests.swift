import Foundation
import Testing

/// Inventories every process-control call site in the repository's executable
/// sources and requires an explicit, rationale-bearing disposition for each one.
///
/// Why this guard exists (#1051): a broad `pkill -f "[s]wiftpm-testing-helper…"`
/// sweep in `make test` selected processes by command-line appearance rather
/// than by ownership, and was credited with terminating 125 PIDs when one hung
/// child was the intended target. Nothing in the build would have objected to
/// that line being added, or to it being added back. This test objects.
///
/// Tests are scanned too. On 2026-09-25 a test read a child's PID file after
/// the child had created it but before it wrote the PID, fell back to `-1`,
/// and ran `kill(-1, SIGKILL)` — which signals every process the user owns.
/// The whole login session died. The audit had skipped `Tests/`.
///
/// It is deliberately shaped like `StoreEmissionExhaustivenessTests`: a
/// discovered set is compared against a reviewed inventory, so a NEW call site
/// fails the build until someone writes down why it is safe.
///
/// The inventory is keyed by (path, primitive) with an expected count rather
/// than by line number. Line numbers would make this test fail on every
/// unrelated edit above a call site, which trains reviewers to update the table
/// without reading it. Counts still force review when a call site is added.
struct ProcessSignalSafetyAuditTests {
    /// A kind of process-control operation, not a specific API.
    private enum Primitive: String, Hashable, CaseIterable {
        /// `pkill` / `killall` — selects targets by command-line appearance.
        case broadMatcher
        /// `kill(pid, sig)` — POSIX signal to a numeric PID.
        case posixSignal
        /// `Process.terminate()` / client `terminate()`.
        case processTermination
        /// `kill -SIG` / `builtin kill` in shell.
        case shellSignal

        var pattern: String {
            switch self {
            case .broadMatcher: #"\b(pkill|killall)\b"#
            case .posixSignal: #"(?<![-\w])kill\s*\("#
            case .processTermination: #"\.terminate\s*\(\s*\)"#
            // Shell quotes its signal argument (`kill "-$sig"`) as often as it
            // writes it bare (`kill -0`), so both forms must be detected.
            case .shellSignal: #"(\bbuiltin\s+kill\b|\bkill\s+["'-])"#
            }
        }
    }

    private struct Site: Hashable, CustomStringConvertible {
        let path: String
        let primitive: Primitive

        var description: String { "\(path) [\(primitive.rawValue)]" }
    }

    /// Every process-control call site in the repository, with the number of
    /// occurrences and the reason it is acceptable.
    ///
    /// Adding a process-control call anywhere under `Sources/`, `scripts/`,
    /// `Tests/`, or in the `Makefile` will fail `everyProcessControlCallSiteIsReviewed`
    /// until it is recorded here with a rationale.
    private var reviewed: [Site: (count: Int, rationale: String)] {
        [
            // --- The verified-signal boundary itself -------------------------
            .init(path: "Sources/WikiFSCore/Core/AsyncProcessRunner.swift",
                  primitive: .processTermination):
                (1, "guarded: ProcessSignalSafety.verify confirms PID, parent PID, "
                    + "and kernel start time against a fresh observation before TERM; "
                    + "the termination closure also rejects invalid process IDs"),
            .init(path: "Sources/WikiFSCore/Core/AsyncProcessRunner.swift",
                  primitive: .posixSignal):
                (1, "guarded: injected sendSignal seam, reached only via "
                    + "ProcessSignalSafety.signal on a re-verified direct child"),
            .init(path: "Sources/WikiFSCore/Extractor/RaceFreeProcessGroupRunner.swift",
                  primitive: .posixSignal):
                (2, "guarded: posix_spawn creates a new process group atomically; both "
                    + "sites re-observe and verify the group leader PID, parent PID, and "
                    + "kernel start time immediately before signalling the negative group "
                    + "ID, and treat ESRCH as an already-reaped group. One site sends the "
                    + "initial TERM, the other sends KILL to the same re-verified group "
                    + "after the grace period"),
            .init(path: "Sources/WikiFSCore/Extractor/OwnedProcessGroupRegistry.swift",
                  primitive: .posixSignal):
                (1, "guarded: the quit-time backstop (#1330) signals the negative group "
                    + "ID only after the registered identity — PID, parent PID, and "
                    + "kernel start time — is re-observed and equals the pinned value. "
                    + "An unobservable PID (already reaped) or a changed one (PID "
                    + "recycled) is skipped, never signaled"),
            .init(path: "Sources/WikiFSCore/Extractor/ExtractorOrphanWrapperReaper.swift",
                  primitive: .posixSignal):
                (3, "guarded: the daemon-startup orphan sweep (#1330). One site is a "
                    + "kill(pid, 0) liveness probe that delivers no signal and reads "
                    + "EPERM as still-live. The two SIGKILL sites fire only for a "
                    + "same-UID process that is not the caller, whose process group ID "
                    + "is greater than 1, and whose arguments reference an operation "
                    + "session directory whose recorded owner PID is dead. The group "
                    + "signal is tried first; the direct PID signal is the fallback "
                    + "when the group is already gone"),
            .init(path: "scripts/lib/test-watchdog-process-control.sh",
                  primitive: .shellSignal):
                (1, "guarded: builtin kill is addressed by jobspec (%N), never by a "
                    + "number. Bash resolves ownership and signals in one step, so "
                    + "there is no interval in which the PID could be reaped and "
                    + "recycled. A separately captured jobs snapshot cannot authorise "
                    + "a signal, because it only proves ownership at snapshot time"),
            .init(path: "scripts/test-signed-wikid-extractor.sh",
                  primitive: .shellSignal):
                (5, "guarded: the script signals only APP_PID, which is the exact shell child "
                    + "started by this script; kill -0 is a liveness check, and the EXIT trap "
                    + "provides cleanup while the shell still owns the child job"),
            .init(path: "scripts/test-signed-app-daemon-grpc.sh",
                  primitive: .shellSignal):
                (3, "guarded: log-stream cleanup signals the shell's only background job "
                     + "by jobspec (%+), not numeric PID. The shared TERM site serves the "
                     + "reconnect check and stale-daemon cleanup before reinstalling (a launchd-"
                    + "spawned wikid from the previous bundle keeps the search-socket flock "
                    + "and every fresh daemon exits already-running). Targets are selected "
                    + "by exact process name (pgrep -x wikid) and each PID's executable "
                    + "path is re-verified via ps in the immediately preceding line; the "
                    + "only signalable match is this repository's own daemon binary, so a "
                    + "recycled PID could at worst terminate another instance of the same "
                    + "daemon — precisely the cleanup intent. TERM first, bounded wait, "
                    + "then KILL fallback"),

            // --- Owner-terminates-its-own-child, no numeric PID -------------
            // These call terminate() on a Process/client object the same code
            // created and still holds. The object identity is the authority,
            // so there is no PID-reuse window to close.
            .init(path: "Sources/WikiFSEngine/PdfExtractionService.swift",
                  primitive: .processTermination):
                (3, "owns the Process object it terminates and rejects invalid process IDs"),
            .init(path: "Sources/WikiFSEngine/ACPBackend.swift",
                  primitive: .processTermination):
                (4, "terminates a held ACP client object, not a PID. The fourth site "
                    + "is shutdown() (issue #1276): the process-level contract cached-"
                    + "backend owners call when retiring a summarizer snapshot — same "
                    + "object-identity authority as cancel(), reached after the lease "
                    + "gate proves no turn is in flight"),
            .init(path: "Sources/WikiFSEngine/ACPProviderModelProbe.swift",
                  primitive: .processTermination):
                (1, "terminates a held ACP client object, not a PID"),
            .init(path: "Sources/WikiFSEngine/ACPAdapterCandidateProbe.swift",
                  primitive: .processTermination):
                (1, "terminates a held ACP client object, not a PID. The candidate "
                    + "probe creates the client, launches the candidate through the "
                    + "typed sandboxed plan, and terminates it outside the timeout "
                    + "race on every exit path (initialize-only handshake)"),

            // --- Liveness probe only ----------------------------------------
            .init(path: "Sources/WikiFSEngine/ACPBackend.swift",
                  primitive: .posixSignal):
                (1, "kill(pid, 0) is a liveness probe and delivers no signal"),
            .init(path: "Sources/WikiFSCore/Extractor/ExtractorDirectoryAdmission.swift",
                  primitive: .posixSignal):
                (1, "kill(pid, 0) is a liveness probe and delivers no signal. It only "
                    + "decides whether an operation-session directory belongs to a dead "
                    + "process before cleanup; the current process is excluded first, and "
                    + "an EPERM result is treated as still-live so a PID owned by another "
                    + "user can never make a live session look stale"),

            .init(path: "scripts/paseo-archive-cleanup.sh", primitive: .shellSignal):
                (2, "WEAK, pre-existing: operator-run agent-archive cleanup. Selects "
                    + "PIDs by matching a ps snapshot, then does pid_is_alive followed "
                    + "by kill — check-then-signal, same class as #1051. It does skip "
                    + "self, PPID, and PID 1. Not on any build or test path; out of "
                    + "scope for this change"),

            // --- Tests ---------------------------------------------------------
            .init(path: "Tests/WikiFSTests/AsyncProcessRunnerTests.swift",
                  primitive: .posixSignal):
                (1, "guarded: the single kill sits inside signalDescendant, which "
                    + "#require-s the PID is > 1 and is neither this process nor its "
                    + "parent. The PID comes from waitForPIDFile, which polls until it "
                    + "parses a valid PID and throws on timeout — it never substitutes "
                    + "a sentinel. The child writes the file by atomic rename"),
            .init(path: "Tests/WikiFSAppTests/ACPTestProcessGroup.swift",
                  primitive: .posixSignal):
                (2, "guarded: the test pins the child group leader's PID, parent PID, "
                    + "and kernel start time before releasing the wrapper. Cleanup "
                    + "refuses a changed leader identity. The zero signal checks group "
                    + "liveness after leader exit; SIGKILL targets that pinned group"),
            .init(path: "Tests/WikiFSAppTests/ACPTestProcessGroupTests.swift",
                  primitive: .posixSignal):
                (2, "liveness probes only: zero signals check that the exact group "
                    + "created by ACPTestProcessGroup has ended after verified cleanup"),
            .init(path: "Sources/AppDaemonSmoke/main.swift",
                  primitive: .posixSignal):
                (2, "guarded: the signed smoke stops the launchd-spawned wikid "
                    + "daemon only after proc_pidpath proves the executable is "
                    + "wikid.xpc/Contents/MacOS/wikid and the kernel start time is "
                    + "observed (a raced respawn cannot inherit the identity); TERM "
                    + "lets the daemon run its own guarded teardown. The second call "
                    + "site is signal-zero liveness polling, no signal delivered"),

            // --- Developer app lifecycle, not test helpers -------------------
            // NOT a safety approval. These match by absolute installed-app path
            // to stop the developer's own app before reinstalling it.
            .init(path: "Makefile", primitive: .broadMatcher):
                (4, "WEAK, pre-existing: pkill -f against the absolute installed "
                    + "app/appex path in run/install targets. Appearance-based, but "
                    + "scoped to this developer's install path and never used to "
                    + "reap test helpers. The test-helper sweep was removed in #1051"),
        ]
    }

    /// Files whose text talks about process-control tools by name rather than
    /// invoking them. Excluded for the same reason `DebugLog.swift` is excluded
    /// from mutation testing: the match is the subject, not a call.
    private let excludedPaths: Set<String> = [
        // Asserts that pkill/killall/kill -0 do NOT appear in the watchdog.
        "scripts/tests/test-test-with-watchdog-process-control.sh",
        // This file. Its scanner fixtures are multi-line string literals, which
        // the per-line quote stripper cannot see as literals.
        "Tests/ProcessSignalSafetySeamTests/ProcessSignalSafetyAuditTests.swift",
    ]

    /// Primitives not inventoried under `Tests/`. Tests call `terminate()` on a
    /// `Process` they launched and still hold, so object identity is the
    /// authority and no numeric PID is involved. Every other primitive takes a
    /// PID or a pattern and is inventoried in tests exactly as in sources.
    private let primitivesExemptInTests: Set<Primitive> = [.processTermination]

    @Test func everyProcessControlCallSiteIsReviewed() throws {
        let discovered = try discoveredSites()
        let reviewed = self.reviewed

        let undocumented = discovered.keys.filter { reviewed[$0] == nil }.sorted { "\($0)" < "\($1)" }
        #expect(
            undocumented.isEmpty,
            """
            Unreviewed process-control call site(s):
            \(undocumented.map { "  - \($0) x\(discovered[$0] ?? 0)" }.joined(separator: "\n"))

            A numeric PID is never sufficient authority to signal (#1051). Either
            route this through ProcessSignalSafety / the watchdog verified-child
            boundary, or add it to `reviewed` with a rationale explaining why the
            target's identity is already proven.
            """)

        let stale = reviewed.keys.filter { discovered[$0] == nil }.sorted { "\($0)" < "\($1)" }
        #expect(
            stale.isEmpty,
            """
            Reviewed call site(s) no longer found — remove them from `reviewed`:
            \(stale.map { "  - \($0)" }.joined(separator: "\n"))
            """)

        for (site, expected) in reviewed {
            guard let actual = discovered[site] else { continue }
            #expect(
                actual == expected.count,
                """
                \(site): expected \(expected.count) occurrence(s), found \(actual).
                A process-control call was added or removed here. Re-read the
                rationale and update the count deliberately:
                  \(expected.rationale)
                """)
        }

        #expect(
            reviewed.values.allSatisfy { $0.rationale.isEmpty == false },
            "every reviewed call site needs a non-empty rationale")
    }

    /// The specific line that caused the #1051 incident must never come back.
    @Test func noSweepReapsTestHelpersByCommandLine() throws {
        let root = repositoryRoot()
        for relativePath in ["Makefile", "scripts/test-with-watchdog.sh",
                             "scripts/lib/test-watchdog-process-control.sh"] {
            let source = try String(
                contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
            let executable = strippingCommentsAndLiterals(source, path: relativePath)
            // Match on "testing-helper", not "swiftpm-testing-helper": the
            // original sweep wrote the pattern as `[s]wiftpm-testing-helper`
            // (the bracket trick that stops pkill matching its own command
            // line), which contains no "swiftpm-testing-helper" substring at
            // all. A naive check passes straight through the exact line that
            // caused the incident.
            #expect(
                executable.contains("testing-helper") == false,
                "\(relativePath) must not select the SwiftPM test helper by command line (#1051)")
        }
    }

    /// The watchdog must still be able to run a suite. The first attempt at this
    /// fix shipped a production observer that always failed, so the script hit
    /// its own refusal branch and exited 78 without running a single test.
    @Test func watchdogRemainsOperableAndVerifiesBeforeSignalling() throws {
        let root = repositoryRoot()
        let watchdog = try String(
            contentsOf: root.appendingPathComponent("scripts/test-with-watchdog.sh"),
            encoding: .utf8)

        #expect(watchdog.contains("swift test -v"), "watchdog must still launch the suite")
        #expect(
            watchdog.contains("watchdog_signal_job"),
            "watchdog must signal only through the jobspec boundary")
        // Comments stripped: this script documents the `kill -0` it removed.
        #expect(
            strippingCommentsAndLiterals(watchdog, path: "scripts/test-with-watchdog.sh")
                .contains("kill -0") == false,
            "kill -0 cannot distinguish a reused PID; use the job table instead")

        let boundary = try String(
            contentsOf: root.appendingPathComponent(
                "scripts/lib/test-watchdog-process-control.sh"),
            encoding: .utf8)
        let executableBoundary = strippingCommentsAndLiterals(
            boundary, path: "scripts/lib/test-watchdog-process-control.sh")

        // The signal must be addressed by jobspec. A `jobs -pr` snapshot proves
        // ownership only at snapshot time: bash can reap the job between the
        // check and a later numeric `kill`, after which the kernel may recycle
        // the number. Signalling `%N` makes the lookup and the signal one step.
        #expect(
            executableBoundary.contains("builtin kill \"-$signal_name\" \"$jobspec\""),
            "the only kill must be addressed by jobspec, not by PID")
        #expect(
            executableBoundary.contains("^%[0-9]+$"),
            "the jobspec must be validated so a numeric PID cannot reach kill")
        // No `kill` anywhere in the boundary may take a PID variable.
        for pidAddressedKill in ["kill \"-$signal_name\" \"$pid\"",
                                 "kill \"-$signal_name\" \"$processID\"",
                                 "kill -TERM \"$pid\"",
                                 "kill -KILL \"$pid\""] {
            #expect(
                executableBoundary.contains(pidAddressedKill) == false,
                "signalling a numeric PID reintroduces the check-then-signal race")
        }
    }

    /// A PID parsed with a sentinel fallback (`Int32(text) ?? -1`) must never
    /// sit in a file that sends POSIX signals. `kill(-1, sig)` signals every
    /// process the user owns and `kill(0, sig)` signals the whole process
    /// group, and both *succeed*, so a liveness `#expect` passes right before
    /// the kill. This is the 2026-09-25 incident.
    /// `Int32(…) ?? <n>`, `pid_t(…) ?? <n>`, or any `?? -1`.
    private static let sentinelPIDFallbackPattern =
        #"(\bInt32|\bpid_t)\s*\([^\n]*\)\s*\?\?\s*-?\d|\?\?\s*-1\b"#

    @Test func noSentinelPIDFallbackInFilesThatSignal() throws {
        let root = repositoryRoot()
        let sentinel = regex(Self.sentinelPIDFallbackPattern)
        let signalling = try discoveredSites().keys
            .filter { $0.primitive == .posixSignal }
            .map(\.path)

        for relativePath in Set(signalling).sorted() {
            let source = try String(
                contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
            let executable = strippingCommentsAndLiterals(source, path: relativePath)
            let matches = sentinel.numberOfMatches(
                in: executable, range: NSRange(executable.startIndex..., in: executable))
            #expect(
                matches == 0,
                """
                \(relativePath) sends POSIX signals and contains a sentinel numeric \
                fallback. Parse the PID or throw; never substitute -1 or 0.
                """)
        }
    }

    @Test func scannerFlagsSentinelPIDFallback() {
        let sentinel = regex(Self.sentinelPIDFallbackPattern)
        for line in ["return Int32(text) ?? -1", "let p = pid_t(s) ?? 0", "x ?? -1"] {
            #expect(sentinel.numberOfMatches(in: line, range: NSRange(line.startIndex..., in: line)) == 1, "\(line)")
        }
        for line in ["let n = count ?? 0", "guard let pid = Int32(text) else { throw e }"] {
            #expect(sentinel.numberOfMatches(in: line, range: NSRange(line.startIndex..., in: line)) == 0, "\(line)")
        }
    }

    @Test func processTerminationRequiresAValidProcessIdentifier() throws {
        let root = repositoryRoot()
        let expectedGuardCounts = [
            "Sources/WikiFSCore/Core/AsyncProcessRunner.swift": 1,
            "Sources/WikiFSEngine/PdfExtractionService.swift": 3,
        ]

        for (relativePath, expectedCount) in expectedGuardCounts {
            let source = try String(
                contentsOf: root.appendingPathComponent(relativePath),
                encoding: .utf8)
            let executable = strippingCommentsAndLiterals(source, path: relativePath)
            let guardCount = executable.components(separatedBy: "processIdentifier) != nil").count - 1

            #expect(
                guardCount == expectedCount,
                "every Process.terminate() in \(relativePath) must reject invalid process IDs")
        }
    }

    @Test func scannerIgnoresProcessControlTextInCommentsAndLiterals() {
        let swiftSource = """
        /// the watchdog kill(pgid) a stuck agent after cancel fails
        // process.terminate()
        DebugLog.agent("client.terminate()")
        client.terminate()
        """
        let counts = counted(swiftSource, path: "Fake.swift")
        #expect(counts[.processTermination] == 1)
        #expect(counts[.posixSignal] == nil)

        let shellSource = """
        # pkill -f something
        builtin kill -TERM "$pid"
        """
        let shellCounts = counted(shellSource, path: "fake.sh")
        #expect(shellCounts[.broadMatcher] == nil)
        #expect(shellCounts[.shellSignal] == 1)
    }

    @Test func scannerDoesNotMistakeSimilarIdentifiersForSignals() {
        let source = """
        overkill(value)
        self.killCount(3)
        kill(pid, SIGTERM)
        """
        let counts = counted(source, path: "Fake.swift")
        #expect(counts[.posixSignal] == 1)
    }

    // MARK: - Scanning

    private func discoveredSites() throws -> [Site: Int] {
        let root = repositoryRoot()
        var result: [Site: Int] = [:]

        for relativePath in try scannedSourceFiles(root: root) {
            let source = try String(
                contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
            for (primitive, count) in counted(source, path: relativePath) {
                if relativePath.hasPrefix("Tests/"), primitivesExemptInTests.contains(primitive) {
                    continue
                }
                result[Site(path: relativePath, primitive: primitive), default: 0] += count
            }
        }
        return result
    }

    private func counted(_ source: String, path: String) -> [Primitive: Int] {
        let executable = strippingCommentsAndLiterals(source, path: path)
        var counts: [Primitive: Int] = [:]
        for primitive in Primitive.allCases {
            let matches = regex(primitive.pattern).numberOfMatches(
                in: executable,
                range: NSRange(executable.startIndex..., in: executable))
            if matches > 0 { counts[primitive] = matches }
        }
        return counts
    }

    /// Blanks out comments so that documentation mentioning `kill` is not
    /// counted as a call site.
    ///
    /// Quoted spans are stripped for Swift/Obj-C only, where a `kill` mention is
    /// almost always a log message. Shell keeps its quotes, because shell passes
    /// real arguments in them — `kill "-$signal_name" "$pid"` is an invocation,
    /// not prose, and stripping quotes would hide it.
    private func strippingCommentsAndLiterals(_ source: String, path: String) -> String {
        let usesHashComments = path.hasSuffix(".sh") || path.hasSuffix("Makefile")
        var output: [String] = []

        for rawLine in source.components(separatedBy: .newlines) {
            var line = rawLine

            if usesHashComments {
                if let hash = line.firstIndex(of: "#") {
                    line = String(line[line.startIndex..<hash])
                }
                output.append(line)
                continue
            }

            if let slashes = line.range(of: "//") {
                line = String(line[line.startIndex..<slashes.lowerBound])
            }
            output.append(removingQuotedSpans(line))
        }
        return output.joined(separator: "\n")
    }

    private func removingQuotedSpans(_ line: String) -> String {
        var result = ""
        var insideQuotes = false
        var previous: Character?

        for character in line {
            if character == "\"", previous != "\\" {
                insideQuotes.toggle()
                previous = character
                continue
            }
            if insideQuotes == false { result.append(character) }
            previous = character
        }
        return result
    }

    private func scannedSourceFiles(root: URL) throws -> [String] {
        var paths: [String] = ["Makefile"]

        for directory in ["Sources", "scripts", "Tests"] {
            let base = root.appendingPathComponent(directory)
            guard let enumerator = FileManager.default.enumerator(
                at: base,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles])
            else { continue }

            for case let url as URL in enumerator {
                let isRegularFile = try url.resourceValues(
                    forKeys: [.isRegularFileKey]).isRegularFile ?? false
                guard isRegularFile else { continue }
                guard ["swift", "m", "mm", "sh"].contains(url.pathExtension) else { continue }

                let relativePath = url.path.replacingOccurrences(
                    of: root.path + "/", with: "")
                guard excludedPaths.contains(relativePath) == false else { continue }
                // Build products, vendored dependencies, and checkouts are not ours.
                guard relativePath.contains("/.build/") == false else { continue }
                paths.append(relativePath)
            }
        }
        return paths.sorted()
    }

    private func regex(_ pattern: String) -> NSRegularExpression {
        // Patterns are compile-time constants in this file.
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern)
    }

    private func repositoryRoot() -> URL {
        // This file lives at Tests/ProcessSignalSafetySeamTests/<file>.swift.
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
