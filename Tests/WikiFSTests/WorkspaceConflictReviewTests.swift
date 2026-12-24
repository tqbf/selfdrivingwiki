import Foundation
import Testing
@testable import WikiFSCore
@testable import WikiCtlCore

struct WorkspaceConflictReviewTests {
    @Test func mixedConflictsRequireCurrentReviewsAndPublishTogether() throws {
        let store = try TestStoreFactory.inMemory()
        let page = try store.createPage(title: "Shared")
        func edit(_ body: String) throws {
            let head = try store.pageHeadVersionID(pageID: page.id)
            _ = try store.appendPageVersion(pageID: page.id, title: "Shared", body: body, expectedHeadVersionID: head)
        }
        try edit("original page")
        try store.updateWikiIndex(body: "original index")
        let workspace = try store.createWorkspace(name: nil, activityID: nil)
        _ = try store.workspaceWritePage(workspaceID: workspace, pageID: page.id, title: "Shared", body: "proposed page")
        try store.setWorkspaceIndexBody(workspaceID: workspace, indexBody: "proposed index", indexBaseVersion: "original index")
        try edit("human page")
        try store.updateWikiIndex(body: "human index")
        _ = try store.workspaceMerge(workspaceID: workspace)

        let reviews = try store.workspaceConflictReviews(workspaceID: workspace)
        #expect(reviews.count == 2)
        let oldPage = try #require(reviews.first { $0.pageID == page.id })
        let oldIndex = try #require(reviews.first { $0.pageID == nil })
        #expect(oldPage.base == "original page")
        #expect(oldPage.main == "human page")
        #expect(oldPage.proposed == "proposed page")
        #expect(oldIndex.base == "original index")
        #expect(oldIndex.main == "human index")
        #expect(oldIndex.proposed == "proposed index")

        try edit("new human page")
        try store.updateWikiIndex(body: "new human index")
        for stale in reviews {
            #expect(throws: (any Error).self) {
                try store.resolveWorkspaceConflict(workspaceID: workspace, pageID: stale.pageID,
                                                   body: "stale resolution", revision: stale.revision)
            }
        }
        let refreshed = try store.workspaceConflictReviews(workspaceID: workspace)
        let currentPage = try #require(refreshed.first { $0.pageID == page.id })
        let currentIndex = try #require(refreshed.first { $0.pageID == nil })
        #expect(currentPage.main == "new human page")
        #expect(currentIndex.main == "new human index")
        try store.resolveWorkspaceConflict(workspaceID: workspace, pageID: page.id,
                                           body: "resolved page", revision: currentPage.revision)
        #expect(throws: (any Error).self) { try store.workspaceRetryMerge(workspaceID: workspace) }
        #expect(try store.getPage(id: page.id).bodyMarkdown == "new human page")
        #expect(try store.getWikiIndex().body == "new human index")
        try store.resolveWorkspaceConflict(workspaceID: workspace, pageID: nil,
                                           body: "resolved index", revision: currentIndex.revision)
        try store.workspaceRetryMerge(workspaceID: workspace)
        #expect(try store.workspaceSummary(id: workspace)?.status == .merged)
        #expect(try store.getPage(id: page.id).bodyMarkdown == "resolved page")
        #expect(try store.getWikiIndex().body == "resolved index")
    }

    @Test func indexOnlyConflictSurvivesReopenAndAppearsInCLI() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Could not remove fixture: \(error)") }
        }
        let database = directory.appendingPathComponent("wiki.sqlite")
        let workspace = try createIndexConflict(database)
        let store = try GRDBWikiStore(databaseURL: database)
        let result = try await WorkspaceCommand.run(.conflicts(id: workspace), in: store)
        #expect(result.output.contains("index"))
        #expect(result.stderrOutput == nil)
        let reviews = try store.workspaceConflictReviews(workspaceID: workspace)
        #expect(reviews.count == 1)
        let review = try #require(reviews.first)
        #expect(review.pageID == nil)
        #expect(review.main == "human")
        #expect(review.proposed == "agent")
        let full = try await WorkspaceCommand.run(.conflicts(id: workspace, full: true), in: store)
        #expect(full.output.contains(review.revision))
        #expect(full.output.contains("human"))
        #expect(full.output.contains("agent"))
        _ = try await WorkspaceCommand.run(
            .resolve(id: workspace, pageID: nil, body: .inline("combined"), revision: review.revision), in: store)
        _ = try await WorkspaceCommand.run(.retry(id: workspace), in: store)
        #expect(try store.getWikiIndex().body == "combined")
    }

    private func createIndexConflict(_ database: URL) throws -> WorkspaceID {
        let store = try GRDBWikiStore(databaseURL: database)
        let workspace = try store.createWorkspace(name: nil, activityID: nil)
        let original = try store.getWikiIndex().body
        try store.setWorkspaceIndexBody(workspaceID: workspace, indexBody: "agent", indexBaseVersion: original)
        try store.updateWikiIndex(body: "human")
        _ = try store.workspaceMerge(workspaceID: workspace)
        return workspace
    }
}
