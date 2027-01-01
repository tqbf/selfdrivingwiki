#if os(macOS)
import CryptoKit
import Foundation
import SQLite3
import Testing
import WikiAPIContract
import WikiDaemonGRPCContract
@testable import WikiDaemonGRPC
@testable import WikiFSCore
@testable import wikid

/// The `wiki.api.v1` conflict-resolution conformance scenarios (contract
/// § Conflict resolution and § Publication; unit table rows 9–13, 39,
/// 48–50, 52). Every scenario drives the REAL code the daemon runs: the
/// workspace merges are `GRDBWikiStore`'s own diff3 machinery, the conflicts
/// reach the job ledger through the ingestion provider's own recording
/// hooks, and every resolution drives `WikiApiJobOperations.resolve` with
/// `productionEngine` wired to the same store. No merge seam is stubbed —
/// resolved-text and which-pages-published assertions read the store.
@Suite(.serialized, .timeLimit(.minutes(10)))
struct WikiApiConformanceConflictTests {

    // MARK: - Fixture

    private struct Fixture {
        let directory: URL
        let store: GRDBWikiStore
        let queue: QueueStore
        let uploads: WikiApiUploadSessions
        let wikiID = WikiID(rawValue: ULID.generate())
        let caller = "conflict-fixture-user"
        let connectionID = "fixture-connection"
        /// The admitted caller the migrated job seams take (the command
        /// builders carry the same login/connection pair).
        var callerContext: WikiApiServiceProvider.JobCaller {
            .init(login: caller, connectionID: connectionID)
        }

        static func make() throws -> Fixture {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("wg-conflicts-\(UUID().uuidString)")
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            let store = try GRDBWikiStore(
                databaseURL: directory.appendingPathComponent("wiki.sqlite"))
            let queue = try QueueStore(
                databaseURL: directory.appendingPathComponent("queue.sqlite"))
            return Fixture(
                directory: directory, store: store, queue: queue,
                uploads: WikiApiUploadSessions())
        }

        func cleanup() {
            // Best-effort fixture cleanup; a leftover temp dir cannot fail
            // an assertion (the same pattern the socket harnesses use).
            // swiftlint:disable:next silent_try_optional
            try? FileManager.default.removeItem(at: directory)
        }

        // MARK: Sync store forwarders
        //
        // The class's own implementations — the same members the daemon's
        // adapters drive. From an async function body, Swift prefers the
        // WikiStore protocol's async default over the class's sync member,
        // so every store interaction an async test performs goes through
        // these sync helpers (a sync body always resolves the sync member).

        func addSourceFile(filename: String, data: Data) throws -> SourceSummary {
            try store.addSource(filename: filename, data: data)
        }

        func beginIngestion(
            attempt: QueueAttemptID, sources: [GRDBWikiStore.IngestionSource]
        ) throws -> WorkspaceID {
            try store.beginIngestionWorkspace(for: attempt, sources: sources, replacing: nil)
        }

        func newPage(title: String) throws -> PageID {
            try store.createPage(title: title).id
        }

        func appendMain(
            page: PageID, title: String, body: String, expectedHead: PageVersionID?
        ) throws {
            _ = try store.appendPageVersion(
                pageID: page, title: title, body: body,
                expectedHeadVersionID: expectedHead)
        }

        func head(_ page: PageID) throws -> PageVersionID? {
            try store.pageHeadVersionID(pageID: page)
        }

        func stagePage(workspace: WorkspaceID, page: PageID, title: String, body: String) throws {
            _ = try store.workspaceWritePage(
                workspaceID: workspace, pageID: page, title: title, body: body)
        }

        func setIndexBody(workspace: WorkspaceID, indexBody: String, base: String) throws {
            try store.setWorkspaceIndexBody(
                workspaceID: workspace, indexBody: indexBody, indexBaseVersion: base)
        }

        func indexBody() throws -> String {
            try store.getWikiIndex().body
        }

        func page(_ id: PageID) throws -> WikiPage {
            try store.getPage(id: id)
        }

        func pageBody(_ id: PageID) throws -> String {
            try store.getPage(id: id).bodyMarkdown
        }

        /// The committed version body a publication row names. The ledger's
        /// JSON record carries the version id as a page id string (the raw
        /// ULID compatibility contract) until the ledger grows its own
        /// page-version namespace.
        func versionBody(_ version: PageID) throws -> String? {
            try store.pageVersionBody(versionID: PageVersionID(rawValue: version.rawValue))
        }

        func markdownHistory(_ source: SourceID) throws -> [SourceMarkdownVersion] {
            try store.processedMarkdownHistory(sourceID: source)
        }

        func markdownHead(_ source: SourceID) throws -> SourceMarkdownVersion {
            try #require(try store.processedMarkdownHead(sourceID: source))
        }

        func removePage(_ id: PageID) throws {
            try store.deletePage(id: id)
        }

        func reviews(_ workspace: WorkspaceID) throws -> [WorkspaceConflictReview] {
            try store.workspaceConflictReviews(workspaceID: workspace)
        }

        func resolveWorkspace(
            workspace: WorkspaceID, page: PageID, body: String, revision: String
        ) throws {
            try store.resolveWorkspaceConflict(
                workspaceID: workspace, pageID: page, body: body, revision: revision)
        }
    }

    /// One ingestion job staged the way the daemon stages it: the ledger job
    /// row linked to the queue item, the ingestion workspace, the agent's
    /// proposals, and the REAL publication drive (the provider's own merge +
    /// ledger-recording hooks). A conflicted publication parks the workspace
    /// and records the ledger conflicts (the job is AWAITING_INPUT); a clean
    /// one records the publication row.
    private struct StagedJob {
        let fixture: Fixture
        let sourceID: SourceID
        let jobID: JobID
        let itemID: QueueItem.ID
        let workspaceID: WorkspaceID
        /// Every staged page, in fixture order.
        let pages: [PageID]
        /// The pages whose publication conflicts (same line).
        let conflictPages: [PageID]
        /// The staged (unresolved) conflicts of the ledger.
        let conflicts: [JobConflictRecord]

        /// The ledger's unresolved conflict for one target.
        func conflict(for page: PageID) throws -> JobConflictRecord {
            try #require(self.conflicts.first { $0.targetPageID == page })
        }

        /// The ledger's unresolved wiki-index conflict.
        var indexConflict: JobConflictRecord? {
            conflicts.first { $0.targetPageID == nil }
        }
    }

    /// How the wiki-index target is staged.
    private enum IndexMode {
        /// No index proposal.
        case untouched
        /// The agent edits a line main never touches (clean merge).
        case agentDisjointEdit
        /// The agent and the user edit the SAME index line (conflict).
        case conflict
    }

    /// Stage an ingestion job. `conflictPageBodies` pages get a same-line
    /// agent proposal and a same-line user edit (the merge parks them);
    /// `agentOnlyPageBodies` pages get an agent-only proposal main never
    /// touches (the merge fast-forwards them once the conflicts resolve).
    private func stageConflictedJob(
        conflictPageBodies: [String] = [],
        agentOnlyPageBodies: [String] = [],
        indexMode: IndexMode = .untouched,
        seedMarkdown: Bool = false
    ) throws -> StagedJob {
        let fixture = try Fixture.make()
        let source = try fixture.store.addSource(
            filename: "submission.md", data: Data("submission bytes".utf8))
        if seedMarkdown {
            _ = try fixture.store.appendProcessedMarkdown(
                sourceID: source.id, content: "# Converted submission",
                origin: .extraction, note: nil)
        }
        let item = try fixture.queue.enqueue(QueueItemRequest(
            queue: .ingestion, wikiID: fixture.wikiID,
            payload: QueueItemPayload(sourceIDs: [source.id])))
        try fixture.queue.markRunning(id: item.id, providerID: .init(rawValue: "fixture"))
        let attempt = QueueAttemptID(itemID: item.id, attempt: item.attempt)
        let workspace = try fixture.store.beginIngestionWorkspace(
            for: attempt, sources: [.init(source)], replacing: nil)

        var pages: [PageID] = []
        var conflictPages: [PageID] = []
        for (index, body) in conflictPageBodies.enumerated() {
            let page = try stagedPage(fixture, index: index, body: body)
            // The agent rewrote the page's shared line.
            _ = try fixture.store.workspaceWritePage(
                workspaceID: workspace, pageID: page,
                title: "Page \(index)",
                body: body.replacingOccurrences(of: "shared", with: "agent"))
            // The user's edit lands on main while the job runs: the SAME
            // line moves, so the merge parks a conflict.
            _ = try fixture.store.appendPageVersion(
                pageID: page, title: "Page \(index)",
                body: body.replacingOccurrences(of: "shared", with: "user"),
                expectedHeadVersionID: try fixture.store.pageHeadVersionID(pageID: page))
            pages.append(page)
            conflictPages.append(page)
        }
        for (index, body) in agentOnlyPageBodies.enumerated() {
            let page = try stagedPage(
                fixture, index: conflictPageBodies.count + index, body: body)
            // The agent-only proposal main never touches: the publication
            // fast-forwards it once the conflicts resolve.
            _ = try fixture.store.workspaceWritePage(
                workspaceID: workspace, pageID: page,
                title: "Page \(conflictPageBodies.count + index)",
                body: "\(body)-agent-edit")
            pages.append(page)
        }

        switch indexMode {
        case .untouched:
            break
        case .agentDisjointEdit, .conflict:
            // Seed a multi-line main index so the line-wise edit modes have
            // a "Line Two" to rewrite.
            try fixture.store.updateWikiIndex(
                body: "# Index\n\nLine One\nLine Two\nLine Three")
            let seeded = try fixture.store.getWikiIndex().body
            // The agent rewrites "Line Two" of the staged index.
            try fixture.store.setWorkspaceIndexBody(
                workspaceID: workspace,
                indexBody: seeded.replacingOccurrences(
                    of: "Line Two", with: "Line Two agent"),
                indexBaseVersion: seeded)
            if indexMode == .conflict {
                // The user rewrites the same line on main between staging
                // and publication.
                try fixture.store.updateWikiIndex(
                    body: seeded.replacingOccurrences(
                        of: "Line Two", with: "Line Two user"))
            }
        }

        // The REAL publication drive: the provider's own merge + ledger
        // recording hooks. A conflict parks the workspace (the merge throws
        // the provider's did-not-merge failure and keeps the parked state).
        let job = try #require(try fixture.queue.job(forQueueItemID: item.id))
        let conflicts: [JobConflictRecord]
        do {
            let published = try DaemonQueueIngestionProvider.publishIngestion(
                in: fixture.store, workspaceID: workspace) {}
            DaemonQueueIngestionProvider.recordIngestionPublication(
                store: fixture.store, queueStore: fixture.queue,
                queueItemID: item.id, outcome: published)
            conflicts = []
        } catch {
            guard try fixture.store.workspaceSummary(id: workspace)?.status == .conflicted
            else { throw error }
            DaemonQueueIngestionProvider.recordIngestionConflicts(
                store: fixture.store, queueStore: fixture.queue,
                workspaceID: workspace, queueItemID: item.id)
            conflicts = try fixture.queue.jobConflicts(jobID: job.id, status: .unresolved)
            #expect(!conflicts.isEmpty, "the park must record ledger conflicts")
        }

        return StagedJob(
            fixture: fixture, sourceID: source.id, jobID: job.id, itemID: item.id,
            workspaceID: workspace, pages: pages, conflictPages: conflictPages,
            conflicts: conflicts)
    }

    /// One main page.
    private func stagedPage(
        _ fixture: Fixture, index: Int, body: String
    ) throws -> PageID {
        let page = try fixture.store.createPage(title: "Page \(index)")
        _ = try fixture.store.appendPageVersion(
            pageID: page.id, title: "Page \(index)", body: body,
            expectedHeadVersionID: nil)
        return page.id
    }

    /// A multi-line main index the index modes can edit line-wise.
    private func seedIndex(_ fixture: Fixture) throws {
        try fixture.store.updateWikiIndex(
            body: "# Index\n\nLine One\nLine Two\nLine Three")
    }

    // MARK: - Resolve harness

    /// The REAL engine wiring the daemon uses, pointed at this fixture's
    /// store. The enqueue seam records an issue if the resolve flow ever
    /// tried to enqueue (it must not — a resolution only changes the
    /// proposal set and republishes the same workspace).
    private func makeEngine(_ fixture: Fixture) -> WikiApiJobEngine {
        WikiApiJobOperations.productionEngine(
            handlers: .init(listWikis: { AppDaemonListWikisReply() }),
            storeResolver: { _ in fixture.store },
            enqueueRequest: { _, _, _ in
                throw WikiApiFailure(
                    code: .internalError, reason: .unavailable,
                    message: "the resolve flow must never enqueue")
            })
    }

    /// The 64-character lowercase hex token as the raw bytes the wire
    /// carries (the provider hands `ResolveCommand.revision` the decoded
    /// bytes; `WikiApiJobOperations.hexStringDigest` re-encodes them to the
    /// ledger's hex form).
    private func hexData(_ hex: String) -> Data {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex,
              let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex),
              let byte = UInt8(hex[index ..< next], radix: 16) {
            bytes.append(byte)
            index = next
        }
        return Data(bytes)
    }

    private func resolveCommand(
        _ staged: StagedJob, target: WikiApiServiceProvider.Jobs.ConflictTarget,
        revisionHex: String, resolution: WikiApiServiceProvider.Jobs.ResolutionArm
    ) -> WikiApiServiceProvider.Jobs.ResolveCommand {
        .init(
            caller: .init(login: staged.fixture.caller, connectionID: "fixture-connection"),
            wikiID: staged.fixture.wikiID.rawValue, jobID: staged.jobID.rawValue,
            target: target, revision: hexData(revisionHex), resolution: resolution)
    }

    private func conflictTextCommand(
        _ staged: StagedJob, target: WikiApiServiceProvider.Jobs.ConflictTarget,
        role: WikiApiServiceProvider.Jobs.ConflictTextRole, revisionHex: String
    ) -> WikiApiServiceProvider.Jobs.ConflictTextCommand {
        .init(
            caller: .init(login: staged.fixture.caller, connectionID: "fixture-connection"),
            wikiID: staged.fixture.wikiID.rawValue, jobID: staged.jobID.rawValue,
            target: target, role: role, revision: hexData(revisionHex))
    }

    /// Drive the REAL resolve flow.
    private func resolve(
        _ staged: StagedJob, target: WikiApiServiceProvider.Jobs.ConflictTarget,
        revisionHex: String, resolution: WikiApiServiceProvider.Jobs.ResolutionArm
    ) async throws -> WikiApiServiceProvider.JobRecord {
        try await WikiApiJobOperations.resolve(
            staged.fixture.callerContext,
            resolveCommand(staged, target: target, revisionHex: revisionHex, resolution: resolution),
            queueStore: staged.fixture.queue,
            uploadSessions: staged.fixture.uploads,
            engine: makeEngine(staged.fixture))
    }

    /// Drive the REAL resolve flow and return the typed failure it threw.
    private func resolveExpectingFailure(
        _ staged: StagedJob, target: WikiApiServiceProvider.Jobs.ConflictTarget,
        revisionHex: String, resolution: WikiApiServiceProvider.Jobs.ResolutionArm
    ) async -> WikiApiFailure? {
        do {
            _ = try await resolve(
                staged, target: target, revisionHex: revisionHex, resolution: resolution)
            return nil
        } catch let failure as WikiApiFailure {
            return failure
        } catch {
            Issue.record("unexpected non-typed failure: \(error)")
            return nil
        }
    }

    /// Drive the REAL conflict-text read.
    private func readConflictText(
        _ staged: StagedJob, target: WikiApiServiceProvider.Jobs.ConflictTarget,
        role: WikiApiServiceProvider.Jobs.ConflictTextRole, revisionHex: String
    ) throws -> String {
        let bytes = try WikiApiJobOperations.conflictText(
            conflictTextCommand(staged, target: target, role: role, revisionHex: revisionHex),
            queueStore: staged.fixture.queue)
        return String(decoding: bytes.data, as: UTF8.self)
    }

    /// Drive the REAL conflict-text read and return the typed failure.
    private func readExpectingFailure(
        _ staged: StagedJob, target: WikiApiServiceProvider.Jobs.ConflictTarget,
        role: WikiApiServiceProvider.Jobs.ConflictTextRole, revisionHex: String
    ) throws -> WikiApiFailure? {
        do {
            _ = try readConflictText(
                staged, target: target, role: role, revisionHex: revisionHex)
            return nil
        } catch let failure as WikiApiFailure {
            return failure
        } catch {
            Issue.record("unexpected non-typed failure: \(error)")
            return nil
        }
    }

    /// Seal one upload through the REAL session store (begin → write →
    /// finish) and return its id and raw digest bytes.
    @discardableResult
    private func sealUpload(
        _ staged: StagedJob, requestID: String, body: String
    ) throws -> (uploadID: String, sha256: Data) {
        let bytes = Data(body.utf8)
        let digest = Data(SHA256.hash(data: bytes))
        let begin = try staged.fixture.uploads.begin(
            caller: staged.fixture.caller, wikiID: staged.fixture.wikiID.rawValue,
            uploadRequestID: requestID, displayName: "merged.md",
            mediaType: "text/markdown", totalBytes: UInt64(bytes.count))
        _ = try staged.fixture.uploads.write(
            caller: staged.fixture.caller, wikiID: staged.fixture.wikiID.rawValue,
            uploadID: begin.uploadID, offset: 0, data: bytes)
        _ = try staged.fixture.uploads.finish(
            caller: staged.fixture.caller, wikiID: staged.fixture.wikiID.rawValue,
            uploadID: begin.uploadID, sha256: digest)
        return (begin.uploadID, digest)
    }

    /// Read one sealed upload and return the typed failure it threw. A
    /// consumed upload answers `REASON_UPLOAD_NOT_FOUND`; a still-sealed one
    /// reads back its bytes.
    private func readSealedUploadExpectingFailure(
        _ staged: StagedJob, uploadID: String
    ) throws -> WikiApiFailure? {
        do {
            _ = try staged.fixture.uploads.sealedBytes(
                caller: staged.fixture.caller, wikiID: staged.fixture.wikiID.rawValue,
                uploadID: uploadID)
            return nil
        } catch let failure as WikiApiFailure {
            return failure
        } catch {
            Issue.record("unexpected non-typed failure: \(error)")
            return nil
        }
    }

    /// The ledger's publication change row (the ListJobChanges source).
    private func publicationTargets(_ staged: StagedJob) throws -> [JobPublicationTarget] {
        let changes = try staged.fixture.queue.jobChanges(jobID: staged.jobID)
        let detail = try #require(changes.last { $0.detail != nil }?.detail)
        return try JSONDecoder().decode(JobPublicationDetail.self, from: Data(detail.utf8)).changes
    }

    private func pageTargets(_ targets: [JobPublicationTarget]) -> [PageID] {
        targets.compactMap {
            if case .page(let pageID, _) = $0 { return pageID } else { return nil }
        }
    }

    // MARK: - U9: disjoint edits merge, all five pages publish

    /// U9 (:765) — a user edits a different paragraph than the agent: both
    /// edits merge, and all five page targets publish (the publication's
    /// own commit record names every page plus the index).
    @Test func U9_disjointUserAndAgentEditsMergeAndAllFivePagesPublish() async throws {
        let fixture = try Fixture.make()
        defer { fixture.cleanup() }
        try seedIndex(fixture)

        let source = try fixture.addSourceFile(
            filename: "submission.md", data: Data("submission bytes".utf8))
        let item = try fixture.queue.enqueue(QueueItemRequest(
            queue: .ingestion, wikiID: fixture.wikiID,
            payload: QueueItemPayload(sourceIDs: [source.id])))
        try fixture.queue.markRunning(id: item.id, providerID: .init(rawValue: "fixture"))
        let attempt = QueueAttemptID(itemID: item.id, attempt: item.attempt)
        let workspace = try fixture.beginIngestion(
            attempt: attempt, sources: [.init(source)])

        // Four existing pages + one created page = the job's five page
        // targets. The agent edits each; the user then edits page 3 in a
        // DISJOINT paragraph (a different line) while the job runs.
        var pages: [PageID] = []
        for index in 0 ..< 4 {
            let page = try fixture.newPage(title: "Page \(index)")
            try fixture.appendMain(
                page: page, title: "Page \(index)",
                body: "top\(index)\nmiddle\(index)\nfar\(index)\nbottom\(index)",
                expectedHead: nil)
            try fixture.stagePage(
                workspace: workspace, page: page, title: "Page \(index)",
                body: "top\(index)\nmiddle\(index) agent\nfar\(index)\nbottom\(index)")
            pages.append(page)
        }
        // The user's disjoint paragraph edit lands on page 3's LAST line —
        // a full paragraph away from the agent's second-line edit.
        let mergePage = pages[3]
        try fixture.appendMain(
            page: mergePage, title: "Page 3",
            body: "top3\nmiddle3\nfar3\nbottom3 user",
            expectedHead: try fixture.head(mergePage))
        // The agent's created page.
        let created = PageID(rawValue: ULID.generate())
        try fixture.stagePage(
            workspace: workspace, page: created, title: "Page 4",
            body: "created page body")
        pages.append(created)
        // A disjoint index edit: the agent rewrites Line Two, main stands still.
        let mainIndex = try fixture.indexBody()
        try fixture.setIndexBody(
            workspace: workspace,
            indexBody: mainIndex.replacingOccurrences(of: "Line Two", with: "Line Two agent"),
            base: mainIndex)

        // The REAL publication drive: the merge commits all five pages plus
        // the index, and the provider's own hook records the publication.
        let published = try DaemonQueueIngestionProvider.publishIngestion(
            in: fixture.store, workspaceID: workspace) {}
        let job = try #require(try fixture.queue.job(forQueueItemID: item.id))
        DaemonQueueIngestionProvider.recordIngestionPublication(
            store: fixture.store, queueStore: fixture.queue,
            queueItemID: item.id, outcome: published)

        // Both edits merged on the disjoint page; the agent's text is on the
        // others; the created page exists; the index merged.
        let mergedBody = try fixture.pageBody(mergePage)
        #expect(mergedBody.contains("middle3 agent"))
        #expect(mergedBody.contains("bottom3 user"))
        for (index, page) in pages.enumerated() where index < 3 {
            #expect(try fixture.pageBody(page).contains("middle\(index) agent"))
        }
        #expect(try fixture.pageBody(created) == "created page body")
        #expect(try fixture.indexBody().contains("Line Two agent"))

        // All five page targets publish, then the index (canonical order).
        let changes = try fixture.queue.jobChanges(jobID: job.id)
        let detail = try #require(changes.last { $0.detail != nil }?.detail)
        let recorded = try JSONDecoder().decode(
            JobPublicationDetail.self, from: Data(detail.utf8)).changes
        #expect(Set(pageTargets(recorded)) == Set(pages))
        #expect(pageTargets(recorded) == pageTargets(recorded).sorted { $0.rawValue < $1.rawValue })
        #expect(recorded.contains { if case .index = $0 { return true } else { return false } })
    }

    // MARK: - U10: same-line conflict parks, everything preserved

    /// U10 (:766) — a user and the agent edit the same line: no page
    /// publishes (the whole publication blocks), the job is AWAITING_INPUT
    /// (not NEEDS_REVIEW), and the user's edit, the proposals, and the
    /// converted Markdown are preserved.
    @Test func U10_sameLineConflictParksJobAndPreservesEditsProposalsAndMarkdown() throws {
        let staged = try stageConflictedJob(
            conflictPageBodies: ["top\nshared\nbottom"],
            agentOnlyPageBodies: ["clean page"],
            indexMode: .untouched, seedMarkdown: true)
        defer { staged.fixture.cleanup() }
        let fixture = staged.fixture

        // No page publishes: the conflicting page keeps the user's text and
        // the agent-only page's commit rolled back with the whole merge.
        let conflictPage = staged.conflictPages[0]
        #expect(try fixture.store.getPage(id: conflictPage).bodyMarkdown == "top\nuser\nbottom")
        #expect(try fixture.store.getPage(id: staged.pages[1]).bodyMarkdown == "clean page")

        // The job is AWAITING_INPUT, never NEEDS_REVIEW.
        let job = try #require(try fixture.queue.job(for: staged.jobID))
        #expect(job.state == .awaitingInput)
        #expect(job.state != .needsReview)

        // The proposals are preserved: the workspace reviews still carry the
        // staged texts, and the ledger copied them verbatim.
        let reviews = try fixture.store.workspaceConflictReviews(workspaceID: staged.workspaceID)
        let review = try #require(reviews.first { $0.pageID == conflictPage })
        #expect(review.proposed == "top\nagent\nbottom")
        #expect(review.main == "top\nuser\nbottom")
        #expect(review.base == "top\nshared\nbottom")
        let ledger = try staged.conflict(for: conflictPage)
        #expect(ledger.proposedText == review.proposed)
        #expect(ledger.currentText == review.main)
        #expect(ledger.baseText == review.base)

        // The converted Markdown is preserved (it commits separately and
        // stays readable in every state).
        let history = try fixture.store.processedMarkdownHistory(sourceID: staged.sourceID)
        #expect(history.count == 1)
        let head = try #require(try fixture.store.processedMarkdownHead(sourceID: staged.sourceID))
        #expect(head.content == "# Converted submission")
    }

    // MARK: - U11: resolve every conflict succeeds

    /// U11 (:767) — resolve every conflict: the job succeeds; the
    /// publication lists each published target with the resolved text and
    /// omits the KeepCurrent index; one conversion output exists and no
    /// second agent run happens (the republish drives only store merges).
    @Test func U11_resolvingEveryConflictSucceedsListsResolvedTextOmitsKeepCurrent() async throws {
        let staged = try stageConflictedJob(
            conflictPageBodies: ["top\nshared\nbottom"],
            agentOnlyPageBodies: [],
            indexMode: .conflict, seedMarkdown: true)
        defer { staged.fixture.cleanup() }
        let fixture = staged.fixture
        let page = staged.conflictPages[0]

        // Resolve the page with a merged body, the index with KeepCurrent.
        let pageToken = try staged.conflict(for: page).revision
        let indexToken = try #require(staged.indexConflict?.revision)
        let attemptBefore = try #require(try fixture.queue.getItem(staged.itemID)).attempt
        let resolved = try await resolve(
            staged, target: .page(page.rawValue), revisionHex: pageToken,
            resolution: .mergedBody(inline: Data("resolved page body\n".utf8)))
        // The index is still outstanding: the job stays AWAITING_INPUT.
        #expect(resolved.state == "AWAITING_INPUT")
        _ = try await resolve(
            staged, target: .index, revisionHex: indexToken, resolution: .keepCurrent)

        // The job succeeded and the publication lists ONLY the page target
        // (the KeepCurrent index commits no version and is absent).
        let job = try #require(try fixture.queue.job(for: staged.jobID))
        // Clause "The job succeeds".
        #expect(job.state == .succeeded)

        // Clause "`ListJobChanges` lists each published target with the
        // resolved text and omits `KeepCurrent` targets" — through the REAL
        // ListJobChanges seam the provider serves, not a ledger decode: the
        // reply's page change names the committed version, and the text of
        // THAT version — the one the publication record carries — is the
        // resolved text (the proto's JobChange carries page_version, "read
        // it through ReadContent or GetPage(version:)").
        let changesReply = try WikiApiJobOperations.listChanges(
            .init(
                caller: .init(login: fixture.caller, connectionID: "fixture-connection"),
                wikiID: fixture.wikiID.rawValue, jobID: staged.jobID.rawValue,
                pageSize: 50, cursor: nil),
            queueStore: fixture.queue)
        let changes = changesReply.changes
        #expect(changes.count == 1)
        let change = try #require(changes.first)
        // Clause "omits `KeepCurrent` targets": the reply has no index
        // target and no other page — the withdrawn index and the withdrawn
        // proposal are absent from the served list.
        #expect(change.pageID == page.rawValue)
        #expect(change.indexVersion == nil)
        #expect(change.pageVersionID != nil)
        // Clause "with the resolved text": the version the change carries
        // resolves to the resolved body.
        let servedVersion = try #require(change.pageVersionID)
        #expect(try fixture.versionBody(PageID(rawValue: servedVersion))
            == "resolved page body\n")

        // The resolved TEXT is what committed (the store and the ledger's
        // own commit record agree with the served list).
        #expect(try fixture.pageBody(page) == "resolved page body\n")
        let targets = try publicationTargets(staged)
        #expect(targets.count == 1)
        guard case .page(let publishedPage, let versionID) = try #require(targets.first) else {
            Issue.record("expected a page target")
            return
        }
        #expect(publishedPage == page)
        let version = try #require(versionID)
        #expect(try fixture.versionBody(version) == "resolved page body\n")

        // One conversion output exists (no second conversion), and the queue
        // item's attempt never advanced (no second agent run — the
        // republish drove only store merges).
        let history = try fixture.markdownHistory(staged.sourceID)
        #expect(history.count == 1)
        let item = try #require(try fixture.queue.getItem(staged.itemID))
        #expect(item.attempt == attemptBefore)
    }

    // MARK: - U12: stale revision resolve and conflict-text read

    /// U12 (:768) — resolve with a stale revision, or read a conflict text
    /// with one: REASON_CONFLICT_CHANGED, the job unchanged, and after the
    /// republish re-conflicts the target the fresh list shows a new token.
    @Test func U12_staleRevisionRefusedJobUnchangedAndNewListShowsNewToken() async throws {
        let staged = try stageConflictedJob(
            conflictPageBodies: ["top\nshared one\nbottom", "top\nshared two\nbottom"],
            agentOnlyPageBodies: [], indexMode: .untouched)
        defer { staged.fixture.cleanup() }
        let fixture = staged.fixture
        let (pageOne, pageTwo) = (staged.conflictPages[0], staged.conflictPages[1])
        let tokenOne = try staged.conflict(for: pageOne).revision
        let tokenTwo = try staged.conflict(for: pageTwo).revision

        // Resolve page one: its decision commits; page two still blocks the
        // republish, so the job stays AWAITING_INPUT.
        let afterFirst = try await resolve(
            staged, target: .page(pageOne.rawValue), revisionHex: tokenOne,
            resolution: .acceptProposed)
        #expect(afterFirst.state == "AWAITING_INPUT")

        // The user's edit lands on page one's shared line while the job
        // waits (this is what re-conflicts page one at the republish).
        try fixture.appendMain(
            page: pageOne, title: "Page 0",
            body: "top\nshared one user-edit\nbottom",
            expectedHead: try fixture.head(pageOne))

        // A stale revision on a resolve (page one's token on page two's
        // target — a real token the client holds, no receipt under it) is
        // REASON_CONFLICT_CHANGED and changes nothing.
        let staleResolve = await resolveExpectingFailure(
            staged, target: .page(pageTwo.rawValue), revisionHex: tokenOne,
            resolution: .acceptProposed)
        #expect(staleResolve?.reason == .conflictChanged)
        let jobAfterRefusal = try #require(try fixture.queue.job(for: staged.jobID))
        #expect(jobAfterRefusal.state == .awaitingInput)
        #expect(try fixture.queue.resolutionReceipt(
            jobID: staged.jobID, target: pageTwo.rawValue,
            reviewedRevision: tokenOne) == nil)

        // A stale revision on a conflict-TEXT read fails the same way; the
        // current token still reads.
        let staleRead = try readExpectingFailure(
            staged, target: .page(pageTwo.rawValue), role: .proposed, revisionHex: tokenOne)
        #expect(staleRead?.reason == .conflictChanged)
        #expect(try readConflictText(
            staged, target: .page(pageTwo.rawValue), role: .proposed,
            revisionHex: tokenTwo) == "top\nagent two\nbottom")

        // Resolving page two with ITS token commits the decision; the
        // republish re-conflicts page one (the user's edit moved its shared
        // line), so the job returns to AWAITING_INPUT with a fresh list.
        let afterSecond = try await resolve(
            staged, target: .page(pageTwo.rawValue), revisionHex: tokenTwo,
            resolution: .acceptProposed)
        #expect(afterSecond.state == "AWAITING_INPUT")

        // The new list shows page one under a NEW token (generation 2).
        let unresolved = try fixture.queue.jobConflicts(jobID: staged.jobID, status: .unresolved)
        #expect(unresolved.map { $0.targetPageID } == [pageOne])
        let fresh = try #require(unresolved.first)
        #expect(fresh.generation == 2)
        #expect(fresh.revision != tokenOne)
        #expect(fresh.currentText == "top\nshared one user-edit\nbottom")
        // The whole republish rolled back: page two's commit rolled back
        // with page one's re-conflict (the whole page set or none) — page
        // two keeps the user's text, not the agent's proposal.
        #expect(try fixture.pageBody(pageTwo) == "top\nuser two\nbottom")
    }

    // MARK: - U13: keep one page, accept another

    /// U13 (:769) — keep the user's edit on one page and accept the agent's
    /// on another: both apply, and the other pages publish.
    @Test func U13_keepOnePageAndAcceptAnotherBothApplyOthersPublish() async throws {
        let staged = try stageConflictedJob(
            conflictPageBodies: ["top\nshared one\nbottom", "top\nshared two\nbottom"],
            agentOnlyPageBodies: ["clean page"],
            indexMode: .untouched)
        defer { staged.fixture.cleanup() }
        let fixture = staged.fixture
        let (pageOne, pageTwo) = (staged.conflictPages[0], staged.conflictPages[1])
        let tokenOne = try staged.conflict(for: pageOne).revision
        let tokenTwo = try staged.conflict(for: pageTwo).revision

        // Keep the user's edit on page one, accept the agent's on page two.
        _ = try await resolve(
            staged, target: .page(pageOne.rawValue), revisionHex: tokenOne,
            resolution: .keepCurrent)
        let jobRecord = try await resolve(
            staged, target: .page(pageTwo.rawValue), revisionHex: tokenTwo,
            resolution: .acceptProposed)
        #expect(jobRecord.state == "SUCCEEDED")

        // Both decisions applied: page one keeps the user's text, page two
        // carries the agent's.
        #expect(try fixture.pageBody(pageOne) == "top\nuser one\nbottom")
        #expect(try fixture.pageBody(pageTwo) == "top\nagent two\nbottom")

        // The publication lists the accepted page and the agent-only page;
        // the kept target commits no version and is absent.
        let targets = try publicationTargets(staged)
        #expect(Set(pageTargets(targets)) == Set([pageTwo, staged.pages[2]]))
        #expect(pageTargets(targets).contains(pageOne) == false)
    }

    // MARK: - U39: replay a resolution with an uploaded body

    /// U39 (:795) — replay a resolution with an uploaded body after it
    /// committed: the identical (upload, digest) replay returns the current
    /// Job and changes nothing; a different body under the same target and
    /// revision is REASON_INVALID_REQUEST. The replay digest is computed
    /// from the command's own arm, never from staged bytes, so the replay
    /// answers after the upload was consumed.
    @Test func U39_uploadedBodyReplayReturnsJobForIdenticalBodyInvalidRequestOtherwise() async throws {
        let staged = try stageConflictedJob(
            conflictPageBodies: ["top\nshared\nbottom"],
            agentOnlyPageBodies: [], indexMode: .untouched)
        defer { staged.fixture.cleanup() }
        let fixture = staged.fixture
        let page = staged.conflictPages[0]
        let token = try staged.conflict(for: page).revision

        let upload = try sealUpload(staged, requestID: "req-u39", body: "merged via upload\n")
        let committed = try await resolve(
            staged, target: .page(page.rawValue), revisionHex: token,
            resolution: .mergedBodyUpload(uploadID: upload.uploadID, sha256: upload.sha256))
        #expect(committed.state == "SUCCEEDED")
        #expect(try fixture.pageBody(page) == "merged via upload\n")

        // The committing resolution CONSUMED the upload (one sealed upload
        // backs exactly one resolution): every later read of it answers
        // REASON_UPLOAD_NOT_FOUND.
        let consumed = try readSealedUploadExpectingFailure(staged, uploadID: upload.uploadID)
        #expect(consumed?.reason == .uploadNotFound)

        // The identical replay (same upload id and digest under the same
        // target and revision) returns the current Job — AFTER the upload
        // was consumed and after the job left AWAITING_INPUT — and creates
        // no second receipt: the replay digest is computed from the
        // command's own arm, never from staged bytes.
        let replayed = try await resolve(
            staged, target: .page(page.rawValue), revisionHex: token,
            resolution: .mergedBodyUpload(uploadID: upload.uploadID, sha256: upload.sha256))
        #expect(replayed.state == "SUCCEEDED")
        #expect(try fixture.queue.resolutionReceipts(jobID: staged.jobID).count == 1)

        // A different body under the same target and revision is
        // REASON_INVALID_REQUEST and changes nothing — and the losing
        // replay consumes nothing: the second upload stays sealed.
        let other = try sealUpload(staged, requestID: "req-u39-other", body: "a different body\n")
        let mismatch = await resolveExpectingFailure(
            staged, target: .page(page.rawValue), revisionHex: token,
            resolution: .mergedBodyUpload(uploadID: other.uploadID, sha256: other.sha256))
        #expect(mismatch?.reason == .invalidRequest)
        #expect(try fixture.pageBody(page) == "merged via upload\n")
        #expect(try fixture.queue.resolutionReceipts(jobID: staged.jobID).count == 1)
        #expect(try fixture.uploads.sealedBytes(
            caller: fixture.caller, wikiID: fixture.wikiID.rawValue,
            uploadID: other.uploadID).bytes == Data("a different body\n".utf8))
    }

    // MARK: - U48/U49: re-conflict after a republish

    /// Stage the re-conflict flow both units share: two same-line conflicts;
    /// page one resolves (no republish — page two blocks); the user's edit
    /// lands on page one; page two resolves and the republish re-conflicts
    /// page one, returning the job to AWAITING_INPUT with the fresh
    /// generation-2 list.
    private func stageReConflictedJob() async throws -> StagedJob {
        let staged = try stageConflictedJob(
            conflictPageBodies: ["top\nshared one\nbottom", "top\nshared two\nbottom"],
            agentOnlyPageBodies: [], indexMode: .untouched)
        let fixture = staged.fixture
        let (pageOne, pageTwo) = (staged.conflictPages[0], staged.conflictPages[1])
        _ = try await resolve(
            staged, target: .page(pageOne.rawValue),
            revisionHex: try staged.conflict(for: pageOne).revision,
            resolution: .acceptProposed)
        try fixture.appendMain(
            page: pageOne, title: "Page 0",
            body: "top\nshared one user-edit\nbottom",
            expectedHead: try fixture.head(pageOne))
        _ = try await resolve(
            staged, target: .page(pageTwo.rawValue),
            revisionHex: try staged.conflict(for: pageTwo).revision,
            resolution: .acceptProposed)
        return staged
    }

    /// U48 (:804) — replay a resolution with an old token after its target
    /// conflicted again: the old record returns the current Job and changes
    /// nothing; a NEW resolution with the old token is refused.
    @Test func U48_oldTokenReplayAfterReConflictReturnsJobAndNewResolutionNeedsNewToken() async throws {
        let staged = try await stageReConflictedJob()
        defer { staged.fixture.cleanup() }
        let fixture = staged.fixture
        let pageOne = staged.conflictPages[0]
        let oldToken = try staged.conflict(for: pageOne).revision
        let receiptsBefore = try fixture.queue.resolutionReceipts(jobID: staged.jobID).count

        // The old record answers the replay with the current Job (the job
        // re-entered AWAITING_INPUT) and nothing changes.
        let replayed = try await resolve(
            staged, target: .page(pageOne.rawValue), revisionHex: oldToken,
            resolution: .acceptProposed)
        #expect(replayed.state == "AWAITING_INPUT")
        #expect(try fixture.queue.resolutionReceipts(jobID: staged.jobID).count == receiptsBefore)
        let unresolved = try fixture.queue.jobConflicts(jobID: staged.jobID, status: .unresolved)
        #expect(unresolved.count == 1)
        #expect(try #require(unresolved.first).generation == 2)

        // A NEW resolution (a different arm) under the OLD token is refused:
        // the same target and revision with a different choice is
        // REASON_INVALID_REQUEST — the old token cannot drive a new
        // decision; the fresh list's token is required.
        let refused = await resolveExpectingFailure(
            staged, target: .page(pageOne.rawValue), revisionHex: oldToken,
            resolution: .keepCurrent)
        #expect(refused?.reason == .invalidRequest)
        #expect(try fixture.queue.resolutionReceipts(jobID: staged.jobID).count == receiptsBefore)
    }

    /// U49 (:805) — the same target conflicts again: a new token (a fresh
    /// generation); the old-token replay returns the old receipt; a
    /// new-token resolution commits and the republish finishes the job.
    @Test func U49_reConflictMintsNewTokenOldReplayAnswersNewTokenResolutionCommits() async throws {
        let staged = try await stageReConflictedJob()
        defer { staged.fixture.cleanup() }
        let fixture = staged.fixture
        let pageOne = staged.conflictPages[0]
        let oldRow = try staged.conflict(for: pageOne)
        let oldToken = oldRow.revision

        // The fresh list carries a NEW token for the re-conflicted target.
        let freshRow = try #require(
            try fixture.queue.jobConflicts(jobID: staged.jobID, status: .unresolved).first)
        #expect(freshRow.generation == oldRow.generation + 1)
        #expect(freshRow.revision != oldToken)
        // The re-conflict's texts derive from the store's own review: the
        // base is main as the resolve rebased it, the current is the user's
        // edit that re-conflicted the target, the proposal is the accepted
        // body. (The resolve write rebases the proposal's base onto main,
        // so the recurring texts are not byte-identical to generation 1's —
        // the generation component is what gives the token its freshness.)
        #expect(freshRow.baseText == "top\nuser one\nbottom")
        #expect(freshRow.currentText == "top\nshared one user-edit\nbottom")
        #expect(freshRow.proposedText == "top\nagent one\nbottom")

        // The old-token replay returns the OLD receipt (the current Job).
        let replayed = try await resolve(
            staged, target: .page(pageOne.rawValue), revisionHex: oldToken,
            resolution: .acceptProposed)
        #expect(replayed.state == "AWAITING_INPUT")

        // The new-token resolution COMMITS: the republish merges page one's
        // merged body and page two's kept resolution, and the job succeeds.
        let committed = try await resolve(
            staged, target: .page(pageOne.rawValue), revisionHex: freshRow.revision,
            resolution: .mergedBody(inline: Data("top\ncombined\nbottom".utf8)))
        #expect(committed.state == "SUCCEEDED")
        #expect(try fixture.pageBody(pageOne) == "top\ncombined\nbottom")
        let pageTwo = staged.conflictPages[1]
        #expect(try fixture.pageBody(pageTwo) == "top\nagent two\nbottom")
        #expect(Set(pageTargets(try publicationTargets(staged))) == Set([pageOne, pageTwo]))
    }

    /// Rule 8 (contract § Flow and guarantees): the review token covers a
    /// per-target conflict generation, so a conflict that recurs with
    /// identical text gets a new token. The resolve path rebases the
    /// proposal's base onto main, so identical text cannot recur through a
    /// user resolution — this test parks the two generations at the ledger
    /// directly, with base, current, and proposed IDENTICAL, which is
    /// exactly the case where a text-derived token would collide. The
    /// token comes from the real derivation the ledger computes at
    /// record time (JobConflictToken over job, target, generation, and
    /// the three texts); nothing is stubbed.
    @Test func U49_tokenIsGenerationDerivedWhenTextsAreIdentical() throws {
        let fixture = try Fixture.make()
        defer { fixture.cleanup() }
        let source = try fixture.addSourceFile(
            filename: "submission.md", data: Data("submission bytes".utf8))
        let item = try fixture.queue.enqueue(QueueItemRequest(
            queue: .ingestion, wikiID: fixture.wikiID,
            payload: QueueItemPayload(sourceIDs: [source.id])))
        let job = try #require(try fixture.queue.job(forQueueItemID: item.id))

        let identicalTexts = QueueStore.JobConflictInput(
            targetPageID: nil, title: nil,
            baseText: "base\ntext", currentText: "current\ntext",
            proposedText: "proposed\ntext")
        let firstGeneration = try fixture.queue.recordJobConflicts(
            jobID: job.id, workspaceID: nil, conflicts: [identicalTexts])
        let secondGeneration = try fixture.queue.recordJobConflicts(
            jobID: job.id, workspaceID: nil, conflicts: [identicalTexts])

        let generationOne = try #require(firstGeneration.first)
        let generationTwo = try #require(secondGeneration.first)
        // Clause: base, current, and proposed are IDENTICAL across the two
        // generations — the case where a text-derived token would collide.
        #expect(generationOne.baseText == generationTwo.baseText)
        #expect(generationOne.currentText == generationTwo.currentText)
        #expect(generationOne.proposedText == generationTwo.proposedText)
        // Clause: the per-target generation advanced from 1 to 2.
        #expect(generationOne.generation == 1)
        #expect(generationTwo.generation == 2)
        // Clause: the tokens differ — the generation alone makes the token
        // new, and the guarantee holds for identical text.
        #expect(generationOne.revision != generationTwo.revision)
        // Both tokens are the real derivation of their own row (the
        // recompute agrees), so the difference comes from the generation.
        #expect(JobConflictToken.recompute(for: generationOne) == generationOne.revision)
        #expect(JobConflictToken.recompute(for: generationTwo) == generationTwo.revision)
    }

    // MARK: - U50: KeepCurrent on a deleted page and on the index

    /// U50 (:806) — keep the current text on a page deleted on main and on
    /// the index: nothing publishes for those targets; the other target
    /// publishes.
    @Test func U50_keepCurrentOnDeletedPageAndIndexPublishesNothingForThem() async throws {
        let staged = try stageConflictedJob(
            conflictPageBodies: ["top\nshared one\nbottom", "top\nshared two\nbottom"],
            agentOnlyPageBodies: [], indexMode: .conflict)
        defer { staged.fixture.cleanup() }
        let fixture = staged.fixture
        let (deletedPage, keptPage) = (staged.conflictPages[0], staged.conflictPages[1])
        let deletedToken = try staged.conflict(for: deletedPage).revision
        let keptToken = try staged.conflict(for: keptPage).revision
        let indexToken = try #require(staged.indexConflict?.revision)

        // Main deletes the page while the job sits in AWAITING_INPUT.
        try fixture.removePage(deletedPage)

        // KeepCurrent on the deleted page and on the index; accept on the
        // kept page. The last resolution republishes.
        _ = try await resolve(
            staged, target: .page(deletedPage.rawValue), revisionHex: deletedToken,
            resolution: .keepCurrent)
        _ = try await resolve(
            staged, target: .page(keptPage.rawValue), revisionHex: keptToken,
            resolution: .acceptProposed)
        let jobRecord = try await resolve(
            staged, target: .index, revisionHex: indexToken, resolution: .keepCurrent)
        #expect(jobRecord.state == "SUCCEEDED")

        // Nothing published for the deleted target (the page stays deleted)
        // or for the index (the user's index text stays); the kept page
        // published with the accepted text.
        do {
            _ = try fixture.page(deletedPage)
            Issue.record("the deleted page must stay deleted")
        } catch {
            // Absence is the required outcome.
        }
        #expect(try fixture.pageBody(keptPage) == "top\nagent two\nbottom")
        #expect(try fixture.indexBody().contains("Line Two user"))
        #expect(!(try fixture.indexBody().contains("Line Two agent")))
        let targets = try publicationTargets(staged)
        #expect(targets.count == 1)
        guard case .page(let publishedPage, _) = try #require(targets.first) else {
            Issue.record("expected exactly one page target")
            return
        }
        #expect(publishedPage == keptPage)
    }

    // MARK: - U52: an edit on main between the review and the commit

    /// U52 (:808) — the store-side half: a resolution whose review token no
    /// longer matches main is refused by the store's own revalidation and
    /// commits nothing; the wire's stale-token refusal commits no receipt,
    /// leaves the job untouched, and never touches the sealed upload (the
    /// token check runs before any body read).
    @Test func U52_editOnMainBetweenReviewAndCommitRefusedCommitsNothing() async throws {
        let staged = try stageConflictedJob(
            conflictPageBodies: ["top\nshared one\nbottom", "top\nshared two\nbottom"],
            agentOnlyPageBodies: [], indexMode: .untouched)
        defer { staged.fixture.cleanup() }
        let fixture = staged.fixture
        let pageOne = staged.conflictPages[0]
        let pageTwo = staged.conflictPages[1]

        // Store half: the client reviews, main moves, the store write
        // refuses the stale token and commits nothing.
        let staleReview = try #require(
            try fixture.reviews(staged.workspaceID).first { $0.pageID == pageOne })
        let headBefore = try fixture.head(pageOne)
        try fixture.appendMain(
            page: pageOne, title: "Page 0",
            body: "top\nshared one user-edit\nbottom",
            expectedHead: headBefore)
        // The head the stale resolve must not move past: the user's edit.
        let headAfterEdit = try fixture.head(pageOne)
        do {
            try fixture.resolveWorkspace(
                workspace: staged.workspaceID, page: pageOne,
                body: "stale resolution", revision: staleReview.revision)
            Issue.record("the stale review token must be refused")
        } catch {
            // The store's own revalidation refused the stale token.
        }
        // Nothing committed: the target still carries the user's text, the
        // workspace still parks the conflict, and the head version is still
        // the user's edit (no resolution version was minted).
        #expect(try fixture.pageBody(pageOne) == "top\nshared one user-edit\nbottom")
        #expect(try fixture.head(pageOne) == headAfterEdit)
        #expect(try fixture.reviews(staged.workspaceID).contains { $0.pageID == pageOne })

        // Wire half: a stale token with an UPLOADED body is refused before
        // any body read — no receipt, the job unchanged, the conflict still
        // outstanding, and the sealed upload untouched by the refused call.
        let upload = try sealUpload(staged, requestID: "req-u52", body: "never committed\n")
        let staleFailure = try await resolveExpectingFailure(
            staged, target: .page(pageTwo.rawValue),
            revisionHex: try staged.conflict(for: pageOne).revision,
            resolution: .mergedBodyUpload(uploadID: upload.uploadID, sha256: upload.sha256))
        #expect(staleFailure?.reason == .conflictChanged)
        #expect(try #require(try fixture.queue.job(for: staged.jobID)).state == .awaitingInput)
        #expect(try fixture.queue.resolutionReceipt(
            jobID: staged.jobID, target: pageTwo.rawValue,
            reviewedRevision: try staged.conflict(for: pageOne).revision) == nil)
        // The upload's sealed bytes still read: the refused resolution never
        // consumed it.
        #expect(try fixture.uploads.sealedBytes(
            caller: fixture.caller, wikiID: fixture.wikiID.rawValue,
            uploadID: upload.uploadID).bytes == Data("never committed\n".utf8))

        // Drift half: an edit on main lands AFTER the review (the conflict
        // was recorded against the pre-edit main), so the wire refuses even
        // the target's OWN valid token — before any body read, so the
        // upload is still not consumed, nothing commits, no receipt lands,
        // and the job is unchanged.
        try fixture.appendMain(
            page: pageTwo, title: "Page 1",
            body: "top\nuser two moved\nbottom",
            expectedHead: try fixture.head(pageTwo))
        let tokenTwo = try staged.conflict(for: pageTwo).revision
        let driftFailure = try await resolveExpectingFailure(
            staged, target: .page(pageTwo.rawValue),
            revisionHex: tokenTwo,
            resolution: .mergedBodyUpload(uploadID: upload.uploadID, sha256: upload.sha256))
        #expect(driftFailure?.reason == .conflictChanged)
        #expect(try #require(try fixture.queue.job(for: staged.jobID)).state == .awaitingInput)
        #expect(try fixture.queue.resolutionReceipt(
            jobID: staged.jobID, target: pageTwo.rawValue,
            reviewedRevision: tokenTwo) == nil)
        // Nothing committed: the moved edit is still main's text (no
        // resolution version was minted over it), the conflict still parks,
        // and the upload still reads — never consumed by the refused call.
        #expect(try fixture.pageBody(pageTwo) == "top\nuser two moved\nbottom")
        #expect(try fixture.reviews(staged.workspaceID).contains { $0.pageID == pageTwo })
        #expect(try fixture.uploads.sealedBytes(
            caller: fixture.caller, wikiID: fixture.wikiID.rawValue,
            uploadID: upload.uploadID).bytes == Data("never committed\n".utf8))
    }

    // MARK: - U52: the index target's drift refusal (schema v62)

    /// U52 for the index target (contract § Outcomes, "including one caused
    /// by an edit on main"): main's index moves after the review, and the
    /// resolution of the index conflict is refused REASON_CONFLICT_CHANGED
    /// even with the target's own valid token. The precheck runs before any
    /// body read, so the upload is not consumed, no receipt lands, the job
    /// is unchanged, and the moved index text is still main's text.
    @Test func U52_indexEditBetweenReviewAndCommitRefusedBeforeAnyBodyRead() async throws {
        let staged = try stageConflictedJob(
            conflictPageBodies: [], agentOnlyPageBodies: [], indexMode: .conflict)
        defer { staged.fixture.cleanup() }
        let fixture = staged.fixture
        let indexToken = try #require(staged.indexConflict?.revision)
        #expect(try #require(try fixture.queue.job(for: staged.jobID)).state == .awaitingInput)

        // An edit on main's index lands after the review: main's index
        // version moves past the one the conflict was recorded against.
        try fixture.store.updateWikiIndex(body: "index moved on main")
        let upload = try sealUpload(staged, requestID: "req-u52-index", body: "never committed\n")

        let driftFailure = try await resolveExpectingFailure(
            staged, target: .index, revisionHex: indexToken,
            resolution: .mergedBodyUpload(uploadID: upload.uploadID, sha256: upload.sha256))
        // The typed failure names the drift.
        #expect(driftFailure?.reason == .conflictChanged)
        // The job is unchanged.
        #expect(try #require(try fixture.queue.job(for: staged.jobID)).state == .awaitingInput)
        // No receipt for the refused resolution.
        #expect(try fixture.queue.resolutionReceipt(
            jobID: staged.jobID, target: "",
            reviewedRevision: indexToken) == nil)
        // Nothing committed: the moved text is still main's index text.
        #expect(try fixture.indexBody() == "index moved on main")
        // The precheck ran before any body read: the upload is not consumed.
        #expect(try fixture.uploads.sealedBytes(
            caller: fixture.caller, wikiID: fixture.wikiID.rawValue,
            uploadID: upload.uploadID).bytes == Data("never committed\n".utf8))
    }

    /// Run one raw SQL batch against a SQLite file — the fixture helper for
    /// schema-shape manipulations no public store API offers (the v61 row
    /// shape this suite's legacy-conflict test reproduces).
    private func execute(_ sql: String, at databaseURL: URL) throws {
        var database: OpaquePointer?
        guard sqlite3_open(databaseURL.path, &database) == SQLITE_OK else {
            throw WikiStoreError.open("could not open sqlite fixture")
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 5000)
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            let message = database.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "unknown"
            throw WikiStoreError.sqlite(code: -1, message: message)
        }
    }

    /// The KeepCurrent exemption is deliberate: dropping a proposal is safe
    /// however main moved, and the contract's keep_current holds when the
    /// page does not exist on main. A drifted index resolved with
    /// KeepCurrent therefore still succeeds — the index publishes nothing
    /// and the moved text stays.
    @Test func U52_keepCurrentOnDriftedIndexStillSucceeds() async throws {
        let staged = try stageConflictedJob(
            conflictPageBodies: [], agentOnlyPageBodies: [], indexMode: .conflict)
        defer { staged.fixture.cleanup() }
        let fixture = staged.fixture
        let indexToken = try #require(staged.indexConflict?.revision)

        // Main's index moves after the review — drift that would refuse an
        // accept/merge resolution.
        try fixture.store.updateWikiIndex(body: "index moved on main")

        let jobRecord = try await resolve(
            staged, target: .index, revisionHex: indexToken, resolution: .keepCurrent)
        // Clause: KeepCurrent on a drifted index still succeeds.
        #expect(jobRecord.state == "SUCCEEDED")
        // Nothing published for the index target: the moved text stays.
        #expect(try fixture.indexBody() == "index moved on main")
        // The served publication lists no targets at all — the withdrawn
        // index commits no version and is absent.
        let changes = try WikiApiJobOperations.listChanges(
            .init(
                caller: .init(login: fixture.caller, connectionID: "fixture-connection"),
                wikiID: fixture.wikiID.rawValue, jobID: staged.jobID.rawValue,
                pageSize: 50, cursor: nil),
            queueStore: fixture.queue)
        #expect(changes.changes.isEmpty)
    }

    /// The v61-migrated row shape: a legacy index conflict carries no
    /// recorded main index version (the column predates it). The precheck
    /// fails closed — recorded NULL against a main that has an index is
    /// drift — so an Accept with an uploaded body is refused
    /// REASON_CONFLICT_CHANGED before any body read: no receipt, the job
    /// unchanged, nothing committed, the upload not consumed. KeepCurrent
    /// on the same NULL row still succeeds — the way out for a legacy
    /// conflict.
    @Test func U52_legacyIndexConflictRowFailsClosedUntilItIsReparked() async throws {
        let staged = try stageConflictedJob(
            conflictPageBodies: [], agentOnlyPageBodies: [], indexMode: .conflict)
        defer { staged.fixture.cleanup() }
        let fixture = staged.fixture
        let indexToken = try #require(staged.indexConflict?.revision)

        // The store holds the row alive; NULL its recorded main version
        // directly (the shape a v61-migrated row has).
        try execute(
            "UPDATE workspace_index_conflicts SET main_index_version = NULL;",
            at: fixture.directory.appendingPathComponent("wiki.sqlite"))

        // Accept with an uploaded body and the row's own valid token: the
        // recorded NULL against a main that HAS an index is drift.
        let upload = try sealUpload(staged, requestID: "req-u52-legacy", body: "never committed\n")
        let failure = try await resolveExpectingFailure(
            staged, target: .index, revisionHex: indexToken,
            resolution: .mergedBodyUpload(uploadID: upload.uploadID, sha256: upload.sha256))
        // Clause: the fail-closed refusal carries REASON_CONFLICT_CHANGED.
        #expect(failure?.reason == .conflictChanged)
        // Clause: the job is unchanged.
        #expect(try #require(try fixture.queue.job(for: staged.jobID)).state == .awaitingInput)
        // Clause: no receipt for the refused resolution.
        #expect(try fixture.queue.resolutionReceipt(
            jobID: staged.jobID, target: "",
            reviewedRevision: indexToken) == nil)
        // Clause: nothing commits — the reviewed index text is still main's.
        #expect(try fixture.indexBody().contains("Line Two user"))
        // Clause: the uploaded body is NOT consumed — the precheck ran
        // before any body read.
        #expect(try fixture.uploads.sealedBytes(
            caller: fixture.caller, wikiID: fixture.wikiID.rawValue,
            uploadID: upload.uploadID).bytes == Data("never committed\n".utf8))

        // The way out: KeepCurrent on the same NULL row succeeds (the
        // exemption drops the proposal without reading main's identity).
        let jobRecord = try await resolve(
            staged, target: .index, revisionHex: indexToken, resolution: .keepCurrent)
        // Clause: KeepCurrent on a legacy NULL row still succeeds.
        #expect(jobRecord.state == "SUCCEEDED")
        // The withdrawn index published nothing: main's text stays.
        #expect(try fixture.indexBody().contains("Line Two user"))
    }
}
#endif
