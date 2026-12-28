#if canImport(WikiFSEngine)
import Foundation
import Testing

@Suite("Queue assembly source contracts", .timeLimit(.minutes(1)))
struct QueueAssemblyContractTests {
    @Test("app and daemon assembly contain no mutable emit boxes or installation tasks")
    func removedEmitBoxesAndAssignmentsAreAbsent() throws {
        let root = repositoryRoot()
        let paths = [
            "Sources/WikiFS/Window/WikiFSApp.swift",
            "Sources/WikiFS/Queue/QueueActivityTracker.swift",
            "Sources/wikid/WikiDaemon.swift",
        ]
        let source = try paths.map { path in
            try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        }.joined(separator: "\n")
        let forbidden = [
            "ProgressEmitBox",
            "TranscriptEmitBox",
            "UsageEmitBox",
            "LiveUsageEmitBox",
            "LogPathsEmitBox",
            "PendingPermissionEmitBox",
            "DaemonEmitBox",
            ".emit = await",
            ".install(await",
        ]

        for pattern in forbidden {
            #expect(!source.contains(pattern), "Found obsolete queue callback cycle: \(pattern)")
        }
    }

    @Test("every daemon queue verb routes through the queue host admission")
    func daemonQueueSelectorsUseHostAdmission() throws {
        let root = repositoryRoot()
        let workloadSource = try String(
            contentsOf: root.appendingPathComponent("Sources/wikid/main.swift"),
            encoding: .utf8)
        // The shared queue verb handlers (XPC liveness read + domain socket):
        // the macOS enum body between its declaration and the engine-less
        // `#else` fallback.
        let workloadStart = try #require(
            workloadSource.range(of: "enum DaemonQueueWorkload {"))
        let workloadEnd = try #require(
            workloadSource.range(of: "    }\n}\n#else", range: workloadStart.upperBound..<workloadSource.endIndex))
        let body = String(workloadSource[workloadStart.upperBound..<workloadEnd.lowerBound])

        // Each verb performs through DaemonQueueHost (never a raw store path).
        for verb in ["static func queueSnapshot(daemon: WikiDaemon)",
                     "static func enqueueItem(daemon: WikiDaemon, request: Data)",
                     "static func laneControl("] {
            #expect(
                body.contains(verb),
                "queue verb missing from DaemonQueueWorkload: \(verb)")
        }
        let performCount = body.matches(of: /performQueueOperation/).count
        #expect(
            performCount >= 3,
            "each queue verb must admit through DaemonQueueHost; found \(performCount)")
        // The shared failure path stamps the daemon's ownership status.
        #expect(body.contains("queueHostStatus"))
        // The gRPC handlers reach the same admission through the daemon.
        #expect(workloadSource.contains("daemon.performQueueOperation"))
        #expect(workloadSource.contains("daemon.queueHostStatus"))
        #expect(workloadSource.contains("daemon.relinquishQueue"))
    }

    @Test("the daemon is the only queue construction root; the app keeps the hot-swap client")
    func constructionRootsInjectReadyChannel() throws {
        let root = repositoryRoot()
        let app = try String(
            contentsOf: root.appendingPathComponent("Sources/WikiFS/Window/WikiFSApp.swift"),
            encoding: .utf8)
        let composition = try String(
            contentsOf: root.appendingPathComponent("Sources/WikiFS/Renderer/RendererCompositionOwner.swift"),
            encoding: .utf8)
        let daemon = try String(
            contentsOf: root.appendingPathComponent("Sources/wikid/WikiDaemon.swift"),
            encoding: .utf8)

        // Phase 4 (plans/daemon-only-access.md): the app never assembles a
        // local queue engine — neither the app root nor the app composition
        // constructs the local runtime factory. The daemon is the sole
        // construction root.
        #expect(!app.contains("QueueRuntimeFactory("))
        #expect(!composition.contains("QueueRuntimeFactory("))
        #expect(app.contains("let queueEngine = runtimeController.client"))
        #expect(!app.contains("QueueWorkerOutputChannel(store:"))
        #expect(daemon.contains("let outputChannel = QueueWorkerOutputChannel(store: queueStore)"))
        #expect(daemon.contains("outputChannel: outputChannel"))
    }
}

private func functionSource(named name: String, in source: String) -> String? {
    let markers = ["    func \(name)(", "    private func \(name)("]
    guard let start = markers.compactMap({ source.range(of: $0)?.lowerBound }).min() else {
        return nil
    }
    let suffix = source[start...]
    let nextPublic = suffix.dropFirst().range(of: "\n    func ")?.lowerBound
    let nextPrivate = suffix.dropFirst().range(of: "\n    private func ")?.lowerBound
    let end = [nextPublic, nextPrivate].compactMap { $0 }.min() ?? source.endIndex
    return String(source[start..<end])
}

private func repositoryRoot() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}
#endif
