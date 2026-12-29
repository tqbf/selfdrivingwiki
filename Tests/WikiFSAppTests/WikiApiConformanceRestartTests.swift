#if os(macOS)
import Foundation
import Testing
@testable import WikiFSCore
@testable import WikiFSEngine
@testable import wikid

/// The `wiki.api.v1` restart-recovery conformance scenarios
/// (plans/application-protocol-v1.md, the restart-recovery table and the
/// scenario rows). Every fixture reopens the REAL store and restarts the
/// REAL provider + engine path (`DaemonQueueIngestionProvider` behind
/// `QueueEngine`, `QueueStore` recovery included): crash windows are staged
/// because a test cannot SIGKILL itself, but every post-restart observation
/// flows through the code the daemon actually runs at startup.
///
/// Unit 5's discovery leg is asserted through `QueueStore.jobs(wikiID:)` —
/// the store read `ListJobs` serves — because this test target does not link
/// the generated wiki.api stubs. The loopback transport half (trusted-proxy
/// headers) is pinned separately in `WikiApiAuthorizationTests`.
@Suite("WikiApi conformance restart", .serialized, .timeLimit(.minutes(5)))
struct WikiApiConformanceRestartTests {

    // MARK: - Fixture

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
        /// stop-fact path.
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
    /// blocks the cooperative pool past the deadline.
    private func waitForTerminal(_ engine: QueueEngine, item: QueueItem) async {
        _ = await engine.waitForCompletion(of: item.id, deadline: .seconds(10))
    }

    /// The publication records on the job's change log: the succeeded rows
    /// whose detail carries the committed targets — exactly the rows the
    /// store's own publication-proof query reads.
    private func publicationRecords(_ queue: QueueStore, jobID: JobID) throws -> [JobChangeRecord] {
        try queue.jobChanges(jobID: jobID).filter { $0.state == .succeeded && $0.detail != nil }
    }

    private func allPageTargets(_ queue: QueueStore, jobID: JobID) throws -> [PageID] {
        try queue.jobChanges(jobID: jobID).map { try $0.pageTargets() }.flatMap { $0 }
    }

    // MARK: - U5 (:761)

    @Test("U5 restart after conversion: the job is discovered, one conversion result, no duplicate page changes")
    func restartAfterConversionIsDiscoveredWithoutDuplicateWork() async throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }

        let wiki = fixture.wiki
        var jobID: JobID?
        var source: SourceID?
        do {
            let store = try fixture.openStore()
            let queue = try fixture.openQueue()
            let added = try fixture.addSource(store, bytes: "input", converted: "converted")
            source = added
            let item = try fixture.enqueueRunningIngestion(queue, source: added)
            jobID = item.jobID
            // Crash window: conversion committed (one Markdown version),
            // ingestion never began (no workspace), the stage marker still
            // says RUNNING.
            #expect(try store.processedMarkdownHistory(sourceID: added).count == 1)
            #expect(try store.ingestionWorkspace(for: item.id) == nil)
        }
        let job = try #require(jobID)
        let sourceID = try #require(source)

        // The server restarts with the ingestion queue quiescent, so the
        // recovery state is observed deterministically (the production
        // re-run needs an agent runtime this fixture does not carry).
        let queue = try fixture.openQueue()
        try queue.setQueueRunState(.ingestion, .paused)
        let store = try fixture.openStore()
        let provider = fixture.makeProvider(store: store, queue: queue)
        let engine = fixture.makeEngine(queue: queue, provider: provider)
        await engine.start()

        // Discovery: the job is found by its wiki — no ID was copied — and
        // its recorded state survived the restart (the stale RUNNING attempt
        // requeued, never reopened as RUNNING).
        let discovered = try queue.jobs(wikiID: wiki.id)
        #expect(discovered.count == 1)
        #expect(discovered.first?.id == job)
        #expect(discovered.first?.state == .queued)
        #expect(try queue.job(for: job)?.state == .queued)

        // One conversion result: the restart cycle appended no second
        // Markdown version.
        #expect(try store.processedMarkdownHistory(sourceID: sourceID).count == 1)

        // No duplicate page changes: nothing was published, twice or at all.
        #expect(try publicationRecords(queue, jobID: job).isEmpty)
        #expect(try allPageTargets(queue, jobID: job).isEmpty)
        _ = await engine.shutdownForHandoff()
    }

    // MARK: - U8 (:764)

    @Test("U8 five-page publication across a restart: ListJobChanges shows all five or none")
    func fivePagePublicationAcrossRestartShowsAllOrNone() async throws {
        // Arm A — the publication committed and its ledger record landed:
        // the change log carries all five pages (plus the index), before and
        // after a restart, exactly once each, in canonical order.
        do {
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
            for number in 1...5 {
                _ = try store.stageWorkspacePage(
                    workspaceID: workspace, pageID: PageID(rawValue: ULID.generate()),
                    title: "Page \(number)", body: "content",
                    author: nil, provenance: [], expectation: .unrestricted)
            }
            let merged = try DaemonQueueIngestionProvider.publishIngestion(in: store, workspaceID: workspace) {}
            DaemonQueueIngestionProvider.recordIngestionPublication(
                store: store, queueStore: queue, queueItemID: item.id, outcome: merged)

            let targets = try allPageTargets(queue, jobID: jobID)
            #expect(targets.count == 5)
            #expect(Set(targets).count == 5)
            queue.close()

            // Restart: the record survives the reopen — all five, still
            // once, pages by PageId ascending then the index.
            let reopened = try fixture.openQueue()
            let records = try publicationRecords(reopened, jobID: jobID)
            #expect(records.count == 1)
            #expect(try allPageTargets(reopened, jobID: jobID).count == 5)
            let detail = try #require(try records.first?.publicationDetail())
            let pageIDs = detail.changes.compactMap { target -> PageID? in
                if case .page(let pageID, _) = target { return pageID }
                return nil
            }
            #expect(pageIDs == pageIDs.sorted { $0.rawValue < $1.rawValue })
            #expect(detail.changes.last?.isIndex == true)
            #expect(pageIDs.count == 5)
        }

        // Arm B — the crash ate the ledger record (the merge committed, the
        // best-effort record never landed): ListJobChanges shows none, and
        // the restart publishes nothing again.
        do {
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
            for number in 1...5 {
                _ = try store.stageWorkspacePage(
                    workspaceID: workspace, pageID: PageID(rawValue: ULID.generate()),
                    title: "Crash \(number)", body: "content",
                    author: nil, provenance: [], expectation: .unrestricted)
            }
            _ = try DaemonQueueIngestionProvider.publishIngestion(in: store, workspaceID: workspace) {}
            try queue.setQueueRunState(.ingestion, .paused)

            let reopened = try fixture.openQueue()
            let provider = fixture.makeProvider(store: store, queue: reopened)
            let engine = fixture.makeEngine(queue: reopened, provider: provider)
            await engine.start()

            #expect(try publicationRecords(reopened, jobID: jobID).isEmpty)
            #expect(try allPageTargets(reopened, jobID: jobID).isEmpty)
            for number in 1...5 {
                let id = try #require(try store.resolveTitleToID("Crash \(number)"))
                #expect(try store.pageVersionHistory(pageID: id).count == 1)
            }
            _ = await engine.shutdownForHandoff()
        }
    }

    // MARK: - U27 (:783)

    @Test("U27 restart while a republish is enqueued, and while publication runs, with no cancel")
    func restartAroundTheRepublishPublishesOnceOrNotAtAll() async throws {
        // Arm A — the republish is enqueued (the resolution committed, the
        // crash ate the RPC before the republish entered): recovery
        // re-enqueues exactly one fresh attempt; nothing is published, and
        // the resolution stands.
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
            // The resolve flow's durable writes (receipt, resolved ledger
            // rows, job requeued) for EVERY target — then the crash, before
            // the republish.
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
            _ = try queue.setJobState(jobID, to: .queued)
            try queue.setQueueRunState(.ingestion, .paused)

            let reopened = try fixture.openQueue()
            let provider = fixture.makeProvider(store: store, queue: reopened)
            let engine = fixture.makeEngine(queue: reopened, provider: provider)
            await engine.start()

            // The resolution stands, and recovery enqueued exactly one
            // fresh republish attempt (restart row 3), publishing nothing.
            #expect(try reopened.resolutionReceipts(jobID: jobID).isEmpty == false)
            #expect(try reopened.jobConflicts(jobID: jobID, status: .unresolved).isEmpty)
            #expect(try reopened.job(for: jobID)?.state == .queued)
            let requeued = try #require(try reopened.getItem(item.id))
            #expect(requeued.state == .queued)
            #expect(requeued.attempt == item.attempt + 1)
            #expect(try publicationRecords(reopened, jobID: jobID).isEmpty)
            // Nothing published: every page's committed main head is
            // exactly the pre-crash version (workspace resolutions stage
            // proposals; they do not publish).
            for (pageID, head) in mainHeads {
                #expect(try store.pageHeadVersionID(pageID: pageID) == head)
            }
            _ = await engine.shutdownForHandoff()
        }

        // Arm B — the republish merge committed while the job was running,
        // then the crash: the pages publish exactly once, and recovery
        // without ledger proof closes the job NEEDS_REVIEW (never a second
        // publication).
        do {
            let fixture = try Fixture.make()
            defer { fixture.remove() }
            let store = try fixture.openStore()
            let queue = try fixture.openQueue()
            let (_, jobID, workspace, pageIDs) = try stageConflictedIngestion(fixture, store: store, queue: queue)
            var mainVersionCounts: [PageID: Int] = [:]
            for pageID in pageIDs {
                mainVersionCounts[pageID] = try store.pageVersionHistory(pageID: pageID).count
            }
            for review in try store.workspaceConflictReviews(workspaceID: workspace) {
                try store.resolveWorkspaceConflict(
                    workspaceID: workspace, pageID: review.pageID,
                    body: review.pageID == nil ? "human and agent" : "resolved page",
                    revision: review.revision)
            }
            _ = try queue.setJobState(jobID, to: .queued)
            _ = try queue.setJobState(jobID, to: .running)
            let merged = try store.workspaceRetryMergeRecordingVersions(workspaceID: workspace)
            #expect(!merged.pageCommits.isEmpty)

            let reopened = try fixture.openQueue()
            let provider = fixture.makeProvider(store: store, queue: reopened)
            let engine = fixture.makeEngine(queue: reopened, provider: provider)
            await engine.start()

            #expect(try reopened.job(for: jobID)?.state == .needsReview)
            for pageID in pageIDs {
                // The page published exactly once, on top of its main versions.
                #expect(try store.pageVersionHistory(pageID: pageID).count == mainVersionCounts[pageID]! + 1)
            }
            #expect(try store.getWikiIndex().body == "human and agent")
            _ = await engine.shutdownForHandoff()
        }
    }

    // MARK: - U28 (:784)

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

    // MARK: - U29 (:785)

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

    // MARK: - U30 (:786)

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

    // MARK: - U31 (:787)

    @Test("U31 restart after conversion committed before ingestion starts, stage still RUNNING: ingestion runs once, conversion is not repeated")
    func restartAfterConversionCommittedRunsIngestionOnce() async throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let store = try fixture.openStore()
        let queue = try fixture.openQueue()
        let source = try fixture.addSource(store, bytes: "input", converted: "converted")
        let item = try fixture.enqueueRunningIngestion(queue, source: source)
        let jobID = try #require(item.jobID)
        #expect(try store.ingestionWorkspace(for: item.id) == nil)

        let provider = fixture.makeProvider(store: store, queue: queue)
        let engine = fixture.makeEngine(queue: queue, provider: provider)
        await engine.start()
        await waitForTerminal(engine, item: item)

        // Ingestion ran once: the recovered item was claimed by the worker
        // exactly one more time (its attempt is preserved — the pre-crash
        // attempt left no stop-fact, so recovery does not mint a fresh one)
        // and settled once.
        let recovered = try #require(try queue.getItem(item.id))
        #expect(recovered.state == .failed)
        #expect(recovered.attempt == item.attempt)
        #expect(try queue.job(for: jobID)?.state == .failed)

        // Conversion is not repeated: the committed Markdown head is still
        // the only conversion result, and the store's page set is untouched.
        #expect(try store.processedMarkdownHistory(sourceID: source).count == 1)
        #expect(try store.resolveTitleToID("Anything") == nil)
        _ = await engine.shutdownForHandoff()
    }

    // MARK: - U32 (:788)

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

    // MARK: - U33 (:789)

    @Test("U33 running job's publication proven not committed at restart, no cancel: QUEUED with a fresh attempt")
    func provenNotCommittedRestartReturnsQueuedWithFreshAttempt() async throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let store = try fixture.openStore()
        let queue = try fixture.openQueue()
        let source = try fixture.addSource(store, bytes: "input")
        let item = try fixture.enqueueRunningIngestion(queue, source: source)
        let jobID = try #require(item.jobID)
        // The attempt's stop-fact proves the publication did not commit; no
        // cancel was recorded.
        DaemonQueueIngestionProvider.recordStoppedBeforePublication(
            queueStore: queue, queueItemID: item.id)
        try queue.setQueueRunState(.ingestion, .paused)

        let reopened = try fixture.openQueue()
        let provider = fixture.makeProvider(store: store, queue: reopened)
        let engine = fixture.makeEngine(queue: reopened, provider: provider)
        await engine.start()

        // QUEUED with a FRESH attempt, in the same recovery write that
        // closed the proven-not-committed attempt.
        #expect(try reopened.job(for: jobID)?.state == .queued)
        let recovered = try #require(try reopened.getItem(item.id))
        #expect(recovered.state == .queued)
        #expect(recovered.attempt == item.attempt + 1)
        #expect(try publicationRecords(reopened, jobID: jobID).isEmpty)
        #expect(try store.resolveTitleToID("Anything") == nil)
        // Idempotent: the fresh attempt carries no stop-fact to recover.
        #expect(try reopened.recoverInterruptedJobs() == 0)
        _ = await engine.shutdownForHandoff()
    }

    // MARK: - U37 (:793)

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

    // MARK: - U47 (:803)

    @Test("U47 restart after a resolution is committed and before the republish: the resolution stands and the pages publish once")
    func resolutionCommittedBeforeRepublishSurvivesRestartAndPublishesOnce() async throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let store = try fixture.openStore()
        let queue = try fixture.openQueue()
        let (item, jobID, workspace, pageIDs) = try stageConflictedIngestion(fixture, store: store, queue: queue)
        var mainVersionCounts: [PageID: Int] = [:]
        for pageID in pageIDs {
            mainVersionCounts[pageID] = try store.pageVersionHistory(pageID: pageID).count
        }
        // The resolution commits (the resolve flow's durable writes) for
        // EVERY target; the crash eats the RPC before the republish enters.
        let reviews = try store.workspaceConflictReviews(workspaceID: workspace)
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
        _ = try queue.setJobState(jobID, to: .queued)
        try queue.setQueueRunState(.ingestion, .paused)

        let reopened = try fixture.openQueue()
        let provider = fixture.makeProvider(store: store, queue: reopened)
        let engine = fixture.makeEngine(queue: reopened, provider: provider)
        await engine.start()

        // The resolution stands across the restart (receipt, resolved
        // ledger rows), and recovery enqueued the fresh republish attempt.
        #expect(try reopened.resolutionReceipts(jobID: jobID).isEmpty == false)
        #expect(try reopened.jobConflicts(jobID: jobID, status: .unresolved).isEmpty)
        let requeued = try #require(try reopened.getItem(item.id))
        #expect(requeued.state == .queued)
        #expect(requeued.attempt == item.attempt + 1)

        // The republish: the real re-merge the resolve flow drives, with
        // its own publication record and final state write (the flow's
        // QUEUED → RUNNING → SUCCEEDED ladder). The pages publish exactly
        // once.
        _ = try reopened.setJobState(jobID, to: .running)
        let merged = try store.workspaceRetryMergeRecordingVersions(workspaceID: workspace)
        try WikiApiJobOperations.recordPublication(jobID: jobID, merged: merged, queueStore: reopened)
        _ = try reopened.setJobState(jobID, to: .succeeded)

        #expect(try reopened.job(for: jobID)?.state == .succeeded)
        #expect(try store.getWikiIndex().body == "human and agent")
        for pageID in pageIDs {
            // The page published exactly once on top of its main versions.
            #expect(try store.pageVersionHistory(pageID: pageID).count == mainVersionCounts[pageID]! + 1)
        }
        #expect(try publicationRecords(reopened, jobID: jobID).count == 1)
        #expect(try allPageTargets(reopened, jobID: jobID).count == 1)
        _ = await engine.shutdownForHandoff()
    }

    // MARK: - Shared staging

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
}

extension JobPublicationTarget {
    /// True for the index target.
    fileprivate var isIndex: Bool {
        if case .index = self { return true }
        return false
    }
}
#endif
