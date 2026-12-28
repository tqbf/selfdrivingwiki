#if os(macOS)
import Foundation
import Testing
import WikiFSCore
@testable import wikid

@Suite(.timeLimit(.minutes(1)))
struct DaemonIngestionPublicationTests {
    enum Outcome: CaseIterable, Sendable {
        case success, failure, cancelled, conflict
    }

    @Test(arguments: Outcome.allCases)
    func publishOnlyValidatedWork(_ outcome: Outcome) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record(error) }
        }
        let store = try GRDBWikiStore(databaseURL: directory.appendingPathComponent("test.sqlite"))
        let workspace = try store.createWorkspace(name: nil, activityID: nil)
        let original = try store.getWikiIndex().body
        try store.setWorkspaceIndexBody(workspaceID: workspace, indexBody: "agent", indexBaseVersion: original)
        let count = outcome == .failure ? 2 : 5
        for number in 1...count {
            _ = try store.workspaceWritePage(workspaceID: workspace, pageID: PageID(rawValue: ULID.generate()),
                                             title: "Page \(number)", body: "content")
            #expect(try store.resolveTitleToID("Page \(number)") == nil)
        }
        if outcome == .conflict { try store.updateWikiIndex(body: "human") }
        enum Failed: Error { case agent }
        do {
            _ = try DaemonQueueIngestionProvider.publishIngestion(in: store, workspaceID: workspace) {
                if outcome == .failure { throw Failed.agent }
                if outcome == .cancelled { throw CancellationError() }
            }
            #expect(outcome == .success)
        } catch is CancellationError {
            #expect(outcome == .cancelled)
        } catch Failed.agent {
            #expect(outcome == .failure)
        } catch {
            #expect(outcome == .conflict)
        }
        let expected: WorkspaceStatus = outcome == .success ? .merged : (outcome == .conflict ? .conflicted : .abandoned)
        #expect(try store.workspaceSummary(id: workspace)?.status == expected)
        for number in 1...count {
            let published = try store.resolveTitleToID("Page \(number)") != nil
            #expect(published == (outcome == .success))
        }
        let index = try store.getWikiIndex().body
        #expect(index == (outcome == .success ? "agent" : (outcome == .conflict ? "human" : original)))
    }
}
#endif
