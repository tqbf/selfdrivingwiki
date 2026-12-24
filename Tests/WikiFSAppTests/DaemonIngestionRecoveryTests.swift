#if os(macOS)
import Foundation
import Testing
@testable import WikiFSCore
@testable import WikiFSEngine
@testable import wikid

@Suite(.serialized, .timeLimit(.minutes(2)))
struct DaemonIngestionRecoveryTests {
    enum Interruption: CaseIterable {
        case afterMerge, afterStamp, conflict, abandoned
    }

    private struct Fixture {
        let directory: URL
        let wiki = WikiDescriptor.make(displayName: "Recovery")
        var database: URL { directory.appendingPathComponent(wiki.dbFileName) }
        var queueDatabase: URL { directory.appendingPathComponent("queue.sqlite") }

        func interrupt(_ point: Interruption) throws -> (QueueItem, WorkspaceID) {
            let store = try GRDBWikiStore(databaseURL: database)
            let queue = try QueueStore(databaseURL: queueDatabase)
            let source = try store.addSource(filename: "source.md", data: Data("input".utf8))
            let skipped = try store.addSource(filename: "skipped.md", data: Data("other".utf8))
            let item = try queue.enqueue(QueueItemRequest(
                queue: .ingestion, wikiID: wiki.id, payload: QueueItemPayload(sourceIDs: [source.id, skipped.id])))
            try queue.markRunning(id: item.id, providerID: .init(rawValue: "fixture"))
            let attempt = QueueAttemptID(itemID: item.id, attempt: item.attempt)
            let workspace = try store.beginIngestionWorkspace(for: attempt, sources: [.init(source)], replacing: nil)
            let original = try store.getWikiIndex().body
            try store.setWorkspaceIndexBody(workspaceID: workspace, indexBody: "agent", indexBaseVersion: original)
            if point == .abandoned {
                try store.abandonWorkspace(id: workspace)
            } else {
                if point == .conflict { try store.updateWikiIndex(body: "human") }
                _ = try store.workspaceMerge(workspaceID: workspace)
                if point == .afterStamp { try store.markIngestionSource(.init(source)) }
            }
            return (item, workspace)
        }
    }

    @Test(arguments: Interruption.allCases)
    func restart(_ point: Interruption) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Could not remove fixture: \(error)") }
        }
        let fixture = Fixture(directory: directory)
        let (item, workspace) = try fixture.interrupt(point)
        let store = try GRDBWikiStore(databaseURL: fixture.database)
        let queue = try QueueStore(databaseURL: fixture.queueDatabase)
        let config = AgentProvidersConfig(providers: [])
        let provider = DaemonQueueIngestionProvider(
            containerDirectory: directory, storeResolver: { _ in store },
            launcherFactoryResolver: { _ in
                Issue.record("Recovery requested an agent")
                throw QueueIngestionError.spawnFailed("Unexpected launcher")
            }, queueStore: queue, resolveSelectedProvider: { config.selectedProvider() },
            resolveProviderConfig: { config }, providerServices: UnavailableAgentProviderServices())
        let factory = QueueIngestionWorkerFactory(
            provider: provider, emitProgress: { _, _ in }, emitTranscript: { _, _ in },
            emitUsage: { _, _ in }, emitLiveUsage: { _, _ in }, emitLogPaths: { _, _, _ in },
            emitPendingPermission: { _, _ in })
        let engine = QueueEngine(store: queue, workerFactory: factory)
        await engine.start()
        let result = await engine.waitForCompletion(of: item.id, deadline: .seconds(10))
        let recovered = try #require(try queue.getItem(item.id))
        let record = try #require(try store.ingestionWorkspace(for: item.id))
        #expect(record.id == workspace)
        #expect(recovered.attempt == item.attempt)
        switch point {
        case .afterMerge, .afterStamp:
            try result.get()
            #expect(recovered.state == .completed)
            #expect(record.status == .merged)
            #expect(try store.getWikiIndex().body == "agent")
            #expect(try store.markedSourceIDs() == [item.payload.sourceIDs[0].rawValue])
            let report = try #require(try queue.loadReport(itemID: item.id))
            #expect(report.targets.count == 2)
            #expect(report.outputs == [])
        case .conflict, .abandoned:
            #expect(recovered.state == .failed)
            #expect(record.status == (point == .conflict ? .conflicted : .abandoned))
            #expect(try store.markedSourceIDs().isEmpty)
            if point == .conflict {
                #expect(try store.getWikiIndex().body == "human")
                let review = try #require(try store.workspaceConflictReviews(workspaceID: workspace).first)
                try store.resolveWorkspaceConflict(workspaceID: workspace, pageID: nil,
                                                   body: "human and agent", revision: review.revision)
                try store.workspaceRetryMerge(workspaceID: workspace)
                let linked = try #require(try store.ingestionItemID(for: workspace))
                #expect(linked == item.id)
                try await engine.resumePublishedIngestion(linked, wikiID: fixture.wiki.id)
                try await engine.waitForCompletion(of: linked, deadline: .seconds(10)).get()
                try await engine.resumePublishedIngestion(linked, wikiID: fixture.wiki.id)
                let completed = try #require(try queue.getItem(linked))
                #expect(completed.state == .completed)
                #expect(completed.attempt == item.attempt + 1)
                #expect(try store.getWikiIndex().body == "human and agent")
                #expect(try store.markedSourceIDs() == [item.payload.sourceIDs[0].rawValue])
            }
        }
        _ = await engine.shutdownForHandoff()
    }
}
#endif
