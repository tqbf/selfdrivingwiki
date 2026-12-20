#if os(macOS)
import Dispatch
import Foundation
import SQLite3
import Synchronization
import Testing
@testable import WikiFSCore
@testable import wikid

@Suite(.serialized, .timeLimit(.minutes(1)))
struct SourceEmbeddingSchedulerTests {
    private static let vector = Data([0, 0, 128, 63])

    @Test func supersededRunSkipsIntermediateHeadsAndCertifiesLatestInputOnce() async throws {
        let wiki = try Fixture()
        let probe = Probe(blockingCalls: [1, 2])
        let scheduler = makeScheduler(model: probe.model)
        defer { probe.releaseAll() }

        try wiki.append("Version A")
        await wiki.register(on: scheduler)
        #expect(try await next(probe.started.stream) == "report.txt\n\nVersion A")

        try wiki.append("Version B")
        await wiki.wake(scheduler)
        let latest = try wiki.append("Version C")
        await wiki.wake(scheduler)
        probe.release()
        #expect(try await next(probe.started.stream) == "report.txt\n\nVersion C")
        #expect(try wiki.chunkCount() == 0)
        #expect(try wiki.semanticSources().isEmpty)

        let repeated = try wiki.append("Version C")
        #expect(repeated.id != latest.id)
        #expect(repeated.parentID == latest.id)
        await wiki.wake(scheduler)
        probe.release()
        try await drain(scheduler)
        await wiki.retire(on: scheduler)

        #expect(probe.inputs == ["report.txt\n\nVersion A", "report.txt\n\nVersion C"])
        #expect(try wiki.semanticSources() == [wiki.sourceID])
        #expect(try wiki.work(probe.model).isEmpty)
    }

    @Test func supersededSourceReturnsBehindAnEligibleSourceInAnotherWiki() async throws {
        let firstWiki = try Fixture()
        let secondWiki = try Fixture()
        let probe = Probe(blockingCalls: [1, 2])
        let scheduler = makeScheduler(model: probe.model)
        defer { probe.releaseAll() }
        await firstWiki.register(on: scheduler)
        await secondWiki.register(on: scheduler)
        try await drain(scheduler)

        try firstWiki.append("First wiki initial input")
        await firstWiki.wake(scheduler)
        #expect(try await next(probe.started.stream) == "report.txt\n\nFirst wiki initial input")

        try firstWiki.append("First wiki successor")
        await firstWiki.wake(scheduler)
        try secondWiki.append("Second wiki input")
        await secondWiki.wake(scheduler)
        probe.release()

        #expect(try await next(probe.started.stream) == "report.txt\n\nSecond wiki input")
        #expect(try firstWiki.chunkCount() == 0)
        probe.release()
        try await drain(scheduler)
        await firstWiki.retire(on: scheduler)
        await secondWiki.retire(on: scheduler)

        #expect(probe.inputs == [
            "report.txt\n\nFirst wiki initial input",
            "report.txt\n\nSecond wiki input",
            "report.txt\n\nFirst wiki successor",
        ])
        #expect(try firstWiki.work(probe.model).isEmpty)
        #expect(try secondWiki.work(probe.model).isEmpty)
    }

    @Test func returningToCertifiedHeadDuringInferenceRestoresSemanticVisibility() async throws {
        let wiki = try Fixture()
        let probe = Probe(blockingCalls: [2])
        let scheduler = makeScheduler(model: probe.model)
        defer { probe.releaseAll() }

        let original = try wiki.append("Version A")
        await wiki.register(on: scheduler)
        try await drain(scheduler)
        #expect(try wiki.semanticSources() == [wiki.sourceID])

        let intermediate = try wiki.append("Version B")
        await wiki.wake(scheduler)
        // The first start notification belongs to the completed A run.
        #expect(try await next(probe.started.stream) == "report.txt\n\nVersion A")
        #expect(try await next(probe.started.stream) == "report.txt\n\nVersion B")
        #expect(try wiki.semanticSources().isEmpty)
        let lexical = try wiki.store.listSources().filter { $0.id == wiki.sourceID }
        #expect(try wiki.semanticSources(lexical: lexical) == [wiki.sourceID])

        let restored = try wiki.append("Version A")
        #expect(restored.id != original.id)
        #expect(restored.parentID == intermediate.id)
        await wiki.wake(scheduler)
        #expect(try wiki.semanticSources() == [wiki.sourceID])
        probe.release()
        try await drain(scheduler)
        await wiki.retire(on: scheduler)

        #expect(probe.inputs == ["report.txt\n\nVersion A", "report.txt\n\nVersion B"])
        #expect(try wiki.semanticSources() == [wiki.sourceID])
        #expect(try wiki.work(probe.model).isEmpty)
    }

    @Test func registrationRecoversCommittedInputWithoutWakeAfterReopen() async throws {
        let wiki = try Fixture()
        let probe = Probe()
        let committed = try wiki.append("Committed without a wake")
        let reopened = try GRDBWikiStore(databaseURL: wiki.databaseURL, sourceEmbeddingPolicy: .daemonManaged)
        let scheduler = makeScheduler(model: probe.model)

        await scheduler.register(wikiID: wiki.id, store: reopened, fence: wiki.fence, configure: {})
        try await drain(scheduler)
        await wiki.retire(on: scheduler)

        #expect(try reopened.processedMarkdownHead(sourceID: wiki.sourceID)?.id == committed.id)
        #expect(probe.inputs == ["report.txt\n\nCommitted without a wake"])
        #expect(try wiki.work(probe.model).isEmpty)
    }

    @Test func appendFailureRollsBackHeadAndLeavesCertifiedChunksCurrent() async throws {
        let wiki = try Fixture()
        let probe = Probe()
        let scheduler = makeScheduler(model: probe.model)
        let committed = try wiki.append("Certified input")
        await wiki.register(on: scheduler)
        try await drain(scheduler)
        try wiki.execute("""
            CREATE TRIGGER reject_pending_embedding BEFORE UPDATE ON source_embedding_state
            BEGIN SELECT RAISE(ABORT, 'fixture append failure'); END;
            """)

        #expect(throws: (any Error).self) { try wiki.append("Rolled back input") }
        await wiki.wake(scheduler)
        try await drain(scheduler)
        await wiki.retire(on: scheduler)

        #expect(try wiki.store.processedMarkdownHead(sourceID: wiki.sourceID)?.id == committed.id)
        #expect(try wiki.store.processedMarkdownHistory(sourceID: wiki.sourceID).map(\.id) == [committed.id])
        #expect(try wiki.semanticSources() == [wiki.sourceID])
        #expect(try wiki.work(probe.model).isEmpty)
        #expect(probe.inputs == ["report.txt\n\nCertified input"])
    }

    @Test(arguments: [true, false])
    func deletionOrRetirementFencesPublication(invalidateByDeletingSource: Bool) async throws {
        let wiki = try Fixture()
        let probe = Probe(blockingCalls: [1])
        let scheduler = makeScheduler(model: probe.model)
        defer { probe.releaseAll() }
        try wiki.append("In flight")
        await wiki.register(on: scheduler)
        #expect(try await next(probe.started.stream) == "report.txt\n\nIn flight")

        if invalidateByDeletingSource {
            try wiki.store.deleteSource(id: wiki.sourceID)
            await wiki.wake(scheduler)
        } else {
            await wiki.retire(on: scheduler)
        }
        probe.release()
        try await drain(scheduler)
        await wiki.retire(on: scheduler)

        #expect(probe.inputs == ["report.txt\n\nIn flight"])
        #expect(try wiki.semanticSources().isEmpty)
        #expect(try wiki.work(probe.model) == (invalidateByDeletingSource ? [] : [wiki.sourceID]))
    }

    @Test func recoveryTimerStartsCommittedWorkWhenTheModelBecomesAvailable() async throws {
        let wiki = try Fixture()
        let probe = Probe()
        let model = Mutex<SourceEmbeddingModel?>(nil)
        let clock = ManualClock()
        let scheduler = SourceEmbeddingScheduler(
            executor: DaemonEmbeddingExecutor(),
            currentModel: { model.withLock { $0 } },
            clock: clock.adapter,
            policy: .init(recoveryInterval: .seconds(20)))

        try wiki.append("Model still loading")
        await wiki.register(on: scheduler)
        try await drain(scheduler)
        #expect(probe.inputs.isEmpty)
        #expect(try wiki.work(probe.model) == [wiki.sourceID])

        model.withLock { $0 = probe.model }
        clock.advance(by: .seconds(20))
        #expect(try await next(probe.started.stream) == "report.txt\n\nModel still loading")
        try await drain(scheduler)
        await wiki.retire(on: scheduler)
        #expect(try wiki.work(probe.model).isEmpty)
    }

    enum Failure: CaseIterable {
        case inference, publication
    }

    @Test(arguments: Failure.allCases)
    func partialEmbeddingFailureRetriesAfterUnrelatedSourceProgresses(failure: Failure) async throws {
        let wiki = try Fixture()
        let probe = Probe(failingCalls: failure == .inference ? [2] : [])
        if failure == .publication {
            try wiki.execute("""
                CREATE TRIGGER reject_second_chunk BEFORE INSERT ON source_chunks
                WHEN NEW.chunk_idx = 1
                BEGIN SELECT RAISE(ABORT, 'fixture publication failure'); END;
                """)
        }
        let clock = ManualClock()
        let scheduler = SourceEmbeddingScheduler(
            executor: DaemonEmbeddingExecutor(),
            currentModel: { probe.model },
            clock: clock.adapter,
            policy: .init(recoveryInterval: .seconds(20), initialRetry: .seconds(2)))
        try wiki.append(String(repeating: "long paragraph text. ", count: 450))
        await wiki.register(on: scheduler)
        try await drain(scheduler)
        let failedAttemptCalls = probe.inputs.count
        #expect(failedAttemptCalls >= 2)
        #expect(try wiki.work(probe.model) == [wiki.sourceID])
        #expect(try wiki.chunkCount() == 0)
        #expect(try wiki.semanticSources().isEmpty)

        let other = try wiki.store.addSource(filename: "other.txt", data: Data("other bytes".utf8))
        _ = try wiki.store.appendProcessedMarkdown(
            sourceID: other.id, content: "Other body", origin: .source, note: nil)
        await scheduler.wake(wikiID: wiki.id, fence: wiki.fence, sourceID: other.id)
        try await drain(scheduler)
        #expect(probe.inputs.count == failedAttemptCalls + 1)
        #expect(try wiki.semanticSources() == [other.id])
        if failure == .publication {
            try wiki.execute("DROP TRIGGER reject_second_chunk")
        }

        clock.advance(by: .seconds(2))
        let notificationsThroughFirstRetryCall = failedAttemptCalls + 2
        for _ in 0..<notificationsThroughFirstRetryCall {
            _ = try await next(probe.started.stream)
        }
        try await drain(scheduler)
        await wiki.retire(on: scheduler)
        #expect(try wiki.work(probe.model).isEmpty)
        #expect(Set(try wiki.semanticSources()) == [wiki.sourceID, other.id])
    }

    private func makeScheduler(model: SourceEmbeddingModel) -> SourceEmbeddingScheduler {
        SourceEmbeddingScheduler(executor: DaemonEmbeddingExecutor(), currentModel: { model })
    }

    private struct Timeout: Error {}

    private func drain(_ scheduler: SourceEmbeddingScheduler) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await scheduler.waitUntilIdle() }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                throw Timeout()
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    private func next<Value: Sendable>(_ stream: AsyncStream<Value>) async throws -> Value {
        try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask {
                for await value in stream { return value }
                throw CancellationError()
            }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                throw Timeout()
            }
            defer { group.cancelAll() }
            return try #require(try await group.next())
        }
    }

    private final class Probe: Sendable {
        let started = AsyncStream.makeStream(of: String.self)
        private let recorded = Mutex<[String]>([])
        private let gate = DispatchSemaphore(value: 0)
        private let blockingCalls: Set<Int>
        private let failingCalls: Set<Int>

        init(blockingCalls: Set<Int> = [], failingCalls: Set<Int> = []) {
            self.blockingCalls = blockingCalls
            self.failingCalls = failingCalls
        }

        var inputs: [String] { recorded.withLock { $0 } }

        var model: SourceEmbeddingModel {
            SourceEmbeddingModel(identifier: "scheduler-fixture") { input in
                let call = self.recorded.withLock { inputs in
                    inputs.append(input)
                    return inputs.count
                }
                self.started.continuation.yield(input)
                if self.blockingCalls.contains(call),
                   self.gate.wait(timeout: .now() + .seconds(10)) == .timedOut {
                    Issue.record("scheduler did not release inference")
                    return nil
                }
                return self.failingCalls.contains(call) ? nil : SourceEmbeddingSchedulerTests.vector
            }
        }

        func release() { gate.signal() }

        func releaseAll() {
            for _ in blockingCalls { release() }
            started.continuation.finish()
        }
    }

    private final class ManualClock: Sendable {
        private struct State: Sendable {
            var now: Duration = .zero
            var waiters: [UUID: (Duration, AsyncStream<Void>.Continuation)] = [:]
        }

        private let state = Mutex(State())

        var adapter: SourceEmbeddingScheduler.Clock {
            .init(now: { self.state.withLock { $0.now } }, sleepUntil: { try await self.sleep(until: $0) })
        }

        func advance(by duration: Duration) {
            let ready = state.withLock { state in
                state.now += duration
                let ready = state.waiters.filter { $0.value.0 <= state.now }
                for id in ready.keys { state.waiters.removeValue(forKey: id) }
                return ready.values.map { $0.1 }
            }
            for waiter in ready { waiter.finish() }
        }

        private func sleep(until deadline: Duration) async throws {
            let id = UUID()
            let signal = AsyncStream.makeStream(of: Void.self)
            let registered = state.withLock { state in
                guard deadline > state.now else { return false }
                state.waiters[id] = (deadline, signal.continuation)
                return true
            }
            if registered {
                defer { state.withLock { _ = $0.waiters.removeValue(forKey: id) } }
                for await _ in signal.stream { break }
            }
            try Task.checkCancellation()
        }
    }

    private final class Fixture {
        let id = WikiID(rawValue: ULID.generate())
        let fence = DaemonEmbeddingFence()
        let sourceID: SourceID
        let directory: URL
        let databaseURL: URL
        let store: GRDBWikiStore

        init() throws {
            let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            directory = project.appendingPathComponent("tmp/source-scheduler-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            databaseURL = directory.appendingPathComponent("WikiFS.sqlite")
            store = try GRDBWikiStore(databaseURL: databaseURL, sourceEmbeddingPolicy: .daemonManaged)
            sourceID = try store.addSource(filename: "report.txt", data: Data("source bytes".utf8)).id
        }

        deinit {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                Issue.record("scheduler fixture cleanup failed: \(error)")
            }
        }

        @discardableResult
        func append(_ body: String) throws -> SourceMarkdownVersion {
            try store.appendProcessedMarkdown(sourceID: sourceID, content: body, origin: .source, note: nil)
        }

        func register(on scheduler: SourceEmbeddingScheduler) async {
            await scheduler.register(wikiID: id, store: store, fence: fence, configure: {})
        }

        func wake(_ scheduler: SourceEmbeddingScheduler) async {
            await scheduler.wake(wikiID: id, fence: fence, sourceID: sourceID)
        }

        func retire(on scheduler: SourceEmbeddingScheduler) async {
            fence.retire()
            await scheduler.retire(wikiID: id, fence: fence)
        }

        func semanticSources(lexical: [SourceSummary]? = nil) throws -> [SourceID] {
            try store.searchSimilarSources(
                query: "fixture", queryBlob: SourceEmbeddingSchedulerTests.vector,
                limit: 10, bm25Leg: lexical).map(\.id)
        }

        func work(_ model: SourceEmbeddingModel) throws -> [SourceID] {
            try store.sourceEmbeddingWork(model: model, kind: .readiness, limit: 10)
        }

        func execute(_ sql: String) throws {
            try withSQLite { db in
                let result = sqlite3_exec(db, sql, nil, nil, nil)
                try #require(result == SQLITE_OK, "\(String(cString: sqlite3_errmsg(db)))")
            }
        }

        func chunkCount() throws -> Int {
            try withSQLite { db in
                var statement: OpaquePointer?
                let result = sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM source_chunks;", -1, &statement, nil)
                defer { sqlite3_finalize(statement) }
                try #require(result == SQLITE_OK)
                try #require(sqlite3_step(statement) == SQLITE_ROW)
                return Int(sqlite3_column_int(statement, 0))
            }
        }

        private func withSQLite<Result>(_ body: (OpaquePointer) throws -> Result) throws -> Result {
            var connection: OpaquePointer?
            let opened = sqlite3_open_v2(databaseURL.path, &connection, SQLITE_OPEN_READWRITE, nil)
            defer { sqlite3_close(connection) }
            try #require(opened == SQLITE_OK)
            return try body(try #require(connection))
        }
    }
}
#endif
