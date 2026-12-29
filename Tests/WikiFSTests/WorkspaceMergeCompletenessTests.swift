import Foundation
import Testing
@testable import WikiFSCore

/// Phase 6 — merge completeness tests.
///
/// After `workspaceMerge`, post-merge state is fully consistent:
/// - Re-embedding is triggered for each merged page (best-effort; the call
///   mirrors `PageUpsert`'s post-save path — in tests no embedder is available
///   so `EmbeddingService.chunkedEmbeddings` returns `[]` and the
///   `storePageChunks` call is skipped by the `!chunks.isEmpty` guard. We
///   verify the page-set return value instead, which is the input the
///   re-embedding loop consumes).
/// - An ingest-completion log entry is appended.
/// - Wiki-index line-set three-way merge (disjoint edits survive; same-line
///   edits park the workspace).
@MainActor
@Suite
struct WorkspaceMergeCompletenessTests {

    private func tempStore() throws -> GRDBWikiStore {
        try TestStoreFactory.inMemory()
    }

    // MARK: - Return value + log entry

    @Test func mergeReturnsMergedPageIDs_fastForward() throws {
        let store = try tempStore()
        let page = try store.createPage(title: "Test Page")
        _ = try store.appendPageVersion(
            pageID: page.id, title: "Test Page", body: "v1",
            expectedHeadVersionID: nil)

        let wsID = try store.createWorkspace(name: nil, activityID: nil)
        _ = try store.workspaceWritePage(
            workspaceID: wsID, pageID: page.id, title: "Test Page", body: "workspace body")

        let merged = try store.workspaceMerge(workspaceID: wsID)

        #expect(merged == [page.id.rawValue])
        #expect(try store.getPage(id: page.id).bodyMarkdown == "workspace body")
    }

    @Test func mergeReturnsMergedPageIDs_createdPage() throws {
        let store = try tempStore()
        let wsID = try store.createWorkspace(name: nil, activityID: nil)

        // Stage a created page (no main page exists).
        let newPageID = PageID(rawValue: ULID.generate())
        let body = "This is a new page body"
        _ = try store.workspaceWritePage(
            workspaceID: wsID, pageID: newPageID, title: "Created Page", body: body)

        let merged = try store.workspaceMerge(workspaceID: wsID)

        #expect(merged == [newPageID.rawValue])
        let page = try store.getPage(id: newPageID)
        #expect(page.title == "Created Page")
        #expect(page.bodyMarkdown == body)
    }

    /// The publication's own commit record (J2): every merged page's
    /// committed version equals the head the merge left on the page, for all
    /// three merge arms — fast-forward (the staged version commits), a
    /// diff3 merge (the merge-minted version commits), a created page (the
    /// minted root commits) — and the index version is the version the merge
    /// wrote, read inside the merge transaction.
    @Test func mergeRecordsCommittedVersionsForEveryMergeArm() throws {
        let store = try tempStore()

        // Fast-forward arm: a main page the workspace edits while main
        // stands still.
        let ffPage = try store.createPage(title: "FF Page")
        _ = try store.appendPageVersion(
            pageID: ffPage.id, title: "FF Page", body: "ff v1",
            expectedHeadVersionID: nil)
        // Diff3 arm: stage against the current head, then move main on a
        // DISJOINT line so the merge runs and mints its own version.
        let mergePage = try store.createPage(title: "Merge Page")
        _ = try store.appendPageVersion(
            pageID: mergePage.id, title: "Merge Page", body: "a\nb\nc",
            expectedHeadVersionID: nil)

        let wsID = try store.createWorkspace(name: nil, activityID: nil)
        _ = try store.workspaceWritePage(
            workspaceID: wsID, pageID: ffPage.id, title: "FF Page",
            body: "ff v2 from workspace")
        _ = try store.workspaceWritePage(
            workspaceID: wsID, pageID: mergePage.id, title: "Merge Page",
            body: "a\nb\nc-ws")
        _ = try store.appendPageVersion(
            pageID: mergePage.id, title: "Merge Page", body: "a\nB-main\nc",
            expectedHeadVersionID: nil)

        // Created-page arm + the index (a clean line merge writes a new
        // index version).
        let createdPageID = PageID(rawValue: ULID.generate())
        _ = try store.workspaceWritePage(
            workspaceID: wsID, pageID: createdPageID, title: "Created Page",
            body: "created body")
        let indexBefore = try store.getWikiIndex()
        try store.setWorkspaceIndexBody(
            workspaceID: wsID, indexBody: "\(indexBefore.body)\n- created",
            indexBaseVersion: indexBefore.body)

        let outcome = try store.workspaceMergeRecordingVersions(workspaceID: wsID)

        // Canonical order: pages by page id ascending.
        let ids = outcome.pageCommits.map(\.pageID.rawValue)
        #expect(ids == ids.sorted())
        #expect(Set(ids) == Set([ffPage.id.rawValue, mergePage.id.rawValue, createdPageID.rawValue]))

        // Fast-forward: the staged workspace version IS the committed
        // version (now the page's head).
        let ffCommit = try #require(outcome.pageCommits.first { $0.pageID == ffPage.id })
        let ffHead = try store.pageHeadVersionID(pageID: ffPage.id)
        #expect(ffCommit.versionID == ffHead)
        #expect(try store.getPage(id: ffPage.id).bodyMarkdown == "ff v2 from workspace")

        // Diff3: the merge minted a NEW version and that minted version is
        // the committed one (== the page's head, != the staged version).
        let mergeCommit = try #require(outcome.pageCommits.first { $0.pageID == mergePage.id })
        let mergeHead = try store.pageHeadVersionID(pageID: mergePage.id)
        #expect(mergeCommit.versionID == mergeHead)
        // Both disjoint edits survived the three-way merge (main's line and
        // the workspace's line).
        let mergedBody = try store.getPage(id: mergePage.id).bodyMarkdown
        #expect(mergedBody.contains("B-main"))
        #expect(mergedBody.contains("c-ws"))

        // Created page: the minted root version is the committed one.
        let createdCommit = try #require(outcome.pageCommits.first { $0.pageID == createdPageID })
        let createdHead = try store.pageHeadVersionID(pageID: createdPageID)
        #expect(createdCommit.versionID == createdHead)

        // The index version comes from inside the merge transaction — the
        // version the publication wrote, not a later head read.
        let indexAfter = try store.getWikiIndex()
        #expect(indexAfter.version == indexBefore.version + 1)
        let recordedIndexVersion = try #require(outcome.indexVersion)
        #expect(recordedIndexVersion == indexAfter.version)
    }

    /// A KeepCurrent withdrawal (contract § Publication: "A target resolved
    /// with `KeepCurrent` commits no version and is absent"): the withdrawn
    /// page's proposal is dropped, so the republish never touches it — its
    /// head version is unchanged and it is absent from the commit record.
    @Test func withdrawnConflictTargetIsAbsentFromTheMerge() throws {
        let store = try tempStore()
        let page = try store.createPage(title: "Keep Page")
        _ = try store.appendPageVersion(
            pageID: page.id, title: "Keep Page", body: "a\nb\nc",
            expectedHeadVersionID: nil)

        let wsID = try store.createWorkspace(name: nil, activityID: nil)
        _ = try store.workspaceWritePage(
            workspaceID: wsID, pageID: page.id, title: "Keep Page", body: "a\nX-ws\nc")
        // A same-line main edit makes the merge park the page (diff3
        // conflict).
        _ = try store.appendPageVersion(
            pageID: page.id, title: "Keep Page", body: "a\nX-main\nc",
            expectedHeadVersionID: nil)
        // The head the withdrawn target must keep: neither the parked merge
        // nor the republish may touch it.
        let headBefore = try store.pageHeadVersionID(pageID: page.id)
        let parked = try store.workspaceMergeRecordingVersions(workspaceID: wsID)
        #expect(parked.pageCommits.isEmpty)
        #expect(try store.workspaceSummary(id: wsID)?.status == .conflicted)

        // The KeepCurrent decision withdraws the proposal (the same review
        // token the resolve write revalidates), then the republish commits
        // nothing for that target.
        let review = try #require(
            try store.workspaceConflictReviews(workspaceID: wsID)
                .first { $0.pageID == page.id })
        try store.workspaceWithdrawConflict(
            workspaceID: wsID, pageID: page.id, revision: review.revision)
        let republish = try store.workspaceRetryMergeRecordingVersions(workspaceID: wsID)
        #expect(republish.pageCommits.isEmpty)
        #expect(republish.indexVersion == nil)
        #expect(try store.workspaceSummary(id: wsID)?.status == .merged)
        #expect(try store.pageHeadVersionID(pageID: page.id) == headBefore)
        #expect(try store.getPage(id: page.id).bodyMarkdown == "a\nX-main\nc")
    }

    @Test func mergeAppendsIngestCompletionLogEntry() throws {
        let store = try tempStore()
        let page = try store.createPage(title: "Log Page")
        _ = try store.appendPageVersion(
            pageID: page.id, title: "Log Page", body: "v1",
            expectedHeadVersionID: nil)

        let wsID = try store.createWorkspace(name: nil, activityID: nil)
        _ = try store.workspaceWritePage(
            workspaceID: wsID, pageID: page.id, title: "Log Page", body: "v2")

        let merged = try store.workspaceMerge(workspaceID: wsID)
        #expect(!merged.isEmpty)

        // The merge should have appended a log entry with kind .ingest.
        let entries = try store.recentLogEntries(limit: 10)
        let ingestEntries = entries.filter { $0.kind == .ingest }
        #expect(!ingestEntries.isEmpty)
        let last = ingestEntries.last!
        #expect(last.title == "Workspace merge completed")
        #expect(last.note != nil)
        #expect(last.note!.contains("\(merged.count)"))
    }

    @Test func conflictParkReturnsEmptyAndNoLogEntry() throws {
        let store = try tempStore()
        let page = try store.createPage(title: "Conflict Page")
        _ = try store.appendPageVersion(
            pageID: page.id, title: "Conflict Page", body: "v1",
            expectedHeadVersionID: nil)

        let wsID = try store.createWorkspace(name: nil, activityID: nil)
        _ = try store.workspaceWritePage(
            workspaceID: wsID, pageID: page.id, title: "Conflict Page", body: "ws body")

        // Move main so the merge conflicts.
        let mainHead = try store.pageHeadVersionID(pageID: page.id)
        _ = try store.appendPageVersion(
            pageID: page.id, title: "Conflict Page", body: "main moved",
            expectedHeadVersionID: mainHead)

        let merged = try store.workspaceMerge(workspaceID: wsID)

        #expect(merged.isEmpty)
        // No ingest-completion log entry should be appended on conflict.
        let entries = try store.recentLogEntries(limit: 10)
        let mergeLogs = entries.filter {
            $0.kind == .ingest && $0.title == "Workspace merge completed"
        }
        #expect(mergeLogs.isEmpty)
    }

    // MARK: - Wiki-index line-set three-way merge

    @Test func wikiIndexDisjointEditsBothSurvive() throws {
        let store = try tempStore()

        // Start from a known multi-line base so edits land in clearly
        // separate regions (Diff3 needs non-overlapping changed regions).
        let baseText = """
        # Index

        Line One
        Line Two
        Line Three
        """
        try store.updateWikiIndex(body: baseText)

        // Workspace 1: change "Line Two" → "Line Two A".
        let wsID1 = try store.createWorkspace(name: nil, activityID: nil)
        let ws1Body = """
        # Index

        Line One
        Line Two A
        Line Three
        """
        try store.setWorkspaceIndexBody(
            workspaceID: wsID1, indexBody: ws1Body, indexBaseVersion: baseText)

        // Workspace 2: change "Line Three" → "Line Three B".
        let wsID2 = try store.createWorkspace(name: nil, activityID: nil)
        let ws2Body = """
        # Index

        Line One
        Line Two
        Line Three B
        """
        try store.setWorkspaceIndexBody(
            workspaceID: wsID2, indexBody: ws2Body, indexBaseVersion: baseText)

        _ = try store.workspaceMerge(workspaceID: wsID1)
        #expect(try store.getWikiIndex().body.contains("Line Two A"))

        _ = try store.workspaceMerge(workspaceID: wsID2)
        let final = try store.getWikiIndex()
        // Both disjoint edits survive the sequential merges.
        #expect(final.body.contains("Line Two A"))
        #expect(final.body.contains("Line Three B"))
    }

    @Test func wikiIndexSameLineConflictParks() throws {
        let store = try tempStore()

        let baseText = """
        # Index

        Line One
        Line Two
        Line Three
        """
        try store.updateWikiIndex(body: baseText)

        // Workspace 1: change "Line Two" → "Line Two A".
        let wsID1 = try store.createWorkspace(name: nil, activityID: nil)
        let ws1Body = """
        # Index

        Line One
        Line Two A
        Line Three
        """
        try store.setWorkspaceIndexBody(
            workspaceID: wsID1, indexBody: ws1Body, indexBaseVersion: baseText)
        _ = try store.workspaceMerge(workspaceID: wsID1)
        #expect(try store.getWikiIndex().body.contains("Line Two A"))

        // Workspace 2: change the same "Line Two" → "Line Two B".
        let wsID2 = try store.createWorkspace(name: nil, activityID: nil)
        let ws2Body = """
        # Index

        Line One
        Line Two B
        Line Three
        """
        try store.setWorkspaceIndexBody(
            workspaceID: wsID2, indexBody: ws2Body, indexBaseVersion: baseText)

        // Merge ws2 — should conflict on "Line Two" and park.
        _ = try store.workspaceMerge(workspaceID: wsID2)

        let summary = try store.workspaceSummary(id: wsID2)
        #expect(summary?.status == .conflicted)
    }
}
