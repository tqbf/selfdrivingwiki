import Foundation
import Testing
#if canImport(CSQLite)
import CSQLite
#else
import SQLite3
#endif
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

    // MARK: - Schema v62: the index conflict records main's index version

    private func withRawDatabase<T>(at databaseURL: URL, _ body: (OpaquePointer?) throws -> T) throws -> T {
        var database: OpaquePointer?
        guard sqlite3_open(databaseURL.path, &database) == SQLITE_OK else {
            throw WikiStoreError.open("could not open sqlite fixture")
        }
        defer { sqlite3_close(database) }
        return try body(database)
    }

    private func execute(_ sql: String, at databaseURL: URL) throws {
        try withRawDatabase(at: databaseURL) { database in
            sqlite3_busy_timeout(database, 5000)
            guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
                let message = database.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "unknown"
                throw WikiStoreError.sqlite(code: -1, message: message)
            }
        }
    }

    /// Schema v62: `workspace_index_conflicts` gains `main_index_version`.
    /// A fresh database has the column from the start; a database demoted
    /// to its v61 shape (the column dropped, `user_version` = 61) migrates
    /// to 62 on the next open with the column present, and a further open
    /// is idempotent (the ladder's version guard skips the `ALTER TABLE`).
    @Test func indexConflictSchemaMigratesToV62AndIsIdempotent() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            // Best-effort fixture cleanup; a leftover temp dir cannot fail
            // an assertion.
            // swiftlint:disable:next silent_try_optional
            try? FileManager.default.removeItem(at: directory)
        }
        let database = directory.appendingPathComponent("wiki.sqlite")
        let columnCount = """
            SELECT COUNT(*) FROM pragma_table_info('workspace_index_conflicts')
            WHERE name = 'main_index_version';
            """

        // A fresh database has the column from the start, at version 62.
        let fresh = try GRDBWikiStore(databaseURL: database)
        #expect(GRDBWikiStore.schemaVersion == 62)
        #expect(fresh.pragmaValue("user_version") == "62")
        #expect(fresh.scalarText(columnCount) == "1")

        // A real v61 conflict row references a REAL workspace, so create it
        // through the store's own API while the database is still at 62
        // (a raw-connection insert would bypass the foreign key and could
        // not happen on a truly migrating database).
        let legacyWorkspaceID = try fresh.createWorkspace(name: nil, activityID: nil)

        // Demote to the real v61 shape: the column gone, the version stamp
        // moved back. The demotion IS the v61 shape — the only 61 → 62
        // delta is this column — and a real upgrade arrives with rows
        // already parked, so insert one legacy row after demoting, against
        // the real workspace.
        try execute(
            """
            ALTER TABLE workspace_index_conflicts DROP COLUMN main_index_version;
            PRAGMA user_version = 61;
            INSERT INTO workspace_index_conflicts (workspace_id)
            VALUES ('\(legacyWorkspaceID.rawValue)');
            """,
            at: database)

        // The next open migrates 61 → 62 and restores the column.
        let migrated = try GRDBWikiStore(databaseURL: database)
        #expect(migrated.pragmaValue("user_version") == "62")
        #expect(migrated.scalarText(columnCount) == "1")
        // The ALTER TABLE on a populated table back-fills nothing: the
        // legacy row's main_index_version is NULL, and a NULL row fails
        // closed under the resolution precheck until it is re-parked.
        #expect(migrated.scalarText("""
            SELECT COUNT(*) FROM workspace_index_conflicts
            WHERE workspace_id = '\(legacyWorkspaceID.rawValue)' AND main_index_version IS NULL;
            """) == "1")

        // A fresh row inserted through the live merge arm HAS the recorded
        // version: park a real index conflict on the migrated database.
        let original = try migrated.getWikiIndex().body
        let workspace = try migrated.createWorkspace(name: nil, activityID: nil)
        try migrated.setWorkspaceIndexBody(
            workspaceID: workspace, indexBody: "agent", indexBaseVersion: original)
        try migrated.updateWikiIndex(body: "human")
        _ = try migrated.workspaceMerge(workspaceID: workspace)
        #expect(migrated.scalarText("""
            SELECT COUNT(*) FROM workspace_index_conflicts
            WHERE workspace_id = '\(workspace.rawValue)' AND main_index_version IS NOT NULL;
            """) == "1")

        // A further open is idempotent: the rung does not re-run.
        let reopened = try GRDBWikiStore(databaseURL: database)
        #expect(reopened.pragmaValue("user_version") == "62")
        #expect(reopened.scalarText(columnCount) == "1")
    }
}
