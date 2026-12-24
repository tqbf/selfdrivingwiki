import Dispatch
import Foundation
#if canImport(CSQLite)
import CSQLite
#else
import SQLite3
#endif
import Synchronization
import Testing
@testable import WikiFSCore

@Suite(.serialized, .timeLimit(.minutes(1)))
struct SourceReembeddingTests {
    @Test func daemonManagedOpenCommitsNativeSeedWithoutCallingTheModel() throws {
        let fixture = try Fixture()
        let model = ModelProbe()
        try fixture.store.reconcileEmbeddingModel(model.adapter.identifier)
        let modelRequests = Mutex(0)
        let daemonStore = try GRDBWikiStore(
            databaseURL: fixture.databaseURL,
            schemaV48MigrationHooks: .productionDefault,
            schemaForeignKeyChecker: .productionDefault(),
            sourceEmbeddingPolicy: .daemonManaged,
            sourceEmbeddingModelProvider: {
                modelRequests.withLock { $0 += 1 }
                return model.adapter
            })
        let head = try #require(try daemonStore.processedMarkdownHead(sourceID: fixture.sourceID))
        #expect(head.content == "Source bytes")
        #expect(head.origin == .source)
        #expect(try daemonStore.sourceEmbeddingWork(model: model.adapter, kind: .recovery, limit: 10) == [fixture.sourceID])

        let appended = try daemonStore.appendProcessedMarkdown(
            sourceID: fixture.sourceID, content: "New body", origin: .source, note: nil)
        #expect(try fixture.store.processedMarkdownHead(sourceID: fixture.sourceID)?.id == appended.id)
        #expect(modelRequests.withLock { $0 } == 0)
        #expect(try fixture.chunks().isEmpty)
    }

    @Test func cosineUsesCertificatesWhileKeepingLegacyAndLexicalHits() throws {
        let fixture = try Fixture()
        let model = ModelProbe()
        let source = try #require(try fixture.store.listSources().first)
        let legacy = try fixture.store.addSource(filename: "archive.pdf", data: Data("%PDF-1.7".utf8))
        try fixture.store.reconcileEmbeddingModel(model.adapter.identifier)
        try fixture.store.storeSourceChunks(id: legacy.id, chunks: [Fixture.newChunk])

        func search(lexical: [SourceSummary]? = nil) throws -> Set<SourceID> {
            Set(try fixture.store.searchSimilarSources(
                query: "report", queryBlob: Fixture.newChunk, limit: 10, bm25Leg: lexical).map(\.id))
        }

        let a = try fixture.append("Version A")
        #expect(try fixture.store.reembedSourceIfNeeded(sourceID: source.id, model: model.adapter) == .published)
        try fixture.execute("UPDATE source_embedding_state SET pending = 1;")
        #expect(try search() == [source.id, legacy.id])

        try fixture.append("Version B")
        #expect(try search() == [legacy.id])
        #expect(try search(lexical: [source]) == [source.id, legacy.id])

        try fixture.store.setActiveMarkdown(sourceID: source.id, to: a.id)
        #expect(try search() == [source.id, legacy.id])
        try fixture.store.storeSourceChunks(id: source.id, chunks: [Fixture.newChunk])
        #expect(try search() == [legacy.id])
    }

    @Test func onlyTheCurrentHeadCanPublish() throws {
        let fixture = try Fixture()
        let model = ModelProbe()
        try fixture.store.reconcileEmbeddingModel(model.adapter.identifier)
        try fixture.append("Version A")
        let a = try fixture.snapshot(model.adapter)
        try fixture.append("Version B")
        let b = try fixture.snapshot(model.adapter)
        try fixture.append("Version C")
        let c = try fixture.snapshot(model.adapter)

        #expect(try fixture.store.publishSourceEmbedding(a, chunks: [Fixture.oldChunk]) == .superseded)
        #expect(try fixture.store.publishSourceEmbedding(c, chunks: [Fixture.newChunk]) == .published)
        #expect(try fixture.store.publishSourceEmbedding(b, chunks: [Fixture.oldChunk]) == .superseded)
        #expect(try fixture.store.publishSourceEmbedding(c, chunks: [Fixture.oldChunk]) == .alreadyCurrent)
        #expect(try fixture.chunks() == [Fixture.newChunk])
        #expect(try fixture.work(model.adapter, .recovery).isEmpty)
    }

    @Test func changingTheActiveRefOrDeletingTheSourceRejectsAStaleSnapshot() throws {
        let fixture = try Fixture()
        let model = ModelProbe()
        try fixture.store.reconcileEmbeddingModel(model.adapter.identifier)
        let a = try fixture.append("Version A")
        try fixture.append("Version B")
        let b = try fixture.snapshot(model.adapter)

        try fixture.store.setActiveMarkdown(sourceID: fixture.sourceID, to: a.id)
        #expect(try fixture.store.publishSourceEmbedding(b, chunks: [Fixture.oldChunk]) == .superseded)
        let active = try fixture.snapshot(model.adapter)
        #expect(active.activeVersionID == a.id)

        try fixture.store.deleteSource(id: fixture.sourceID)
        #expect(try fixture.store.publishSourceEmbedding(active, chunks: [Fixture.oldChunk]) == .deleted)
        #expect(try fixture.chunks().isEmpty)
        #expect(try fixture.work(model.adapter, .recovery).isEmpty)
    }

    @Test func returningToCertifiedInputSkipsInferenceAndKeepsDistinctVersions() throws {
        let fixture = try Fixture()
        let model = ModelProbe()
        fixture.store.sourceEmbeddingModelProvider = { model.adapter }
        let firstA = try fixture.append("Version A")
        #expect(model.inputs.count == 1)

        fixture.store.sourceEmbeddingModelProvider = { nil }
        let b = try fixture.append("Version B")
        #expect(try fixture.chunks() == [Fixture.newChunk])
        #expect(try fixture.work(model.adapter, .recovery) == [fixture.sourceID])

        fixture.store.sourceEmbeddingModelProvider = { model.adapter }
        let secondA = try fixture.append("Version A")

        #expect(firstA.id != secondA.id)
        #expect(secondA.parentID == b.id)
        #expect(model.inputs.count == 1)
        #expect(try fixture.work(model.adapter, .recovery).isEmpty)
    }

    @Test func consecutiveEqualAppendsRetainTheirVersionsAndEmbedOnce() throws {
        let fixture = try Fixture()
        let model = ModelProbe()
        fixture.store.sourceEmbeddingModelProvider = { model.adapter }
        let first = try fixture.append("Same Markdown")
        let second = try fixture.append("Same Markdown")

        #expect(second.id != first.id)
        #expect(second.parentID == first.id)
        #expect(model.inputs.count == 1)
        #expect(try fixture.chunks() == [Fixture.newChunk])
        #expect(try fixture.work(model.adapter, .recovery).isEmpty)
    }

    @Test func appendWithTheSameInputReturnsWhileBackfillStillOwnsTheSource() async throws {
        let fixture = try Fixture()
        let store = fixture.store
        let sourceID = fixture.sourceID
        let started = AsyncStream.makeStream(of: Void.self)
        let finished = AsyncStream.makeStream(of: Result<SourceEmbeddingPublication?, any Error>.self)
        let release = DispatchSemaphore(value: 0)
        let calls = Mutex(0)
        let timedOut = Mutex(false)
        let model = SourceEmbeddingModel(identifier: "fixture-model") { _ in
            let isFirstCall = calls.withLock { count in
                count += 1
                return count == 1
            }
            if isFirstCall {
                started.continuation.yield(())
                let timeout = release.wait(timeout: .now() + .seconds(10)) == .timedOut
                timedOut.withLock { $0 = timeout }
            }
            return Fixture.newChunk
        }
        try store.storeSourceChunks(id: sourceID, chunks: [Fixture.oldChunk])
        try store.reconcileEmbeddingModel(model.identifier)
        let first = try fixture.append("Same Markdown")
        #expect(try fixture.work(model, .upgrade) == [sourceID])

        DispatchQueue(label: "test.source-reembedding-backfill").async {
            let result = Result {
                try store.reembedSourceIfNeeded(sourceID: sourceID, model: model)
            }
            finished.continuation.yield(result)
            finished.continuation.finish()
        }
        defer {
            release.signal()
            started.continuation.finish()
        }
        let observedStart: Void? = await firstValue(in: started.stream)
        try #require(observedStart != nil)

        store.sourceEmbeddingModelProvider = { model }
        let second = try fixture.append("Same Markdown")
        #expect(second.id != first.id)
        #expect(second.parentID == first.id)
        #expect(calls.withLock { $0 } == 1)
        #expect(timedOut.withLock { $0 } == false)
        #expect(try fixture.chunks().isEmpty)

        release.signal()
        let result = await firstValue(in: finished.stream)
        let publication = try #require(result).get()
        #expect(publication == .published)
        #expect(try fixture.chunks() == [Fixture.newChunk])
        #expect(try fixture.work(model, .upgrade).isEmpty)
        #expect(try fixture.work(model, .recovery).isEmpty)
    }

    @Test func equalBytesNeedNewInferenceAfterAChangedTitleAndFailedPublication() throws {
        let fixture = try Fixture()
        let model = ModelProbe()
        fixture.store.sourceEmbeddingModelProvider = { model.adapter }
        try fixture.append("Same body")
        #expect(model.inputs == ["report.txt\n\nSame body"])

        fixture.store.sourceEmbeddingModelProvider = { nil }
        try fixture.store.renameSource(id: fixture.sourceID, to: "New title")
        fixture.store.sourceEmbeddingModelProvider = { model.adapter }
        try fixture.execute("""
            CREATE TRIGGER reject_source_chunk BEFORE INSERT ON source_chunks
            BEGIN SELECT RAISE(ABORT, 'fixture publication failure'); END;
            """)
        let changed = try fixture.append("Same body")
        #expect(model.inputs == ["report.txt\n\nSame body", "New title\n\nSame body"])
        #expect(try fixture.chunks() == [Fixture.newChunk])
        #expect(try fixture.work(model.adapter, .recovery) == [fixture.sourceID])

        try fixture.execute("DROP TRIGGER reject_source_chunk")
        let retried = try fixture.append("Same body")
        #expect(retried.id != changed.id)
        #expect(model.inputs.count == 3)
        #expect(model.inputs.last == "New title\n\nSame body")
        #expect(try fixture.work(model.adapter, .recovery).isEmpty)
    }

    @Test func dedupMayDeleteTheCertifiedVersionWithoutInvalidatingItsChunks() throws {
        let fixture = try Fixture()
        let model = ModelProbe()
        try fixture.store.reconcileEmbeddingModel(model.adapter.identifier)
        let retained = try fixture.append("Native seed")
        let removed = try fixture.append("Native seed")
        #expect(try fixture.store.reembedSourceIfNeeded(sourceID: fixture.sourceID, model: model.adapter) == .published)

        let report = try fixture.store.dedupProcessedMarkdown(sourceID: fixture.sourceID, dryRun: false)

        #expect(report.collapsedCount == 1)
        #expect(report.runs.flatMap(\.droppedVersionIDs) == [removed.id])
        #expect(try fixture.store.processedMarkdownHead(sourceID: fixture.sourceID)?.id == retained.id)
        #expect(try fixture.chunks() == [Fixture.newChunk])
        #expect(try fixture.store.sourceEmbeddingSnapshot(sourceID: fixture.sourceID, model: model.adapter) == nil)
        #expect(try fixture.work(model.adapter, .recovery).isEmpty)
    }

    @Test func v58MigrationKeepsUncertifiedChunksWhenTheModelHasNotChanged() throws {
        let fixture = try Fixture()
        let model = ModelProbe()
        try fixture.store.reconcileEmbeddingModel(model.adapter.identifier)
        try fixture.append("Legacy Markdown")
        try fixture.store.storeSourceChunks(id: fixture.sourceID, chunks: [Fixture.oldChunk])
        try fixture.execute("DROP TABLE ingestion_workspaces; DROP TABLE source_embedding_state; PRAGMA user_version = 58;")

        let migrated = try GRDBWikiStore(databaseURL: fixture.databaseURL)
        #expect(migrated.pragmaValue("user_version") == String(GRDBWikiStore.schemaVersion))
        #expect(try migrated.ingestionWorkspace(for: .init(rawValue: "legacy")) == nil)
        try migrated.reconcileEmbeddingModel(model.adapter.identifier)
        #expect(try fixture.chunks() == [Fixture.oldChunk])
        #expect(try migrated.sourceEmbeddingWork(model: model.adapter, kind: .upgrade, limit: 10).isEmpty)

        migrated.sourceEmbeddingModelProvider = { model.adapter }
        _ = try migrated.appendProcessedMarkdown(sourceID: fixture.sourceID, content: "Legacy Markdown", origin: .source, note: nil)

        #expect(model.inputs.count == 1)
        #expect(try fixture.chunks() == [Fixture.newChunk])
        #expect(try migrated.sourceEmbeddingWork(model: model.adapter, kind: .recovery, limit: 10).isEmpty)
    }

    @Test func modelReadinessRecoversAnAppendAndCutoverRollsBackOnFailure() throws {
        let fixture = try Fixture()
        let oldModel = ModelProbe(identifier: "nlembedding-512")
        let newModel = ModelProbe()
        try fixture.store.storeSourceChunks(id: fixture.sourceID, chunks: [Fixture.oldChunk])
        let version = try fixture.append("Committed while unavailable")
        let previousSnapshot = try fixture.snapshot(oldModel.adapter)

        #expect(try fixture.store.processedMarkdownHead(sourceID: fixture.sourceID)?.id == version.id)
        #expect(try fixture.chunks() == [Fixture.oldChunk])
        #expect(try fixture.work(oldModel.adapter, .upgrade).isEmpty)
        #expect(try fixture.work(oldModel.adapter, .recovery) == [fixture.sourceID])

        try fixture.execute("""
            CREATE TRIGGER reject_embedder BEFORE INSERT ON embedding_meta
            BEGIN SELECT RAISE(ABORT, 'fixture cutover failure'); END;
            CREATE TRIGGER reject_embedder_update BEFORE UPDATE ON embedding_meta
            BEGIN SELECT RAISE(ABORT, 'fixture cutover failure'); END;
            """)
        #expect(throws: (any Error).self) {
            try fixture.store.reconcileEmbeddingModel(newModel.adapter.identifier)
        }
        #expect(try fixture.chunks() == [Fixture.oldChunk])
        #expect(try fixture.work(oldModel.adapter, .upgrade).isEmpty)

        try fixture.execute("DROP TRIGGER reject_embedder; DROP TRIGGER reject_embedder_update;")
        try fixture.store.reconcileEmbeddingModel(newModel.adapter.identifier)
        #expect(try fixture.chunks().isEmpty)
        #expect(try fixture.work(newModel.adapter, .upgrade) == [fixture.sourceID])
        #expect(try fixture.work(newModel.adapter, .readiness) == [fixture.sourceID])
        #expect(try fixture.store.publishSourceEmbedding(previousSnapshot, chunks: [Fixture.oldChunk]) == .modelMismatch)

        #expect(try fixture.store.reembedSourceIfNeeded(sourceID: fixture.sourceID, model: newModel.adapter) == .published)
        try fixture.store.reconcileEmbeddingModel(newModel.adapter.identifier)
        #expect(try fixture.chunks() == [Fixture.newChunk])
        #expect(try fixture.work(newModel.adapter, .upgrade).isEmpty)
        #expect(try fixture.work(newModel.adapter, .recovery).isEmpty)
    }

    @Test func recoveryFindsTitleChangesMadeWithoutAPendingHint() throws {
        let fixture = try Fixture()
        let model = ModelProbe()
        fixture.store.sourceEmbeddingModelProvider = { model.adapter }
        try fixture.append("Body")
        #expect(try fixture.work(model.adapter, .recovery).isEmpty)

        try fixture.execute("UPDATE sources SET display_name = 'Changed outside the store';")
        #expect(try fixture.work(model.adapter, .upgrade).isEmpty)
        #expect(try fixture.work(model.adapter, .recovery) == [fixture.sourceID])
        #expect(try fixture.store.reembedSourceIfNeeded(sourceID: fixture.sourceID, model: model.adapter) == .published)
        #expect(model.inputs.last == "Changed outside the store\n\nBody")
        #expect(try fixture.work(model.adapter, .recovery).isEmpty)
    }

    @Test func titleIdentityUsesUTF8BytesEvenForCanonicallyEquivalentNames() throws {
        let fixture = try Fixture()
        let model = ModelProbe()
        fixture.store.sourceEmbeddingModelProvider = { model.adapter }
        try fixture.store.renameSource(id: fixture.sourceID, to: "Café")
        try fixture.append("Body")
        let alreadyEmbedded = try #require(model.inputs.last)

        try fixture.execute("UPDATE sources SET display_name = 'Cafe\u{301}';")
        #expect(try fixture.work(model.adapter, .recovery) == [fixture.sourceID])
        #expect(try fixture.store.reembedSourceIfNeeded(sourceID: fixture.sourceID, model: model.adapter) == .published)
        let reembedded = try #require(model.inputs.last)
        #expect(alreadyEmbedded == reembedded)
        #expect(Data(alreadyEmbedded.utf8) != Data(reembedded.utf8))
    }

    @Test func legacyChunkWritesInvalidateTrackedCertificatesWithoutCountingAsAnUpgrade() throws {
        let fixture = try Fixture()
        let model = ModelProbe()
        fixture.store.sourceEmbeddingModelProvider = { model.adapter }
        try fixture.append("Body")
        #expect(try fixture.work(model.adapter, .recovery).isEmpty)

        try fixture.store.storeSourceChunks(id: fixture.sourceID, chunks: [Fixture.oldChunk])
        #expect(try fixture.chunks() == [Fixture.oldChunk])
        #expect(try fixture.work(model.adapter, .upgrade).isEmpty)
        #expect(try fixture.work(model.adapter, .recovery) == [fixture.sourceID])
        #expect(try fixture.store.reembedSourceIfNeeded(sourceID: fixture.sourceID, model: model.adapter) == .published)

        try fixture.store.storeSourceChunks(id: fixture.sourceID, chunks: [])
        #expect(try fixture.chunks().isEmpty)
        #expect(try fixture.work(model.adapter, .upgrade).isEmpty)
        #expect(try fixture.work(model.adapter, .recovery) == [fixture.sourceID])
    }

    @Test func anEmptyChunkSetCanCompleteIndexing() throws {
        let fixture = try Fixture()
        let model = ModelProbe()
        try fixture.store.reconcileEmbeddingModel(model.adapter.identifier)
        try fixture.execute("UPDATE sources SET filename = '', display_name = NULL;")
        #expect(try fixture.work(model.adapter, .upgrade) == [fixture.sourceID])

        #expect(try fixture.store.reembedSourceIfNeeded(sourceID: fixture.sourceID, model: model.adapter) == .published)
        #expect(model.inputs.isEmpty)
        #expect(try fixture.chunks().isEmpty)
        #expect(try fixture.work(model.adapter, .upgrade).isEmpty)
        #expect(try fixture.work(model.adapter, .recovery).isEmpty)
    }

    @Test func aSourceWithoutMarkdownIndexesItsTitle() throws {
        let fixture = try Fixture()
        let model = ModelProbe()
        try fixture.store.reconcileEmbeddingModel(model.adapter.identifier)
        #expect(try fixture.work(model.adapter, .upgrade) == [fixture.sourceID])

        #expect(try fixture.store.reembedSourceIfNeeded(sourceID: fixture.sourceID, model: model.adapter) == .published)
        #expect(model.inputs == ["report.txt"])
        #expect(try fixture.work(model.adapter, .upgrade).isEmpty)
    }

    @Test(arguments: SourceMarkdownOrigin.allCases)
    func appendEmitsOneSourceEventAndPublicationEmitsNone(origin: SourceMarkdownOrigin) async throws {
        let fixture = try Fixture()
        let model = ModelProbe()
        try fixture.store.reconcileEmbeddingModel(model.adapter.identifier)
        let wikiID = WikiID(rawValue: "source-reembedding-tests")
        let bus = WikiEventBus(wikiID: wikiID)
        fixture.store.eventBus = bus

        let events = AsyncStream.makeStream(of: ResourceChangeEvent.self)
        let token = bus.subscribe(nil) { event in
            events.continuation.yield(event)
        }
        defer {
            bus.unsubscribe(token)
            events.continuation.finish()
        }

        let version = try fixture.append("Fire one event", origin: origin)
        #expect(version.origin == origin)
        let snapshot = try fixture.snapshot(model.adapter)
        #expect(try fixture.store.publishSourceEmbedding(snapshot, chunks: [Fixture.newChunk]) == .published)
        // The marker's sequence gives the total even if main-actor delivery reorders events.
        let marker = ResourceChangeEvent(wikiID: wikiID, kind: nil, id: "test-marker", change: .updated)
        bus.emit(marker)

        let observed = await withTaskGroup(of: [ResourceChangeEvent].self) { group in
            group.addTask {
                var observed: [ResourceChangeEvent] = []
                for await event in events.stream {
                    observed.append(event)
                    if observed.count == 2 { break }
                }
                return observed
            }
            group.addTask {
                do {
                    try await Task.sleep(for: .seconds(5))
                } catch is CancellationError {
                    return []
                } catch {
                    Issue.record("event watchdog failed: \(error)")
                }
                return []
            }
            let first = await group.next() ?? []
            group.cancelAll()
            return first.sorted { $0.seq < $1.seq }
        }
        #expect(observed == [
            ResourceChangeEvent(wikiID: wikiID, kind: .source, id: fixture.sourceID.rawValue, change: .updated, seq: 1),
            ResourceChangeEvent(wikiID: wikiID, kind: nil, id: marker.id, change: .updated, seq: 2),
        ])
    }

    private final class ModelProbe: Sendable {
        private let identifier: String
        private let recorded = Mutex<[String]>([])

        init(identifier: String = "fixture-model") {
            self.identifier = identifier
        }

        var inputs: [String] { recorded.withLock { $0 } }

        var adapter: SourceEmbeddingModel {
            SourceEmbeddingModel(identifier: identifier) { text in
                self.recorded.withLock { $0.append(text) }
                return Fixture.newChunk
            }
        }
    }

    private func firstValue<Element: Sendable>(in stream: AsyncStream<Element>) async -> Element? {
        await withTaskGroup(of: Element?.self) { group in
            group.addTask {
                var iterator = stream.makeAsyncIterator()
                return await iterator.next()
            }
            group.addTask {
                do {
                    try await Task.sleep(for: .seconds(5))
                } catch is CancellationError {
                    return nil
                } catch {
                    Issue.record("stream watchdog failed: \(error)")
                }
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private final class Fixture {
        static let oldChunk = Data([0, 0, 0, 0])
        static let newChunk = Data([0, 0, 128, 63])
        let directory: URL
        let databaseURL: URL
        let store: GRDBWikiStore
        let sourceID: SourceID

        init() throws {
            let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            directory = project.appendingPathComponent("tmp/source-reembedding-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            databaseURL = directory.appendingPathComponent("WikiFS.sqlite")
            store = try GRDBWikiStore(databaseURL: databaseURL)
            store.sourceEmbeddingModelProvider = { nil }
            sourceID = try store.addSource(filename: "report.txt", data: Data("Source bytes".utf8)).id
        }

        deinit {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                Issue.record("fixture cleanup failed: \(error)")
            }
        }

        @discardableResult
        func append(_ body: String, origin: SourceMarkdownOrigin = .source) throws -> SourceMarkdownVersion {
            try store.appendProcessedMarkdown(sourceID: sourceID, content: body, origin: origin, note: nil)
        }

        func snapshot(_ model: SourceEmbeddingModel) throws -> SourceEmbeddingSnapshot {
            try #require(try store.sourceEmbeddingSnapshot(sourceID: sourceID, model: model))
        }

        func work(_ model: SourceEmbeddingModel, _ kind: SourceEmbeddingWorkKind) throws -> [SourceID] {
            try store.sourceEmbeddingWork(model: model, kind: kind, limit: 10)
        }

        func execute(_ sql: String) throws {
            try withSQLite { db in
                let result = sqlite3_exec(db, sql, nil, nil, nil)
                try #require(result == SQLITE_OK, "\(String(cString: sqlite3_errmsg(db)))")
            }
        }

        func chunks() throws -> [Data] {
            try withSQLite { db in
                var statement: OpaquePointer?
                try #require(sqlite3_prepare_v2(db, "SELECT embedding FROM source_chunks ORDER BY chunk_idx;", -1, &statement, nil) == SQLITE_OK)
                defer { sqlite3_finalize(statement) }
                var chunks: [Data] = []
                var rc = sqlite3_step(statement)
                while rc == SQLITE_ROW {
                    let bytes = try #require(sqlite3_column_blob(statement, 0))
                    chunks.append(Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0))))
                    rc = sqlite3_step(statement)
                }
                try #require(rc == SQLITE_DONE, "\(String(cString: sqlite3_errmsg(db)))")
                return chunks
            }
        }

        private func withSQLite<T>(_ operation: (OpaquePointer) throws -> T) throws -> T {
            var connection: OpaquePointer?
            let result = sqlite3_open_v2(databaseURL.path, &connection, SQLITE_OPEN_READWRITE, nil)
            defer { sqlite3_close(connection) }
            try #require(result == SQLITE_OK)
            return try operation(try #require(connection))
        }
    }
}
