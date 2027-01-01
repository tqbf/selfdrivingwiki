#if os(macOS)
import ACPModel
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import Testing
@testable import WikiFSCore
@testable import WikiFSEngine
@testable import wikid
import WikiAPIContract
import WikiAPIGRPC
import WikiDaemonGRPC
import WikiDaemonGRPCContract

/// The `wiki.api.v1` restart-recovery conformance scenarios
/// (plans/application-protocol-v1.md, the restart-recovery table and the
/// scenario rows). Two fixture tiers, both real-path:
///
/// * `Fixture` — the store/engine tier: reopens the real store and restarts
///   the real `DaemonQueueIngestionProvider` + `QueueEngine` path. Crash
///   windows are staged because a test cannot SIGKILL itself, but every
///   post-restart observation flows through the code the daemon runs at
///   startup.
/// * `RpcFixture` — the live-socket tier: the real `WikiApiJobOperations`
///   adapter behind `DaemonGRPCListener` (real SubmitJob/CancelJob/ListJobs/
///   GetJob/ListJobChanges/ReadContent RPCs, two independently admitted
///   sessions), over the same stores, with the REAL `QueueEngine` dispatching
///   the REAL `DaemonQueueIngestionProvider` whose agent is the scripted
///   `FakeAgentBackend` — the full ingestion (staging, workspace, merge,
///   publication record) runs as production runs it.
@Suite("WikiApi conformance restart", .serialized, .timeLimit(.minutes(6)))
struct WikiApiConformanceRestartTests {

    // MARK: - Store/engine fixture

    private struct Fixture {
        let directory: URL
        let wiki = WikiDescriptor.make(displayName: "Restart")

        var database: URL { directory.appendingPathComponent(wiki.dbFileName) }
        var queueDatabase: URL { directory.appendingPathComponent("queue.sqlite") }

        static func make() throws -> Fixture {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return Fixture(directory: directory)
        }

        func remove() {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Could not remove fixture: \(error)") }
        }

        func openStore() throws -> GRDBWikiStore {
            try GRDBWikiStore(databaseURL: database)
        }

        func openQueue() throws -> QueueStore {
            try QueueStore(databaseURL: queueDatabase)
        }

        func sourceSummary(_ store: GRDBWikiStore) throws -> SourceSummary {
            try #require(try store.listSources().first)
        }

        /// The daemon's ingestion provider with no agent runtime: a
        /// re-dispatch that reaches the launcher seam fails with
        /// `spawnFailed`, which is also the provider's own pre-merge
        /// stop-fact path. Recovery paths that must not re-run the agent
        /// (the merged resume, the merge-only republish) complete without
        /// ever reaching this seam.
        func makeProvider(store: GRDBWikiStore, queue: QueueStore) -> DaemonQueueIngestionProvider {
            let config = AgentProvidersConfig(providers: [])
            return DaemonQueueIngestionProvider(
                containerDirectory: directory, storeResolver: { _ in store },
                launcherFactoryResolver: { _ in
                    throw QueueIngestionError.spawnFailed("Fixture has no agent runtime")
                }, queueStore: queue, resolveSelectedProvider: { config.selectedProvider() },
                resolveProviderConfig: { config }, providerServices: UnavailableAgentProviderServices())
        }

        func makeEngine(queue: QueueStore, provider: DaemonQueueIngestionProvider) -> QueueEngine {
            let factory = QueueIngestionWorkerFactory(
                provider: provider, emitProgress: { _, _ in }, emitTranscript: { _, _ in },
                emitUsage: { _, _ in }, emitLiveUsage: { _, _ in }, emitLogPaths: { _, _, _ in },
                emitPendingPermission: { _, _ in })
            return QueueEngine(store: queue, workerFactory: factory)
        }

        /// Add one source and, optionally, its committed conversion result
        /// (the real conversion write the store records for the source).
        func addSource(
            _ store: GRDBWikiStore, bytes: String, converted: String? = nil
        ) throws -> SourceID {
            let source = try store.addSource(filename: "source.md", data: Data(bytes.utf8))
            if let converted {
                _ = try store.appendProcessedMarkdown(
                    sourceID: source.id, content: converted, origin: .source, note: "converted")
            }
            return source.id
        }

        /// Stage an ingestion item claimed by a worker whose run was killed:
        /// the item and its job are RUNNING (the stage's stale marker).
        func enqueueRunningIngestion(_ queue: QueueStore, source: SourceID) throws -> QueueItem {
            let item = try queue.enqueue(QueueItemRequest(
                queue: .ingestion, wikiID: wiki.id,
                payload: QueueItemPayload(sourceIDs: [source])))
            try queue.markRunning(id: item.id, providerID: ProviderID(rawValue: "fixture"))
            return item
        }
    }

    // MARK: - Assertion helpers

    /// Bounded wait for a terminal item state after a live restart — never
    /// blocks the cooperative pool past the deadline. Tests that expect the
    /// run to SUCCEED check the job state themselves; a failed settlement is
    /// a legitimate outcome for several recovery windows.
    private func waitForTerminal(_ engine: QueueEngine, item: QueueItem) async {
        _ = await engine.waitForCompletion(of: item.id, deadline: .seconds(10))
    }

    /// The publication records on the job's change log: the succeeded rows
    /// whose detail carries the committed targets — exactly the rows the
    /// store's own publication-proof query reads and `ListJobChanges`
    /// serves.
    private func publicationRecords(_ queue: QueueStore, jobID: JobID) throws -> [JobChangeRecord] {
        try queue.jobChanges(jobID: jobID).filter { $0.state == .succeeded && $0.detail != nil }
    }

    private func allPageTargets(_ queue: QueueStore, jobID: JobID) throws -> [PageID] {
        try queue.jobChanges(jobID: jobID).map { try $0.pageTargets() }.flatMap { $0 }
    }

    // MARK: - U28 (:784) — audited COVERED, kept

    @Test("U28 restart after cancellation won but before its bookkeeping completes: CANCELLED, no committed changes")
    func restartAfterCancellationWonBeforeBookkeepingEndsCancelled() async throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let store = try fixture.openStore()
        let queue = try fixture.openQueue()
        let source = try fixture.addSource(store, bytes: "input", converted: "converted")
        let item = try fixture.enqueueRunningIngestion(queue, source: source)
        let jobID = try #require(item.jobID)
        // The cancellation won (the job is CANCELLING) and the attempt is
        // proven not committed (the provider's stop-fact); the settle never
        // ran — the crash ate the bookkeeping.
        try queue.markCancelled(id: item.id)
        #expect(try queue.job(for: jobID)?.state == .cancelling)
        DaemonQueueIngestionProvider.recordStoppedBeforePublication(
            queueStore: queue, queueItemID: item.id)

        let reopened = try fixture.openQueue()
        let provider = fixture.makeProvider(store: store, queue: reopened)
        let engine = fixture.makeEngine(queue: reopened, provider: provider)
        await engine.start()

        #expect(try reopened.job(for: jobID)?.state == .cancelled)
        #expect(try reopened.jobChanges(jobID: jobID).last?.state == .cancelled)
        #expect(try publicationRecords(reopened, jobID: jobID).isEmpty)
        #expect(try allPageTargets(reopened, jobID: jobID).isEmpty)
        // Committed source and Markdown stay readable; nothing was published.
        #expect(try store.sourceContent(id: source) == Data("input".utf8))
        #expect(try store.processedMarkdownHead(sourceID: source)?.content == "converted")
        #expect(try store.resolveTitleToID("Anything") == nil)
        _ = await engine.shutdownForHandoff()
    }

    // MARK: - U29 (:785) — audited COVERED, kept

    @Test("U29 restart after a queued cancel, and after a cancel during a running stage before publication")
    func restartAfterCancellationsBeforePublicationStaysCancelled() async throws {
        // Arm A — a queued job was cancelled: the settled CANCELLED survives
        // the restart untouched, with zero page versions.
        do {
            let fixture = try Fixture.make()
            defer { fixture.remove() }
            let store = try fixture.openStore()
            let queue = try fixture.openQueue()
            let source = try fixture.addSource(store, bytes: "queued-input", converted: "queued-md")
            let item = try queue.enqueue(QueueItemRequest(
                queue: .ingestion, wikiID: fixture.wiki.id,
                payload: QueueItemPayload(sourceIDs: [source])))
            let jobID = try #require(item.jobID)
            try queue.markCancelled(id: item.id)
            #expect(try queue.job(for: jobID)?.state == .cancelled)

            let reopened = try fixture.openQueue()
            let provider = fixture.makeProvider(store: store, queue: reopened)
            let engine = fixture.makeEngine(queue: reopened, provider: provider)
            await engine.start()

            #expect(try reopened.job(for: jobID)?.state == .cancelled)
            #expect(try publicationRecords(reopened, jobID: jobID).isEmpty)
            #expect(try store.sourceContent(id: source) == Data("queued-input".utf8))
            #expect(try store.processedMarkdownHead(sourceID: source)?.content == "queued-md")
            #expect(try store.resolveTitleToID("Anything") == nil)
            _ = await engine.shutdownForHandoff()
        }

        // Arm B — a cancel was recorded during a running stage, before
        // publication: recovery closes CANCELLED; no page versions exist and
        // the committed source and Markdown stay readable.
        do {
            let fixture = try Fixture.make()
            defer { fixture.remove() }
            let store = try fixture.openStore()
            let queue = try fixture.openQueue()
            let source = try fixture.addSource(store, bytes: "running-input", converted: "running-md")
            let item = try fixture.enqueueRunningIngestion(queue, source: source)
            let jobID = try #require(item.jobID)
            try queue.markCancelled(id: item.id)
            DaemonQueueIngestionProvider.recordStoppedBeforePublication(
                queueStore: queue, queueItemID: item.id)

            let reopened = try fixture.openQueue()
            let provider = fixture.makeProvider(store: store, queue: reopened)
            let engine = fixture.makeEngine(queue: reopened, provider: provider)
            await engine.start()

            #expect(try reopened.job(for: jobID)?.state == .cancelled)
            #expect(try reopened.jobChanges(jobID: jobID).last?.state == .cancelled)
            #expect(try publicationRecords(reopened, jobID: jobID).isEmpty)
            #expect(try store.sourceContent(id: source) == Data("running-input".utf8))
            #expect(try store.processedMarkdownHead(sourceID: source)?.content == "running-md")
            #expect(try store.resolveTitleToID("Anything") == nil)
            _ = await engine.shutdownForHandoff()
        }
    }

    // MARK: - U30 (:786) — audited COVERED, kept

    @Test("U30 restart after the conflict state is stored: the job stays AWAITING_INPUT and nothing publishes until the last conflict is resolved")
    func restartAfterConflictStateStoredStaysAwaitingInput() async throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let store = try fixture.openStore()
        let queue = try fixture.openQueue()
        let (_, jobID, workspace, pageIDs) = try stageConflictedIngestion(fixture, store: store, queue: queue)
        var mainHeads: [PageID: PageVersionID] = [:]
        for pageID in pageIDs {
            mainHeads[pageID] = try store.pageHeadVersionID(pageID: pageID)
        }
        #expect(try queue.job(for: jobID)?.state == .awaitingInput)
        #expect(try queue.jobConflicts(jobID: jobID, status: .unresolved).count == 2)

        let reopened = try fixture.openQueue()
        let provider = fixture.makeProvider(store: store, queue: reopened)
        let engine = fixture.makeEngine(queue: reopened, provider: provider)
        await engine.start()

        // AWAITING_INPUT is settled: the restart leaves it exactly as it
        // was, and nothing publishes.
        #expect(try reopened.job(for: jobID)?.state == .awaitingInput)
        #expect(try reopened.jobConflicts(jobID: jobID, status: .unresolved).count == 2)
        #expect(try publicationRecords(reopened, jobID: jobID).isEmpty)
        for (pageID, head) in mainHeads {
            #expect(try store.pageHeadVersionID(pageID: pageID) == head)
        }

        // Resolving one of the two conflicts still publishes nothing: the
        // store refuses the republish merge until the last conflict is
        // resolved, and the job stays AWAITING_INPUT.
        let pageReview = try #require(
            try store.workspaceConflictReviews(workspaceID: workspace).first { $0.pageID != nil })
        try store.resolveWorkspaceConflict(
            workspaceID: workspace, pageID: pageReview.pageID,
            body: pageReview.proposed, revision: pageReview.revision)
        _ = try reopened.resolveJobConflicts(jobID: jobID, targetPageID: pageReview.pageID)
        #expect(throws: (any Error).self) {
            _ = try store.workspaceRetryMergeRecordingVersions(workspaceID: workspace)
        }
        #expect(try store.workspaceSummary(id: workspace)?.status == .conflicted)
        #expect(try reopened.job(for: jobID)?.state == .awaitingInput)
        #expect(try publicationRecords(reopened, jobID: jobID).isEmpty)
        for (pageID, head) in mainHeads {
            #expect(try store.pageHeadVersionID(pageID: pageID) == head)
        }
        _ = await engine.shutdownForHandoff()
    }

    // MARK: - U32 (:788) — audited COVERED, kept

    @Test("U32 publication committed while ingestion still marked RUNNING, then a restart: SUCCEEDED, ingestion not resumed, nothing publishes again")
    func publicationCommittedBeforeRestartSucceedsWithoutPublishingAgain() async throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let store = try fixture.openStore()
        let queue = try fixture.openQueue()
        let source = try fixture.addSource(store, bytes: "input")
        let item = try fixture.enqueueRunningIngestion(queue, source: source)
        let jobID = try #require(item.jobID)
        let workspace = try store.beginIngestionWorkspace(
            for: QueueAttemptID(itemID: item.id, attempt: item.attempt),
            sources: [.init(try fixture.sourceSummary(store))], replacing: nil)
        let original = try store.getWikiIndex().body
        try store.setWorkspaceIndexBody(workspaceID: workspace, indexBody: "agent", indexBaseVersion: original)
        _ = try store.stageWorkspacePage(
            workspaceID: workspace, pageID: PageID(rawValue: ULID.generate()),
            title: "Published", body: "content",
            author: nil, provenance: [], expectation: .unrestricted)
        let merged = try DaemonQueueIngestionProvider.publishIngestion(in: store, workspaceID: workspace) {}
        DaemonQueueIngestionProvider.recordIngestionPublication(
            store: store, queueStore: queue, queueItemID: item.id, outcome: merged)
        // Crash window: the publication committed and is on the ledger, but
        // the item is still marked RUNNING and ingestion was never marked
        // complete.
        let pageID = try #require(try store.resolveTitleToID("Published"))
        let versionBeforeRestart = try #require(try store.pageHeadVersionID(pageID: pageID))
        #expect(try store.markedSourceIDs().isEmpty)

        let reopened = try fixture.openQueue()
        let provider = fixture.makeProvider(store: store, queue: reopened)
        let engine = fixture.makeEngine(queue: reopened, provider: provider)
        await engine.start()
        await waitForTerminal(engine, item: item)

        // The job row across the restart: SUCCEEDED.
        #expect(try reopened.job(for: jobID)?.state == .succeeded)
        // Ingestion completed exactly once (the source is marked), nothing
        // published again: the page kept its committed version and the
        // ledger still carries exactly one publication record.
        #expect(try store.markedSourceIDs() == [source.rawValue])
        #expect(try store.pageHeadVersionID(pageID: pageID) == versionBeforeRestart)
        #expect(try publicationRecords(reopened, jobID: jobID).count == 1)
        #expect(try allPageTargets(reopened, jobID: jobID).count == 1)
        #expect(try store.getWikiIndex().body == "agent")
        _ = await engine.shutdownForHandoff()
    }

    // MARK: - U37 (:793) — audited COVERED, kept

    @Test("U37 restart during ingestion before publication with no proven checkpoint: NEEDS_REVIEW, nothing published")
    func restartWithoutProvenCheckpointComposesNeedsReview() async throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let store = try fixture.openStore()
        let queue = try fixture.openQueue()
        let source = try fixture.addSource(store, bytes: "input")
        let item = try fixture.enqueueRunningIngestion(queue, source: source)
        let jobID = try #require(item.jobID)
        let attempt = QueueAttemptID(itemID: item.id, attempt: item.attempt)
        let workspace = try store.beginIngestionWorkspace(
            for: attempt, sources: [.init(try fixture.sourceSummary(store))], replacing: nil)
        try store.abandonWorkspace(id: workspace)
        // No proven checkpoint: the abandoned proposal at the current
        // attempt cannot be resumed.

        let provider = fixture.makeProvider(store: store, queue: queue)
        let engine = fixture.makeEngine(queue: queue, provider: provider)
        await engine.start()
        await waitForTerminal(engine, item: item)

        // The engine ends the item .failed; the recovery verdict composes
        // into the ledger's NEEDS_REVIEW — the mirror cannot overwrite it.
        #expect(try queue.job(for: jobID)?.state == .needsReview)
        let settled = try #require(try queue.getItem(item.id))
        #expect(settled.state == .failed)
        #expect(try store.ingestionWorkspace(for: item.id)?.status == .abandoned)
        // Nothing is published.
        #expect(try publicationRecords(queue, jobID: jobID).isEmpty)
        #expect(try store.resolveTitleToID("Anything") == nil)
        _ = await engine.shutdownForHandoff()
    }

    // MARK: - U5 (:761) — live-socket repair

    /// The phone submitted a convert job, the conversion committed, and the
    /// server restarted. A SECOND admitted session — the browser, which
    /// never saw the phone's IDs — discovers the job and its conversion
    /// through the real RPCs; recovery closed the job SUCCEEDED (the
    /// proven-conversion close), and no page was published, twice or at all.
    @Test("U5 disconnect the phone, restart after conversion: a browser discovers the job, one conversion result, no duplicate page changes")
    func restartAfterConversionIsDiscoveredByABrowser() async throws {
        let rpc = try await RpcFixture.make(agentRuns: false, engineRuns: false)
        defer { Task { await rpc.stop(); rpc.sandbox.cleanup() } }
        let phone = try rpc.client.bearer(connectionID: "phone-session")
        let browser = try rpc.client.bearer(connectionID: "browser-session")

        // The phone submits (real SubmitJob RPC); the stage marker is left
        // RUNNING and the conversion commits through the REAL conversion
        // path — the store's extraction persistence plus the attempt report
        // carrying the created-version reference.
        let submitted = try await rpc.client.submitInline(
            wikiID: rpc.wikiID, submissionID: "01JU5SUBMISSION000000000001",
            data: Data("phone submission".utf8), convert: true, bearer: phone)
        let jobID = JobID(rawValue: submitted.job.jobID.value)
        let item = try #require(try rpc.queue.item(forJobID: jobID))
        try rpc.queue.markRunning(id: item.id, providerID: ProviderID(rawValue: "restart-fixture"))
        let sourceID = try #require(rpc.sources.first())
        try Self.commitConversion(queue: rpc.queue, wiki: rpc.wiki, item: item, sourceID: sourceID)
        let conversionVersion = try #require(try rpc.wiki.processedMarkdownHead(sourceID: sourceID))
        #expect(try rpc.wiki.processedMarkdownHistory(sourceID: sourceID).count == 1)

        // Restart the server: the real startup sequence (reset the stage
        // markers, run recovery, dispatch). Recovery row 5 closes the job
        // SUCCEEDED — the final stage is proven complete by the report's
        // created-version reference — so the outcome this fixture asserts is
        // SUCCEEDED, not NEEDS_REVIEW.
        let restarted = try await rpc.restart(engineRuns: true)
        #expect(try restarted.queue.item(forJobID: jobID)?.state == .completed)

        // The browser discovers the job by its wiki — no ID was copied —
        // through the real ListJobs RPC on its own admitted session.
        let listing = try await rpc.client.listJobs(wikiID: rpc.wikiID, bearer: browser)
        #expect(listing.jobs.count == 1)
        #expect(listing.jobs.first?.jobID.value == jobID.rawValue)

        // GetJob on the discovered id: the job's outcome is SUCCEEDED.
        let job = try await rpc.client.getJob(
            wikiID: rpc.wikiID, jobID: jobID.rawValue, bearer: browser)
        #expect(job.job.state == .succeeded)

        // One conversion result: the conversion product reads back through
        // the real ReadContent RPC, and the store holds exactly one
        // Markdown version — the restart repeated nothing.
        let markdown = try await rpc.client.readSourceMarkdown(
            wikiID: rpc.wikiID, sourceID: sourceID.rawValue, bearer: browser)
        #expect(markdown.data == Data(conversionVersion.content.utf8))
        #expect(try restarted.wiki.processedMarkdownHistory(sourceID: sourceID).count == 1)

        // No duplicate page changes: ListJobChanges carries no page target
        // and no publication record — a convert job publishes no pages, and
        // nothing was published twice.
        let changes = try await rpc.client.listJobChanges(
            wikiID: rpc.wikiID, jobID: jobID.rawValue, bearer: browser)
        #expect(changes.changes.isEmpty)
        #expect(try publicationRecords(restarted.queue, jobID: jobID).isEmpty)
        _ = await restarted.engine.shutdownForHandoff()
    }

    // MARK: - U8 (:764) — cancel and restart during publication

    /// Arm 1 — a cancel recorded DURING publication: the agent's proposal is
    /// final, the stage marker still RUNNING, the merge pending. The real
    /// CancelJob RPC lands while publication is in progress; publication
    /// wins, and ListJobChanges (the real RPC) shows all five — never a
    /// partial count.
    @Test("U8 cancel during publication of five pages: ListJobChanges shows all five or none, never partial")
    func cancelDuringPublicationShowsAllFiveOrNone() async throws {
        let rpc = try await RpcFixture.make(agentRuns: true, engineRuns: false)
        defer { Task { await rpc.stop(); rpc.sandbox.cleanup() } }
        let bearer = try rpc.client.bearer(connectionID: "u8-cancel")
        let submitted = try await rpc.client.submitInline(
            wikiID: rpc.wikiID, submissionID: "01JU8SUBMISSION000000000001",
            data: Data(String(repeating: "# U8 cancel arm\n", count: 600).utf8),
            convert: false, bearer: bearer)
        let jobID = JobID(rawValue: submitted.job.jobID.value)
        rpc.cancelBox.arm(client: rpc.client, wikiID: rpc.wikiID, jobID: jobID.rawValue, bearer: bearer)

        // The daemon comes up and dispatches; the scripted agent stages the
        // five-page proposal, and the finalizer records the cancel through
        // the real RPC while publication is in progress.
        try await rpc.startEngineNow()
        let item = try #require(try rpc.queue.item(forJobID: jobID))
        await waitForTerminal(rpc.engine, item: item)

        let job = try await rpc.client.getJob(
            wikiID: rpc.wikiID, jobID: jobID.rawValue, bearer: bearer)
        // Publication won the race the contract describes: "If publication
        // wins, the job is SUCCEEDED."
        #expect(job.job.state == .succeeded)

        // ListJobChanges (the real RPC): the whole page set or none — five
        // here — and never a partial count.
        let changes = try await rpc.client.listJobChanges(
            wikiID: rpc.wikiID, jobID: jobID.rawValue, bearer: bearer)
        let pageTargets = changes.changes.compactMap { change in
            if case .page(let pageID) = change.target { return pageID.value }
            return nil
        }
        #expect(pageTargets.count == 5 || pageTargets.count == 0)
        #expect(pageTargets.count == 5)
        #expect(Set(pageTargets).count == pageTargets.count)
        #expect(changes.changes.count == 6)
        _ = await rpc.engine.shutdownForHandoff()
    }

    /// Arm 2 — a restart during publication. Sub-arm (a): the publication's
    /// ledger record landed before the crash — the restart's dispatch
    /// resumes, and ListJobChanges still shows all five, once. Sub-arm (b):
    /// the record was lost to the crash — the restart publishes nothing
    /// again, and ListJobChanges shows none. Both interrupts land while
    /// publication is in progress (the item still RUNNING), and neither
    /// leaves a partial count.
    /// The U8 restart rows, at five-page scale, on the real provider +
    /// engine + ListJobChanges RPC path. Sub-arms (a) and (b) interrupt
    /// between the publication's store commit and the job settlement. Sub-arm
    /// (c) interrupts BEFORE any publication write: the restart lands while
    /// the proposal is final, the merge is pending, and the stage is claimed
    /// — nothing has been written to the wiki.
    ///
    /// A mid-WRITE interruption (inside the page writes themselves) is not
    /// observable in-process, because the transaction boundary IS the
    /// argument: `GRDBWikiStore.mergeWorkspace` publishes the five pages and
    /// the index inside one `mutateBatch` — one savepoint — so a crash inside
    /// it cannot expose a partial set. The store has no fault-injection seam
    /// on the publish path, and none was added. Two store-level tests
    /// corroborate, without covering the mid-write window itself:
    /// `WorkspaceMergeCompletenessTests.conflictParkReturnsEmptyAndNoLogEntry`
    /// shows a merge that parks on a conflict publishes nothing and appends
    /// no completion log entry, and
    /// `DaemonIngestionPublicationTests.publishOnlyValidatedWork` shows a
    /// publication whose validation fails, is cancelled, or conflicts leaves
    /// the pages unpublished and the index unchanged — neither injects a
    /// failure inside the transaction.
    @Test("U8 restart during publication of five pages: ListJobChanges shows all five or none, never partial")
    func restartDuringPublicationShowsAllFiveOrNone() async throws {
        // Sub-arm (a): the publication's ledger record landed before the
        // crash; the restart's dispatch resumes the merged workspace and
        // ListJobChanges shows all five — exactly once.
        do {
            let rpc = try await RpcFixture.make(agentRuns: false, engineRuns: false)
            defer { Task { await rpc.stop(); rpc.sandbox.cleanup() } }
            let bearer = try rpc.client.bearer(connectionID: "u8-restart-a")
            let submitted = try await rpc.client.submitInline(
                wikiID: rpc.wikiID, submissionID: "01JU8SUBMISSION000000000002",
                data: Data(String(repeating: "# U8 restart arm\n", count: 600).utf8),
                convert: false, bearer: bearer)
            let jobID = JobID(rawValue: submitted.job.jobID.value)
            let item = try #require(try rpc.queue.item(forJobID: jobID))
            // Publication in progress: the stage claimed, the whole proposal
            // staged, the merge pending.
            try rpc.queue.markRunning(id: item.id, providerID: ProviderID(rawValue: "restart-fixture"))
            let workspace = try rpc.wiki.beginIngestionWorkspace(
                for: QueueAttemptID(itemID: item.id, attempt: item.attempt),
                sources: [.init(try #require(try rpc.wiki.listSources().first))], replacing: nil)
            let original = try rpc.wiki.getWikiIndex().body
            try rpc.wiki.setWorkspaceIndexBody(workspaceID: workspace, indexBody: "agent", indexBaseVersion: original)
            for number in 1...5 {
                _ = try rpc.wiki.stageWorkspacePage(
                    workspaceID: workspace, pageID: PageID(rawValue: ULID.generate()),
                    title: "U8 page \(number)", body: "content",
                    author: nil, provenance: [], expectation: .unrestricted)
            }
            let merged = try DaemonQueueIngestionProvider.publishIngestion(in: rpc.wiki, workspaceID: workspace) {}
            DaemonQueueIngestionProvider.recordIngestionPublication(
                store: rpc.wiki, queueStore: rpc.queue, queueItemID: item.id, outcome: merged)

            // Restart: the real dispatch resumes the merged workspace.
            let restarted = try await rpc.restart(engineRuns: true)
            await waitForTerminal(restarted.engine, item: item)
            #expect(try restarted.queue.job(for: jobID)?.state == .succeeded)

            // The row names the RPC: ListJobChanges shows all five — exactly
            // once each, never a partial count.
            let changes = try await rpc.client.listJobChanges(
                wikiID: rpc.wikiID, jobID: jobID.rawValue, bearer: bearer)
            let pageTargets = changes.changes.compactMap { change -> String? in
                if case .page(let pageID) = change.target { return pageID.value }
                return nil
            }
            #expect(pageTargets.count == 5 || pageTargets.count == 0)
            #expect(pageTargets.count == 5)
            #expect(Set(pageTargets).count == pageTargets.count)
            #expect(changes.changes.count == 6)
            // Store-level evidence kept: one record, each page one version.
            #expect(try publicationRecords(restarted.queue, jobID: jobID).count == 1)
            for number in 1...5 {
                let pageID = try #require(try restarted.wiki.resolveTitleToID("U8 page \(number)"))
                #expect(try restarted.wiki.pageVersionHistory(pageID: pageID).count == 1)
            }
            _ = await restarted.engine.shutdownForHandoff()
        }

        // Sub-arm (b): the record was lost to the crash; the restart
        // publishes nothing again and ListJobChanges shows none.
        do {
            let rpc = try await RpcFixture.make(agentRuns: false, engineRuns: false)
            defer { Task { await rpc.stop(); rpc.sandbox.cleanup() } }
            let bearer = try rpc.client.bearer(connectionID: "u8-restart-b")
            let submitted = try await rpc.client.submitInline(
                wikiID: rpc.wikiID, submissionID: "01JU8SUBMISSION000000000003",
                data: Data(String(repeating: "# U8 restart arm b\n", count: 600).utf8),
                convert: false, bearer: bearer)
            let jobID = JobID(rawValue: submitted.job.jobID.value)
            let item = try #require(try rpc.queue.item(forJobID: jobID))
            // Publication in progress: the stage claimed, the whole proposal
            // staged, the merge pending.
            try rpc.queue.markRunning(id: item.id, providerID: ProviderID(rawValue: "restart-fixture"))
            let workspace = try rpc.wiki.beginIngestionWorkspace(
                for: QueueAttemptID(itemID: item.id, attempt: item.attempt),
                sources: [.init(try #require(try rpc.wiki.listSources().first))], replacing: nil)
            let original = try rpc.wiki.getWikiIndex().body
            try rpc.wiki.setWorkspaceIndexBody(workspaceID: workspace, indexBody: "agent", indexBaseVersion: original)
            for number in 1...5 {
                _ = try rpc.wiki.stageWorkspacePage(
                    workspaceID: workspace, pageID: PageID(rawValue: ULID.generate()),
                    title: "U8 page \(number)", body: "content",
                    author: nil, provenance: [], expectation: .unrestricted)
            }
            _ = try DaemonQueueIngestionProvider.publishIngestion(in: rpc.wiki, workspaceID: workspace) {}

            // Restart: the real dispatch resumes the merged workspace.
            let restarted = try await rpc.restart(engineRuns: true)
            await waitForTerminal(restarted.engine, item: item)
            #expect(try restarted.queue.job(for: jobID)?.state == .succeeded)

            // The row names the RPC: ListJobChanges shows none — the record
            // was lost to the crash, never a partial count.
            let changes = try await rpc.client.listJobChanges(
                wikiID: rpc.wikiID, jobID: jobID.rawValue, bearer: bearer)
            let pageTargets = changes.changes.compactMap { change -> String? in
                if case .page(let pageID) = change.target { return pageID.value }
                return nil
            }
            #expect(pageTargets.count == 5 || pageTargets.count == 0)
            #expect(pageTargets.isEmpty)
            // Store-level evidence kept: the pages published exactly once
            // each; the ledger lost the record to the crash.
            for number in 1...5 {
                let pageID = try #require(try restarted.wiki.resolveTitleToID("U8 page \(number)"))
                #expect(try restarted.wiki.pageVersionHistory(pageID: pageID).count == 1)
            }
            #expect(try publicationRecords(restarted.queue, jobID: jobID).isEmpty)
            _ = await restarted.engine.shutdownForHandoff()
        }

        // Sub-arm (c): the interruption lands BEFORE any publication write —
        // the proposal is final, the merge pending, the stage claimed, and
        // `publishIngestion` is never invoked before the restart. The
        // restarted daemon re-runs the stage; nothing has been written.
        do {
            let rpc = try await RpcFixture.make(agentRuns: false, engineRuns: false)
            defer { Task { await rpc.stop(); rpc.sandbox.cleanup() } }
            let bearer = try rpc.client.bearer(connectionID: "u8-restart-c")
            let submitted = try await rpc.client.submitInline(
                wikiID: rpc.wikiID, submissionID: "01JU8SUBMISSION000000000004",
                data: Data(String(repeating: "# U8 restart arm c\n", count: 600).utf8),
                convert: false, bearer: bearer)
            let jobID = JobID(rawValue: submitted.job.jobID.value)
            let item = try #require(try rpc.queue.item(forJobID: jobID))
            // Publication in progress, pre-write: the stage claimed, the full
            // proposal staged, the merge pending. `publishIngestion` is
            // deliberately NOT called — the restart interrupts before it.
            try rpc.queue.markRunning(id: item.id, providerID: ProviderID(rawValue: "restart-fixture"))
            let workspace = try rpc.wiki.beginIngestionWorkspace(
                for: QueueAttemptID(itemID: item.id, attempt: item.attempt),
                sources: [.init(try #require(try rpc.wiki.listSources().first))], replacing: nil)
            let original = try rpc.wiki.getWikiIndex().body
            try rpc.wiki.setWorkspaceIndexBody(workspaceID: workspace, indexBody: "agent", indexBaseVersion: original)
            for number in 1...5 {
                _ = try rpc.wiki.stageWorkspacePage(
                    workspaceID: workspace, pageID: PageID(rawValue: ULID.generate()),
                    title: "U8 page \(number)", body: "content",
                    author: nil, provenance: [], expectation: .unrestricted)
            }
            #expect(try rpc.wiki.workspaceSummary(id: workspace)?.status == .open)

            // Restart: the real handoff + startup sequence. The publication
            // store operation (`workspaceMergeRecordingVersions`) had not run.
            let restarted = try await rpc.restart(engineRuns: true)

            // The row names the RPC: ListJobChanges shows none — the page
            // targets it lists are empty, because nothing was written.
            let changes = try await rpc.client.listJobChanges(
                wikiID: rpc.wikiID, jobID: jobID.rawValue, bearer: bearer)
            let pageTargets = changes.changes.compactMap { change -> String? in
                if case .page(let pageID) = change.target { return pageID.value }
                return nil
            }
            #expect(pageTargets.count == 5 || pageTargets.count == 0)
            #expect(pageTargets.isEmpty)

            // In the store: every one of the five pages has zero published
            // versions — absent from main, and the index unchanged.
            for number in 1...5 {
                #expect(try restarted.wiki.resolveTitleToID("U8 page \(number)") == nil)
            }
            #expect(try restarted.wiki.getWikiIndex().body == original)
            // The proposal is unmerged: the publication write never happened.
            #expect(try restarted.wiki.workspaceSummary(id: workspace)?.status == .open)
            _ = await restarted.engine.shutdownForHandoff()
        }
    }

    // MARK: - U27 (:783) — repaired

    /// Both arms record no cancel. Arm "republish enqueued": the resolution
    /// is committed, the job requeued, and the crash ate the RPC — the
    /// restart's dispatch answers the fresh attempt with the merge-only
    /// republish and the pages publish exactly once. Arm "publication runs":
    /// the publication committed mid-run and the crash landed before the
    /// settle — the pages stay published exactly once. Together they pin the
    /// row's paired outcome: one publication per target, or none.
    @Test("U27 restart while a republish is enqueued, and while publication runs, with no cancel: publish once or not at all")
    func restartAroundRepublishWithNoCancelPublishesOnceOrNotAtAll() async throws {
        // Arm A — the republish is enqueued; the daemon's re-dispatch
        // republishes once.
        do {
            let fixture = try Fixture.make()
            defer { fixture.remove() }
            let store = try fixture.openStore()
            let queue = try fixture.openQueue()
            let (item, jobID, workspace, pageIDs) = try stageConflictedIngestion(fixture, store: store, queue: queue)
            var mainHeads: [PageID: PageVersionID] = [:]
            for pageID in pageIDs {
                mainHeads[pageID] = try store.pageHeadVersionID(pageID: pageID)
            }
            try Self.commitResolution(store: store, queue: queue, jobID: jobID, workspace: workspace)
            _ = try queue.setJobState(jobID, to: .queued)

            let reopened = try fixture.openQueue()
            let provider = fixture.makeProvider(store: store, queue: reopened)
            let engine = fixture.makeEngine(queue: reopened, provider: provider)
            await engine.start()
            await waitForTerminal(engine, item: item)

            // No cancel was recorded anywhere in the job's change log.
            let states = try reopened.jobChanges(jobID: jobID).map { $0.state }
            #expect(!states.contains(.cancelling))
            #expect(!states.contains(.cancelled))
            // The fresh attempt republished: the job SUCCEEDED, exactly one
            // publication record, one version per target on top of its main
            // head.
            #expect(try reopened.job(for: jobID)?.state == .succeeded)
            let records = try publicationRecords(reopened, jobID: jobID)
            #expect(records.count == 1)
            #expect(try allPageTargets(reopened, jobID: jobID).count == 1)
            let publishedTargets = try #require(try records.first?.pageTargetVersions())
            for (pageID, head) in mainHeads {
                // Publish once: the head is the version the publication
                // record committed — one version on top of the main head,
                // never a duplicate.
                let publishedHead = try #require(try store.pageHeadVersionID(pageID: pageID))
                #expect(publishedHead != head)
                let pageTargetMatched = publishedTargets.contains { (target: PublishedPageTarget) in
                    target.page.rawValue == pageID.rawValue && target.version.rawValue == publishedHead.rawValue
                }
                #expect(pageTargetMatched)
            }
            _ = await engine.shutdownForHandoff()
        }

        // Arm B — publication ran and the crash landed before the settle:
        // the pages stay published exactly once; recovery closes the job
        // SUCCEEDED without re-publishing.
        do {
            let fixture = try Fixture.make()
            defer { fixture.remove() }
            let store = try fixture.openStore()
            let queue = try fixture.openQueue()
            let (_, jobID, workspace, pageIDs) = try stageConflictedIngestion(fixture, store: store, queue: queue)
            var mainHeads: [PageID: PageVersionID] = [:]
            for pageID in pageIDs {
                mainHeads[pageID] = try store.pageHeadVersionID(pageID: pageID)
            }
            try Self.commitResolution(store: store, queue: queue, jobID: jobID, workspace: workspace)
            _ = try queue.setJobState(jobID, to: .queued)
            _ = try queue.setJobState(jobID, to: .running)
            let merged = try store.workspaceRetryMergeRecordingVersions(workspaceID: workspace)
            #expect(!merged.pageCommits.isEmpty)
            // The resolve flow records the publication before its final
            // state write — the crash lands between the record and the
            // settle, while publication is in progress.
            try WikiApiJobOperations.recordPublication(
                jobID: jobID, merged: merged, queueStore: queue)

            let reopened = try fixture.openQueue()
            let provider = fixture.makeProvider(store: store, queue: reopened)
            let engine = fixture.makeEngine(queue: reopened, provider: provider)
            await engine.start()

            // No cancel recorded; recovery's proven-committed close.
            let states = try reopened.jobChanges(jobID: jobID).map { $0.state }
            #expect(!states.contains(.cancelling))
            #expect(!states.contains(.cancelled))
            #expect(try reopened.job(for: jobID)?.state == .succeeded)
            for (pageID, head) in mainHeads {
                // Paired outcome: the page published exactly once — the
                // published head is the committed version, never a duplicate
                // and never partial.
                let publishedHead = try #require(try store.pageHeadVersionID(pageID: pageID))
                #expect(publishedHead != head)
                let publishedTargets = try publicationRecords(reopened, jobID: jobID)
                    .first?.pageTargetVersions() ?? []
                let pageTargetMatched = publishedTargets.contains { (target: PublishedPageTarget) in
                    target.page.rawValue == pageID.rawValue && target.version.rawValue == publishedHead.rawValue
                }
                #expect(pageTargetMatched)
            }
            #expect(try store.getWikiIndex().body == "human and agent")
            _ = await engine.shutdownForHandoff()
        }
    }

    // MARK: - U31 (:787) — repaired

    /// The conversion commits through the REAL conversion path (the store's
    /// extraction persistence + the attempt report's created-version
    /// reference — the conversionCommitProofExists fact), the stage marker
    /// stays RUNNING, ingestion has not started. The restart dispatches the
    /// real provider: ingestion runs exactly once (one publication), the
    /// conversion is not repeated, and the job ends SUCCEEDED.
    @Test("U31 restart after conversion committed before ingestion starts, stage RUNNING: ingestion runs once, conversion not repeated, SUCCEEDED")
    func restartAfterCommittedConversionRunsIngestionOnce() async throws {
        let rpc = try await RpcFixture.make(agentRuns: true, engineRuns: false)
        defer { Task { await rpc.stop(); rpc.sandbox.cleanup() } }
        let bearer = try rpc.client.bearer(connectionID: "u31-phone")
        let submitted = try await rpc.client.submitInline(
            wikiID: rpc.wikiID, submissionID: "01JU31SUBMISSION00000000001",
            data: Data(String(repeating: "# U31 source\n", count: 600).utf8),
            convert: false, bearer: bearer)
        let jobID = JobID(rawValue: submitted.job.jobID.value)
        let item = try #require(try rpc.queue.item(forJobID: jobID))
        try rpc.queue.markRunning(id: item.id, providerID: ProviderID(rawValue: "restart-fixture"))
        let sourceID = try #require(rpc.sources.first())
        try Self.commitConversion(queue: rpc.queue, wiki: rpc.wiki, item: item, sourceID: sourceID)
        // The successor stage has not started: no ingestion workspace.
        #expect(try rpc.wiki.ingestionWorkspace(for: item.id) == nil)
        // The attempt report carries the created-version reference — the
        // conversion-commit proof fact (`conversionCommitProofExists`).
        let report = try #require(try rpc.queue.loadReport(itemID: item.id))
        #expect(report.targets.contains { target in
            if case .outputReference(let reference) = target.result {
                return reference.versionID != nil
            }
            return false
        })

        // Restart: the real handoff requeues the claimed stage (the shutdown
        // settlement requeues a running item without touching the job row),
        // then the real startup sequence runs — reset, recovery, dispatch.
        // The stage marker lands queued; the job row stays RUNNING until the
        // fresh dispatch claims it.
        let restarted = try await rpc.restart(engineRuns: false)
        let recoveredItem = try #require(try restarted.queue.item(forJobID: jobID))
        #expect(recoveredItem.state == .queued)
        try await rpc.startEngineNow()
        await waitForTerminal(restarted.engine, item: item)

        // Ingestion ran exactly once: one publication record, and the agent
        // ran one full pass (planner, executor, finalizer).
        #expect(try restarted.queue.job(for: jobID)?.state == .succeeded)
        let records = try publicationRecords(restarted.queue, jobID: jobID)
        #expect(records.count == 1)
        #expect(try allPageTargets(restarted.queue, jobID: jobID).count == 5)
        let profiles = await rpc.backend.startedProfiles
        #expect(profiles.count == 3)
        // Conversion is not repeated: exactly one conversion version.
        #expect(try restarted.wiki.processedMarkdownHistory(sourceID: sourceID).count == 1)
        _ = await restarted.engine.shutdownForHandoff()
    }

    // MARK: - U33 (:789) — repaired

    /// The existing assertions (QUEUED with a fresh attempt, no publication)
    /// are kept; the restart then lets the daemon RUN that fresh attempt, and
    /// every page publishes exactly once — no duplicate, no partial.
    @Test("U33 proven-not-committed restart: QUEUED with a fresh attempt, then the daemon runs it and the pages publish once")
    func provenNotCommittedRestartRunsTheFreshAttemptAndPublishesOnce() async throws {
        let rpc = try await RpcFixture.make(agentRuns: true, engineRuns: false)
        defer { Task { await rpc.stop(); rpc.sandbox.cleanup() } }
        let bearer = try rpc.client.bearer(connectionID: "u33-phone")
        let submitted = try await rpc.client.submitInline(
            wikiID: rpc.wikiID, submissionID: "01JU33SUBMISSION00000000001",
            data: Data(String(repeating: "# U33 source\n", count: 600).utf8),
            convert: false, bearer: bearer)
        let jobID = JobID(rawValue: submitted.job.jobID.value)
        let item = try #require(try rpc.queue.item(forJobID: jobID))
        try rpc.queue.markRunning(id: item.id, providerID: ProviderID(rawValue: "restart-fixture"))
        // The attempt's stop-fact proves the publication did not commit; no
        // cancel was recorded.
        DaemonQueueIngestionProvider.recordStoppedBeforePublication(
            queueStore: rpc.queue, queueItemID: item.id)
        #expect(try rpc.queue.job(for: jobID)?.state == .running)

        // Restart: recovery Leg 1b hands the job back QUEUED with a FRESH
        // attempt (no dispatch yet), and then the daemon runs that attempt
        // to its outcome.
        let restarted = try await rpc.restart(engineRuns: false)
        #expect(try restarted.queue.job(for: jobID)?.state == .queued)
        let fresh = try #require(try restarted.queue.item(forJobID: jobID))
        #expect(fresh.state == .queued)
        #expect(fresh.attempt == item.attempt + 1)
        try await rpc.startEngineNow()
        await waitForTerminal(restarted.engine, item: item)

        // The pages publish once or not at all: exactly one publication
        // record, one version per target.
        #expect(try restarted.queue.job(for: jobID)?.state == .succeeded)
        let records = try publicationRecords(restarted.queue, jobID: jobID)
        #expect(records.count == 1)
        #expect(try allPageTargets(restarted.queue, jobID: jobID).count == 5)
        for number in 1...5 {
            let id = try #require(try restarted.wiki.resolveTitleToID("U33 page \(number)"))
            #expect(try restarted.wiki.pageVersionHistory(pageID: id).count == 1)
        }
        _ = await restarted.engine.shutdownForHandoff()
    }

    // MARK: - U47 (:803) — repaired

    /// The resolution commits (receipt, resolved ledger rows, resolved
    /// proposal) and the crash eats the RPC before the republish. The
    /// restart's dispatch re-dispatches the job, and the daemon itself
    /// answers the fresh attempt with the merge-only republish — no manual
    /// merge or publish. The resolution stands (each resolved target's main
    /// body is the resolved text) and the page publishes exactly once.
    @Test("U47 restart after a resolution committed before the republish: the resolution stands, the pages publish once, the daemon republishes")
    func resolutionCommittedBeforeRepublishDaemonRepublishes() async throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let store = try fixture.openStore()
        let queue = try fixture.openQueue()
        let (item, jobID, workspace, pageIDs) = try stageConflictedIngestion(fixture, store: store, queue: queue)
        var mainHeads: [PageID: PageVersionID] = [:]
        for pageID in pageIDs {
            mainHeads[pageID] = try store.pageHeadVersionID(pageID: pageID)
        }
        try Self.commitResolution(store: store, queue: queue, jobID: jobID, workspace: workspace)
        _ = try queue.setJobState(jobID, to: .queued)

        let reopened = try fixture.openQueue()
        let provider = fixture.makeProvider(store: store, queue: reopened)
        let engine = fixture.makeEngine(queue: reopened, provider: provider)
        await engine.start()
        await waitForTerminal(engine, item: item)

        // The resolution stands: the resolved page's main body is the
        // resolved text, and the index carries the resolved body.
        #expect(try reopened.job(for: jobID)?.state == .succeeded)
        for (pageID, head) in mainHeads {
            let publishedHead = try #require(try store.pageHeadVersionID(pageID: pageID))
            #expect(publishedHead != head)
            #expect(try store.pageVersionBody(versionID: publishedHead) == "resolved page")
        }
        #expect(try store.getWikiIndex().body == "human and agent")

        // The pages publish once: exactly one publication record, the page
        // target present exactly once, and the record names the version that
        // became the page's head.
        let records = try publicationRecords(reopened, jobID: jobID)
        #expect(records.count == 1)
        #expect(try allPageTargets(reopened, jobID: jobID).count == 1)
        let publishedTargets = try #require(try records.first?.pageTargetVersions())
        for pageID in mainHeads.keys {
            let publishedHead = try #require(try store.pageHeadVersionID(pageID: pageID))
            let pageTargetMatched = publishedTargets.contains { (target: PublishedPageTarget) in
                target.page.rawValue == pageID.rawValue && target.version.rawValue == publishedHead.rawValue
            }
            #expect(pageTargetMatched)
        }
        _ = await engine.shutdownForHandoff()
    }

    // MARK: - Shared staging (store tier)

    /// Stage a two-target conflict end to end through the real merge code:
    /// a page and the index both conflict (an edit on main for each), the
    /// real provider conflict hook records them, and the job parks in
    /// AWAITING_INPUT with its item failed — the daemon's own order.
    private func stageConflictedIngestion(
        _ fixture: Fixture, store: GRDBWikiStore, queue: QueueStore
    ) throws -> (item: QueueItem, jobID: JobID, workspace: WorkspaceID, pageIDs: [PageID]) {
        let source = try fixture.addSource(store, bytes: "input")
        let item = try fixture.enqueueRunningIngestion(queue, source: source)
        let jobID = try #require(item.jobID)
        let attempt = QueueAttemptID(itemID: item.id, attempt: item.attempt)

        // Main content the agent's proposal will conflict with.
        let page = try store.createPage(title: "Shared")
        let head = try store.pageHeadVersionID(pageID: page.id)
        _ = try store.appendPageVersion(
            pageID: page.id, title: "Shared", body: "original page",
            expectedHeadVersionID: head)
        try store.updateWikiIndex(body: "original index")

        let workspace = try store.beginIngestionWorkspace(
            for: attempt, sources: [.init(try fixture.sourceSummary(store))], replacing: nil)
        _ = try store.stageWorkspacePage(
            workspaceID: workspace, pageID: page.id, title: "Shared", body: "proposed page",
            author: nil, provenance: [], expectation: .unrestricted)
        try store.setWorkspaceIndexBody(
            workspaceID: workspace, indexBody: "proposed index", indexBaseVersion: "original index")
        _ = try store.appendPageVersion(
            pageID: page.id, title: "Shared", body: "human page",
            expectedHeadVersionID: try store.pageHeadVersionID(pageID: page.id))
        try store.updateWikiIndex(body: "human index")

        _ = try store.workspaceMerge(workspaceID: workspace)
        #expect(try store.workspaceSummary(id: workspace)?.status == .conflicted)
        // The real provider conflict hook: record the job's conflicts and
        // park it in AWAITING_INPUT before the item's failure settles.
        DaemonQueueIngestionProvider.recordIngestionConflicts(
            store: store, queueStore: queue, workspaceID: workspace, queueItemID: item.id)
        #expect(try queue.job(for: jobID)?.state == .awaitingInput)
        try queue.markFailed(id: item.id, error: "conflicts")
        #expect(try queue.job(for: jobID)?.state == .awaitingInput)
        return (item, jobID, workspace, [page.id])
    }

    /// The resolve flow's durable decision writes, for every target: the
    /// resolved proposal (real store revalidation), the receipt, the
    /// resolved ledger rows, and the job requeued.
    private static func commitResolution(
        store: GRDBWikiStore, queue: QueueStore, jobID: JobID, workspace: WorkspaceID
    ) throws {
        let reviews = try store.workspaceConflictReviews(workspaceID: workspace)
        #expect(reviews.count == 2)
        for review in reviews {
            try store.resolveWorkspaceConflict(
                workspaceID: workspace, pageID: review.pageID,
                body: review.pageID == nil ? "human and agent" : "resolved page",
                revision: review.revision)
            _ = try queue.resolveJobConflicts(jobID: jobID, targetPageID: review.pageID)
        }
        _ = try queue.recordResolutionReceipt(
            jobID: jobID, target: "",
            reviewedRevision: try #require(reviews.last).revision,
            choiceDigest: "accept")
    }

    /// The REAL conversion commit: the store's extraction persistence plus
    /// the attempt-report target carrying the created-version reference —
    /// the rows the recovery's conversionCommitProofExists reads.
    private static func commitConversion(
        queue: QueueStore, wiki: GRDBWikiStore, item: QueueItem, sourceID: SourceID
    ) throws {
        let version = try wiki.recordMarkdownExtraction(
            sourceID: sourceID, content: "# Converted\n\nCommitted once.",
            backend: .localPdf2md)
        let channel = QueueWorkerOutputChannel(store: queue)
        let scope = channel.makeScope(
            attemptID: QueueAttemptID(itemID: item.id, attempt: item.attempt))
        scope.emitReportBegin(
            operation: .extract,
            scope: .targets([
                QueueReportTargetRecord(target: .source(sourceID), state: .processing)
            ]))
        scope.emitReport(QueueReportMutation(
            phase: .finished,
            availability: .available,
            targetUpserts: [
                QueueReportTargetRecord(
                    target: .source(sourceID), state: .succeeded,
                    result: .outputReference(
                        QueueExtractionOutputReference(versionID: version.id.rawValue)))
            ]))
    }
}

// MARK: - Live-socket + real-dispatch fixture

extension WikiApiConformanceRestartTests {

    /// The provider-services double whose readiness gate passes: the engine's
    /// dispatch path probes `readiness()` before running a fresh ingestion,
    /// and the scripted fake backend needs that gate to open. Everything
    /// else stays unavailable, exactly like the unavailable services.
    struct ReadyAgentProviderServices: AgentProviderServices {
        private let unavailable = UnavailableAgentProviderServices()

        func readiness() async -> Bool { true }
        func prepareInteractive(
            providerOverride: ProviderID?, modelOverride: ModelID?,
            configuredThinkingOptionID: ChatConfigurationValueID?,
            priorEffectiveThinkingOptionID: ChatConfigurationValueID?
        ) async throws -> AgentInteractivePreparation {
            try await unavailable.prepareInteractive(
                providerOverride: providerOverride, modelOverride: modelOverride,
                configuredThinkingOptionID: configuredThinkingOptionID,
                priorEffectiveThinkingOptionID: priorEffectiveThinkingOptionID)
        }
        func prepare(
            _ operation: AgentProviderOperationKind, providerOverride: ProviderID?,
            modelOverride: ModelID?, thinkingOverride: String?, queuedWorkUnits: Int?
        ) async throws -> AgentOperationPreparation {
            try await unavailable.prepare(
                operation, providerOverride: providerOverride, modelOverride: modelOverride,
                thinkingOverride: thinkingOverride, queuedWorkUnits: queuedWorkUnits)
        }
        func preparation(
            from token: AgentProviderAttemptToken, stage: AgentProviderStage
        ) async throws -> AgentOperationPreparation {
            try await unavailable.preparation(from: token, stage: stage)
        }
        func fallbackPreparation(
            from token: AgentProviderAttemptToken, stage: AgentProviderStage,
            fallbackProviderID: ProviderID
        ) async throws -> AgentOperationPreparation {
            try await unavailable.fallbackPreparation(
                from: token, stage: stage, fallbackProviderID: fallbackProviderID)
        }
        func prepareSummarization() async throws -> AgentProviderSummaryPreparation {
            try await unavailable.prepareSummarization()
        }
        func discoverCatalog(for provider: AgentProvider) async throws -> ACPProviderCatalogObservation {
            try await unavailable.discoverCatalog(for: provider)
        }
        func modelSummary(text: String, preparation: AgentOperationPreparation) async throws -> String? {
            try await unavailable.modelSummary(text: text, preparation: preparation)
        }
        func release(_ token: AgentProviderAttemptToken) async {
            await unavailable.release(token)
        }
    }

    /// The client + job id the mid-publication cancel arm uses: the scripted
    /// finalizer records the cancel through the real CancelJob RPC while the
    /// publication window is open.
    final class CancelBox: @unchecked Sendable {
        private let lock = NSLock()
        private var client: RestartClient?
        private var wikiID = ""
        private var jobID = ""
        private var bearer = ""

        func arm(client: RestartClient, wikiID: String, jobID: String, bearer: String) {
            lock.withLock {
                self.client = client
                self.wikiID = wikiID
                self.jobID = jobID
                self.bearer = bearer
            }
        }

        func cancelDuringPublication() async throws {
            // The explicit type is load-bearing for the CI toolchain (Swift
            // 6.3.3 fails to type-check the inferred tuple destructuring).
            let armed: (client: RestartClient?, wikiID: String, jobID: String, bearer: String) = lock.withLock {
                (self.client, self.wikiID, self.jobID, self.bearer)
            }
            guard let client = armed.client else { return }
            _ = try await client.cancelJob(wikiID: armed.wikiID, jobID: armed.jobID, bearer: armed.bearer)
        }
    }

    /// The live-socket tier: the real jobs adapter behind a real listener,
    /// the real stores, and (when the scenario dispatches) the real engine
    /// driving the real provider whose agent is the scripted fake backend.
    final class RpcFixture: @unchecked Sendable {
        let sandbox: AgentSandboxProcessTests.Fixture
        let listener: DaemonGRPCListener
        let client: RestartClient
        let queue: QueueStore
        let wiki: GRDBWikiStore
        let sources: SourceBox
        let backend: FakeAgentBackend
        let cancelBox: CancelBox
        let wikiID: String
        let agentRuns: Bool
        var engine: QueueEngine

        init(
            sandbox: AgentSandboxProcessTests.Fixture, listener: DaemonGRPCListener,
            client: RestartClient, queue: QueueStore, wiki: GRDBWikiStore,
            sources: SourceBox, backend: FakeAgentBackend, cancelBox: CancelBox,
            wikiID: String, agentRuns: Bool, engine: QueueEngine
        ) {
            self.sandbox = sandbox
            self.listener = listener
            self.client = client
            self.queue = queue
            self.wiki = wiki
            self.sources = sources
            self.backend = backend
            self.cancelBox = cancelBox
            self.wikiID = wikiID
            self.agentRuns = agentRuns
            self.engine = engine
        }

        /// Build the harness. `agentRuns` wires the scripted agent into the
        /// provider's launcher factory; `engineRuns` starts the real engine
        /// immediately (for scenarios whose interrupt lands mid-run — the
        /// submission then dispatches as soon as the engine is up).
        static func make(agentRuns: Bool, engineRuns: Bool) async throws -> RpcFixture {
            let sandbox = try AgentSandboxProcessTests.Fixture(containerLocation: .tempRoot)
            try sandbox.startDaemon()
            let wikiID = sandbox.wikiA.id.rawValue
            let wikiStore = sandbox.storeA
            let container = sandbox.container
            let queue = try QueueStore(
                databaseURL: container.appendingPathComponent("conformance-queue.sqlite"))
            let sources = SourceBox()

            let store = DaemonSessionStore()
            let hub = DaemonRegistryEventHub()
            let engineSeam = WikiApiJobEngine(
                enqueue: { _, request, dedupeKey in
                    try queue.enqueue(QueueItemRequest(
                        queue: request.queue, wikiID: request.wikiID,
                        payload: request.payload, dedupeKey: dedupeKey,
                        retryOfJobID: request.retryOfJobID)).id
                },
                cancel: { _, itemID in
                    try queue.markCancelled(id: itemID)
                },
                retry: { _, itemID in
                    try queue.retryItem(id: itemID)
                },
                createSource: { _, command in
                    let summary = try wikiStore.addSource(
                        filename: command.displayName.isEmpty ? "inline.md" : command.displayName,
                        data: command.bytes)
                    sources.setBytes(command.bytes, for: summary.id)
                    return summary.id
                })

            let provider = AppDaemonServiceProvider(
                store: store, hub: hub,
                handlers: .init(listWikis: { AppDaemonListWikisReply() }))
            var reads = WikiApiServiceProvider.Reads()
            reads.readContent = { _, targetWikiID, target in
                guard targetWikiID == wikiID else { return nil }
                switch target {
                case .sourceContent(let sourceID, nil):
                    guard let bytes = sources.bytes(for: sourceID) else { return nil }
                    return .init(data: bytes, totalSize: UInt64(bytes.count))
                case .sourceMarkdown(let sourceID, nil):
                    guard let version = try wikiStore.processedMarkdownHead(
                        sourceID: SourceID(rawValue: sourceID)) else { return nil }
                    return .init(data: Data(version.content.utf8), totalSize: UInt64(version.content.utf8.count))
                default:
                    return nil
                }
            }
            let jobEventHub = WikiApiJobEventHub()
            let wikiAPI = WikiApiServiceProvider(
                authorizer: WikiApiAuthorizer(
                    store: store, localLogin: { "restart-fixture-caller" }),
                principal: { caller in
                    WikiApiServiceProvider.Principal(login: caller.login)
                },
                reads: reads,
                uploads: .sessions(WikiApiUploadSessions()),
                jobs: WikiApiJobOperations.jobs(
                    queueStore: queue, uploadSessions: WikiApiUploadSessions(),
                    engine: engineSeam, eventHub: jobEventHub))
            let listener = try DaemonGRPCListener(
                containerDirectory: sandbox.container,
                provider: provider,
                wikiAPIProvider: wikiAPI,
                onShutdown: { store.revokeAll(); hub.closeAll() })
            try listener.start()
            try await listener.waitUntilServing(timeout: .seconds(10))

            let cancelBox = CancelBox()
            let backend = Self.makeBackend(sandbox: sandbox, sources: sources, cancelBox: cancelBox)
            let fixture = RpcFixture(
                sandbox: sandbox, listener: listener,
                client: try RestartClient(store: store, socketPath: listener.socketPath),
                queue: queue, wiki: sandbox.storeA, sources: sources,
                backend: backend, cancelBox: cancelBox, wikiID: wikiID,
                agentRuns: agentRuns,
                engine: QueueEngine(
                    store: queue,
                    workerFactory: QueueIngestionWorkerFactory(
                        provider: try Self.makeProvider(
                            sandbox: sandbox, queue: queue, wikiID: wikiID,
                            agentRuns: agentRuns, backend: backend, cancelBox: cancelBox),
                        emitProgress: { _, _ in }, emitTranscript: { _, _ in },
                        emitUsage: { _, _ in }, emitLiveUsage: { _, _ in },
                        emitLogPaths: { _, _, _ in }, emitPendingPermission: { _, _ in })))
            if engineRuns {
                try await fixture.startEngineNow()
            }
            return fixture
        }

        private static func makeProvider(
            sandbox: AgentSandboxProcessTests.Fixture, queue: QueueStore, wikiID: String,
            agentRuns: Bool, backend: FakeAgentBackend, cancelBox: CancelBox
        ) throws -> DaemonQueueIngestionProvider {
            let agent = AgentProvider(
                id: ProviderID(rawValue: "fake-acp"), label: "Fixture",
                command: ["/usr/bin/true"], enabled: true, isDefault: true)
            let config = AgentProvidersConfig(
                providers: [agent], selectedModelIds: ["fake-acp": ModelID(rawValue: "fixture")])
            if agentRuns {
                do { try config.save(to: sandbox.container) }
                catch { Issue.record("fixture agent config save failed: \(error)") }
            }
            let container = sandbox.container
            let wikiStore = sandbox.storeA
            let broker = try #require(sandbox.runBroker)
            let manager = try DaemonScopedRunLeaseManager(
                broker: broker, containerDirectory: container)
            return DaemonQueueIngestionProvider(
                containerDirectory: container,
                storeResolver: { $0.rawValue == wikiID ? wikiStore : nil },
                launcherFactoryResolver: { _ in
                    guard agentRuns else {
                        throw QueueIngestionError.spawnFailed("Fixture has no agent runtime")
                    }
                    return LauncherFactory { _ in
                        let launcher = AgentLauncher()
                        launcher.resolveBackend = { _, _, _, _ in backend }
                        launcher.acpCredentialStore = InMemoryACPCredentialStore()
                        launcher.resolveSelectedProvider = { agent }
                        launcher.resolveProvidersContainerDirectory = { container }
                        launcher.containerDirectory = container
                        launcher.scopedRunLeaseManager = manager
                        launcher.makeQuotaFallbackCoordinator = {
                            QuotaFallbackCoordinator(
                                quotaStateURL: container.appendingPathComponent("quota-state.json"))
                        }
                        return LauncherPair(gate: GenerationGate(laneLimits: [.ingest: 1]), launcher: launcher)
                    }
                },
                queueStore: queue,
                resolveSelectedProvider: { agent },
                resolveProviderConfig: { config },
                providerServices: agentRuns
                    ? ReadyAgentProviderServices() as AgentProviderServices
                    : UnavailableAgentProviderServices())
        }

        /// The scripted ingest run: a planner that writes the five-page plan,
        /// an executor that stages each page through the real wikictl, and a
        /// finalizer that sets the index — and, when armed, records the
        /// cancel through the real RPC while publication is in progress.
        private static func makeBackend(
            sandbox: AgentSandboxProcessTests.Fixture, sources: SourceBox, cancelBox: CancelBox
        ) -> FakeAgentBackend {
            let titles = (1...5).map { "U33 page \($0)" }
            let index = "# U33 index"
            var planner = FakeSessionBehavior()
            planner.onStart = { profile in
                let context = try #require(profile.runContext)
                let path = try #require(context.stagedSourcePaths.first)
                let pages = titles.map {
                    ACPIngestPageAssignment(
                        title: $0,
                        sourceFile: URL(fileURLWithPath: path).lastPathComponent,
                        sourceRanges: "1-600", outline: $0)
                }
                let plan = ACPIngestPlan(
                    pages: pages, sourceIDs: [try #require(sources.first()).rawValue])
                try JSONEncoder().encode(plan).write(
                    to: context.scratchDirectory.appendingPathComponent("plan.json"))
            }
            var executor = FakeSessionBehavior()
            executor.onStart = { profile in
                let context = try #require(profile.runContext)
                for title in titles {
                    try await writeThroughWikictl(context, [
                        "page", "add", "--title", title, "--create-only",
                        "--source", "\(try #require(sources.first()).rawValue):primary",
                    ], body: "# \(title)")
                }
            }
            var finalizer = FakeSessionBehavior()
            finalizer.onStart = { profile in
                let context = try #require(profile.runContext)
                try await writeThroughWikictl(context, ["index", "set"], body: index)
                // The proposal is final and the merge is pending: record the
                // cancel through the real RPC while publication is in
                // progress (the U8 cancel arm).
                try await cancelBox.cancelDuringPublication()
            }
            return FakeAgentBackend(behaviors: [planner, executor, finalizer])
        }

        private static func writeThroughWikictl(
            _ context: AgentRunContext, _ arguments: [String], body: String
        ) async throws {
            let cli = AgentSandboxProcessTests()
            let file = context.scratchDirectory.appendingPathComponent("body.md")
            try Data(body.utf8).write(to: file)
            var environment = context.protectedEnvironment
            environment["WIKI_APP_GROUP_ID"] = "group.test.ingestion"
            let result = try await cli.run(
                executablePath: cli.wikictlPath(),
                arguments: arguments + ["--body-file", file.path],
                environment: environment)
            try #require(result.status == 0, "\(arguments): \(result.errorText)")
        }

        /// Stop the live listener (the engine shutdown is per-test).
        func stop() async {
            await listener.stop()
        }

        /// Start the real engine (or resume it after a quiesced restart) so
        /// the daemon's dispatch takes over.
        func startEngineNow() async throws {
            await engine.start()
            try await engine.resume(.ingestion)
            try await engine.resume(.extraction)
        }

        /// Restart the server: shut the running engine down, reopen BOTH
        /// real stores on fresh connections, build a new engine over a new
        /// provider, and run the real startup sequence (reset, recovery,
        /// dispatch). `engineRuns` leaves the queues running so the daemon's
        /// dispatch takes over.
        func restart(engineRuns: Bool) async throws -> (queue: QueueStore, wiki: GRDBWikiStore, engine: QueueEngine) {
            _ = await engine.shutdownForHandoff()
            let newQueue = try QueueStore(
                databaseURL: sandbox.container.appendingPathComponent("conformance-queue.sqlite"))
            let newWiki = try GRDBWikiStore(
                databaseURL: sandbox.container.appendingPathComponent("\(sandbox.wikiA.dbFileName)"))
            if engineRuns {
                try newQueue.setQueueRunState(.ingestion, .running)
                try newQueue.setQueueRunState(.extraction, .running)
            } else {
                // Quiesce the restart so the recovery state is observed
                // deterministically; startEngineNow() resumes the queues and
                // the daemon's dispatch takes over.
                try newQueue.setQueueRunState(.ingestion, .paused)
                try newQueue.setQueueRunState(.extraction, .paused)
            }
            let newProvider = try Self.makeProvider(
                sandbox: sandbox, queue: newQueue, wikiID: wikiID,
                agentRuns: agentRuns, backend: backend, cancelBox: cancelBox)
            let newEngine = QueueEngine(
                store: newQueue,
                workerFactory: QueueIngestionWorkerFactory(
                    provider: newProvider,
                    emitProgress: { _, _ in }, emitTranscript: { _, _ in },
                    emitUsage: { _, _ in }, emitLiveUsage: { _, _ in },
                    emitLogPaths: { _, _, _ in }, emitPendingPermission: { _, _ in }))
            await newEngine.start()
            self.engine = newEngine
            return (newQueue, newWiki, newEngine)
        }
    }

    /// The raw WikiApi client over the live socket: the job, listing, and
    /// read operations the conformance rows name. Each `bearer(connectionID:)`
    /// is an independently admitted session — the "second client" the
    /// discovery rows compose.
    final class RestartClient: @unchecked Sendable {
        private let client: GRPCClient<HTTP2ClientTransport.Posix>
        private let stub: WikiAPIWikiApi.Client<HTTP2ClientTransport.Posix>
        private let runTask: Task<Void, Never>
        private let store: DaemonSessionStore
        private let socketPath: String

        init(store: DaemonSessionStore, socketPath: String) throws {
            self.store = store
            self.socketPath = socketPath
            let transport = try HTTP2ClientTransport.Posix(
                target: .unixDomainSocket(path: socketPath, authority: "localhost"),
                transportSecurity: .plaintext)
            self.client = GRPCClient(transport: transport)
            self.stub = WikiAPIWikiApi.Client(wrapping: client)
            self.runTask = Task { [client] in
                do {
                    try await client.runConnections()
                } catch is CancellationError {
                    // Normal shutdown path.
                } catch {
                    // Transport death surfaces on the next call.
                }
            }
        }

        func close() {
            client.beginGracefulShutdown()
            runTask.cancel()
        }

        deinit {
            client.beginGracefulShutdown()
        }

        private static func callOptions() -> CallOptions {
            var options = CallOptions.defaults
            options.timeout = .seconds(10)
            return options
        }

        private static func authorization(_ bearerHex: String) -> GRPCCore.Metadata {
            var metadata = GRPCCore.Metadata()
            metadata.addString("Bearer \(bearerHex)", forKey: "authorization")
            return metadata
        }

        /// One admitted session per connection id: a second id never saw the
        /// first session's bootstrap credentials or IDs.
        func bearer(connectionID: String) throws -> String {
            guard let offer = store.admissionOffer(
                socketPath: socketPath, connectionID: connectionID),
                  let bearer = store.exchange(bootstrapHex: offer.bootstrapCredentialHex) else {
                throw WikiApiFailure(
                    code: .unavailable, reason: .unavailable, message: "admission refused")
            }
            return bearer
        }

        func submitInline(
            wikiID: String, submissionID: String, data: Data, convert: Bool, bearer: String
        ) async throws -> WikiAPISubmitJobReply {
            try await stub.submitJob(
                request: ClientRequest(
                    message: WikiAPISubmitJobRequest.with {
                        $0.wikiID = .with { $0.value = wikiID }
                        $0.submissionID = .with { $0.value = submissionID }
                        $0.inline = .with {
                            $0.displayName = "inline.md"
                            $0.mediaType = "text/markdown"
                            $0.data = data
                        }
                        if convert {
                            $0.convert = .init()
                        } else {
                            $0.ingest = .init()
                        }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func getJob(wikiID: String, jobID: String, bearer: String) async throws -> WikiAPIGetJobReply {
            try await stub.getJob(
                request: ClientRequest(
                    message: WikiAPIGetJobRequest.with {
                        $0.wikiID = .with { $0.value = wikiID }
                        $0.jobID = .with { $0.value = jobID }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func cancelJob(wikiID: String, jobID: String, bearer: String) async throws -> WikiAPICancelJobReply {
            try await stub.cancelJob(
                request: ClientRequest(
                    message: WikiAPICancelJobRequest.with {
                        $0.wikiID = .with { $0.value = wikiID }
                        $0.jobID = .with { $0.value = jobID }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func listJobs(wikiID: String, bearer: String) async throws -> WikiAPIListJobsReply {
            try await stub.listJobs(
                request: ClientRequest(
                    message: WikiAPIListJobsRequest.with {
                        $0.wikiID = .with { $0.value = wikiID }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func listJobChanges(wikiID: String, jobID: String, bearer: String) async throws -> WikiAPIListJobChangesReply {
            try await stub.listJobChanges(
                request: ClientRequest(
                    message: WikiAPIListJobChangesRequest.with {
                        $0.wikiID = .with { $0.value = wikiID }
                        $0.jobID = .with { $0.value = jobID }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func readSourceMarkdown(wikiID: String, sourceID: String, bearer: String)
            async throws -> WikiAPIReadContentReply {
            try await stub.readContent(
                request: ClientRequest(
                    message: WikiAPIReadContentRequest.with {
                        $0.wikiID = .with { $0.value = wikiID }
                        $0.reference = .with {
                            $0.sourceMarkdown = .with {
                                $0.sourceID = .with { $0.value = sourceID }
                            }
                        }
                        $0.offset = 0
                        $0.limit = 1024 * 1024
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }
    }

    /// The stored sources and their bytes, mirrored for the ReadContent
    /// source-content arm (the same seam shape the production daemon wires).
    final class SourceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var sources: [String: Data] = [:]

        func setBytes(_ bytes: Data, for id: SourceID) {
            lock.withLock { sources[id.rawValue] = bytes }
        }

        func bytes(for sourceID: String) -> Data? {
            lock.withLock { sources[sourceID] }
        }

        func first() -> SourceID? {
            lock.withLock { sources.keys.sorted().first.map { SourceID(rawValue: $0) } }
        }
    }
}

// MARK: - JobChangeRecord detail helpers

extension JobChangeRecord {
    /// The decoded publication record: the committed targets (contract §
    /// Publication — pages then the index, `KeepCurrent` targets absent).
    fileprivate func publicationDetail() throws -> JobPublicationDetail {
        guard let detail, !detail.isEmpty else {
            throw QueueStoreError.sqlite(
                code: -1, message: "change row carries no publication detail")
        }
        return try JSONDecoder().decode(JobPublicationDetail.self, from: Data(detail.utf8))
    }

    /// The page ids the publication record committed. State rows carry no
    /// detail and contribute nothing; a PRESENT detail that fails to decode
    /// is a real anomaly and throws.
    fileprivate func pageTargets() throws -> [PageID] {
        guard let detail, !detail.isEmpty else { return [] }
        return try JSONDecoder().decode(JobPublicationDetail.self, from: Data(detail.utf8))
            .changes.compactMap { target in
                if case .page(let pageID, _) = target { return pageID }
                return nil
            }
    }

    /// The (page, version) pairs the publication record committed — the
    /// "publish once" pin: the record names exactly the version that became
    /// the page's head.
    fileprivate func pageTargetVersions() throws -> [PublishedPageTarget] {
        guard let detail, !detail.isEmpty else { return [] }
        return try JSONDecoder().decode(JobPublicationDetail.self, from: Data(detail.utf8))
            .changes.compactMap { target in
                if case .page(let pageID, let versionID) = target, let versionID {
                    return PublishedPageTarget(page: pageID, version: versionID)
                }
                return nil
            }
    }
}

/// One committed page target of a publication record, decoded for
/// assertions.
struct PublishedPageTarget: Equatable {
    let page: PageID
    let version: PageID
}
#endif
