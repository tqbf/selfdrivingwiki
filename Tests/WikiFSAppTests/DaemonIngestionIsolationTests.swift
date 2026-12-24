#if os(macOS)
import Foundation
import Testing
import ACPModel
@testable import WikiFSCore
@testable import WikiFSEngine
@testable import wikid

@Suite(.serialized, .timeLimit(.minutes(5)))
struct DaemonIngestionIsolationTests {
    enum Outcome: CaseIterable { case success, failedTurn, cancelled }

    private struct Script: Sendable {
        let store: GRDBWikiStore
        let source: SourceID
        let originalIndex: String
        let outcome: Outcome
        let titles = (1...5).map { "Isolation page \($0)" }
        let index = "# Isolation index"

        func backend() -> FakeAgentBackend {
            var planner = FakeSessionBehavior()
            planner.onStart = { profile in
                let context = try #require(profile.runContext)
                let path = try #require(context.stagedSourcePaths.first)
                let pages = titles.map {
                    ACPIngestPageAssignment(title: $0, sourceFile: URL(fileURLWithPath: path).lastPathComponent,
                                            sourceRanges: "1-600", outline: $0)
                }
                let plan = ACPIngestPlan(pages: pages, sourceIDs: [source.rawValue])
                try JSONEncoder().encode(plan).write(to: context.scratchDirectory.appendingPathComponent("plan.json"))
            }
            var executor = FakeSessionBehavior()
            if outcome == .failedTurn {
                executor.events = [.turnFailed(reason: .stalled(idleSeconds: 60)), .messageStop]
            }
            executor.onStart = { profile in
                let context = try #require(profile.runContext)
                let workspace = try #require(context.workspaceID)
                for (offset, title) in titles.enumerated() {
                    try await write(context, ["page", "add", "--title", title, "--create-only",
                                              "--source", "\(source.rawValue):primary"], body: "# \(title)")
                    let count = try store.workspaceRefs(workspaceID: workspace).count
                    #expect(count == offset + 1)
                    if outcome == .failedTurn && count == 2 { break }
                }
            }
            var finalizer = FakeSessionBehavior()
            finalizer.onStart = { profile in
                guard outcome != .failedTurn else { return }
                try await write(try #require(profile.runContext), ["index", "set"], body: index)
                if outcome == .cancelled { withUnsafeCurrentTask { $0?.cancel() } }
            }
            return FakeAgentBackend(behaviors: [planner, executor, finalizer])
        }

        private func write(_ context: AgentRunContext, _ arguments: [String], body: String) async throws {
            let cli = AgentSandboxProcessTests()
            let file = context.scratchDirectory.appendingPathComponent("body.md")
            try Data(body.utf8).write(to: file)
            _ = try #require(context.scopedRun != nil)
            var environment = context.protectedEnvironment
            environment["WIKI_APP_GROUP_ID"] = "group.test.ingestion"
            let result = try await cli.run(executablePath: cli.wikictlPath(),
                                           arguments: arguments + ["--body-file", file.path], environment: environment)
            try #require(result.status == 0, "\(arguments): \(result.errorText)")
            try checkMain(published: false)
        }

        func checkMain(published: Bool) throws {
            for title in titles {
                let visible = try store.resolveTitleToID(title) != nil
                #expect(visible == published, "\(title)")
            }
            #expect(try store.getWikiIndex().body == (published ? index : originalIndex))
            #expect(try store.markedSourceIDs().contains(source.rawValue) == published)
        }
    }

    @Test(arguments: Outcome.allCases)
    func scopedIngestion(_ outcome: Outcome) async throws {
        let fixture = try AgentSandboxProcessTests.Fixture(containerLocation: .tempRoot)
        defer { fixture.cleanup() }
        try fixture.startDaemon()
        let container = fixture.container
        let manager = try DaemonScopedRunLeaseManager(broker: #require(fixture.runBroker), containerDirectory: container)
        let store = fixture.storeA
        let wiki = fixture.wikiA.id
        // Exceed the single-turn threshold to exercise all three phases.
        let source = try store.addSource(filename: "Fixture.md", data: Data(String(repeating: "# Fixture\n", count: 600).utf8))
        let script = Script(store: store, source: source.id, originalIndex: try store.getWikiIndex().body, outcome: outcome)
        let backend = script.backend()
        let agent = AgentProvider(id: ProviderID(rawValue: "fake-acp"), label: "Fixture", command: ["/usr/bin/true"],
                                  enabled: true, isDefault: true)
        let config = AgentProvidersConfig(providers: [agent], selectedModelIds: ["fake-acp": ModelID(rawValue: "fixture")])
        try config.save(to: container)
        let factory = LauncherFactory { _ in
            let launcher = AgentLauncher()
            launcher.resolveBackend = { _, _, _, _ in backend }
            launcher.acpCredentialStore = InMemoryACPCredentialStore()
            launcher.resolveSelectedProvider = { agent }
            launcher.resolveProvidersContainerDirectory = { container }
            launcher.containerDirectory = container
            launcher.scopedRunLeaseManager = manager
            launcher.makeQuotaFallbackCoordinator = {
                QuotaFallbackCoordinator(quotaStateURL: container.appendingPathComponent("quota-state.json"))
            }
            return LauncherPair(gate: GenerationGate(laneLimits: [.ingest: 1]), launcher: launcher)
        }
        let provider = DaemonQueueIngestionProvider(
            containerDirectory: container, storeResolver: { $0 == wiki ? store : nil },
            launcherFactoryResolver: { _ in factory }, queueStore: try QueueStore(databaseURL: fixture.queueDatabase),
            resolveSelectedProvider: { agent }, resolveProviderConfig: { config },
            providerServices: UnavailableAgentProviderServices())
        let attempt = QueueAttemptID(itemID: .init(rawValue: "fixture"), attempt: 0)
        let interrupted = try store.beginIngestionWorkspace(for: attempt, sources: [.init(source)], replacing: nil)
        _ = try await store.workspaceWritePage(workspaceID: interrupted, pageID: .init(rawValue: ULID.generate()),
                                         title: "Interrupted", body: "partial work")
        // Keep cancellation local to the worker, not the test task.
        let worker = Task {
            try await provider.runIngestion(wikiID: wiki, sourceIDs: [source.id],
                                            attemptID: attempt,
                                            onProgress: { _ in }, onTranscript: nil, onUsage: nil, onLiveUsage: nil,
                                            onLogPaths: nil, onPendingPermission: nil, onReport: nil)
        }
        do {
            try await worker.value
            #expect(outcome == .success)
        } catch is CancellationError {
            #expect(outcome == .cancelled)
        } catch {
            #expect(outcome == .failedTurn, "\(error)")
        }
        let profiles = await backend.startedProfiles
        let workspace = try #require(profiles.first?.runContext?.workspaceID)
        #expect(try store.workspaceSummary(id: interrupted)?.status == .abandoned)
        #expect(try store.resolveTitleToID("Interrupted") == nil)
        let linked = try store.ingestionWorkspace(for: attempt.itemID)
        #expect(linked?.id == (outcome == .cancelled ? nil : workspace))
        #expect(profiles.allSatisfy { $0.runContext?.workspaceID == workspace })
        #expect(await backend.sendCount == 3)
        #expect(try store.workspaceSummary(id: workspace)?.status == (outcome == .success ? .merged : .abandoned))
        try script.checkMain(published: outcome == .success)
    }
}
#endif
