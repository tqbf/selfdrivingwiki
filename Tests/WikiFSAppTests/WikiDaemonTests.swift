#if os(macOS)
import Dispatch
import Foundation
import Synchronization
import Testing
import WikiDaemonContract
@testable import WikiFSCore
@testable import wikid

/// Tests for the `WikiDaemon` — the daemon's in-process registry + store
/// lifecycle logic. These test the daemon directly (not over XPC), using a
/// temp container directory for hermetic isolation. See
/// `plans/multi-wiki-daemon.md` §4.2 + §9 (Phase 1E).
@Suite(.serialized, .timeLimit(.minutes(2)))
struct WikiDaemonTests {

    private func tempDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wikid-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeDaemon(dir: URL) -> WikiDaemon {
        WikiDaemon(containerDirectory: dir)
    }

    @Test("production create publishes the exact child-profile store")
    func productionCreateUsesChildProfileStore() async throws {
        let directory = tempDirectory()
        let daemon = try await WikiDaemon.profileBackedForTesting(containerDirectory: directory)
        let data = try #require(await daemon.createWiki(name: "Profile Created"))
        let descriptor = try JSONDecoder().decode(WikiDescriptor.self, from: data)

        let first = try daemon.resolvePreparedStore(wikiID: descriptor.id)
        try await daemon.prepareWiki(descriptor.id)
        let second = try daemon.resolvePreparedStore(wikiID: descriptor.id)

        #expect(first === second)
        #expect(descriptor.homePageID != nil)
        await daemon.shutdown()
    }

    @Test func homeSeedSkipsCreationWhenListPagesThrows() {
        enum ReadError: Error { case unavailable }
        var descriptor = WikiDescriptor.make(displayName: "Existing Wiki")
        descriptor.homePageID = PageID(rawValue: ULID.generate())

        let result = WikiDaemon.descriptorAfterHomeSeed(
            descriptor,
            listPages: { throw ReadError.unavailable },
            createHome: {
                Issue.record("Home must not be created after a failed read")
                return PageID(rawValue: ULID.generate())
            })

        #expect(result == descriptor)
    }

    @Test func homeSeedPreservesConfiguredHomeInEmptyStore() {
        var descriptor = WikiDescriptor.make(displayName: "Recreated Wiki")
        descriptor.homePageID = PageID(rawValue: ULID.generate())
        var createdHome = false

        let result = WikiDaemon.descriptorAfterHomeSeed(
            descriptor,
            listPages: { [] },
            createHome: {
                createdHome = true
                return PageID(rawValue: ULID.generate())
            })

        #expect(createdHome)
        #expect(result == descriptor)
    }

    @Test func homeSeedSetsHomeInFreshEmptyStore() {
        let descriptor = WikiDescriptor.make(displayName: "Fresh Wiki")
        let homeID = PageID(rawValue: ULID.generate())

        let result = WikiDaemon.descriptorAfterHomeSeed(
            descriptor, listPages: { [] }, createHome: { homeID })

        #expect(result.homePageID == homeID)
    }

    @Test func readinessRecoversAnAppendWithoutAnotherStoreOpen() async throws {
        let store = try GRDBWikiStore()
        store.sourceEmbeddingModelProvider = { nil }
        let source = try store.addSource(filename: "pending.txt", data: Data("raw".utf8))
        let model = SourceEmbeddingModel(identifier: "daemon-readiness-fixture") { _ in Data([1, 2, 3, 4]) }
        let available = Mutex(false)
        let wikiID = WikiID(rawValue: ULID.generate())
        let runner = DaemonSearchUpgradeRunner(recoveryInterval: .milliseconds(10)) {
            available.withLock { $0 ? model : nil }
        }
        defer { runner.shutdown() }

        try store.reconcileEmbeddingModel("retired-daemon-readiness-fixture")
        try store.storeSourceChunks(id: source.id, chunks: [Data([4, 3, 2, 1])])
        runner.register(wikiID: wikiID, store: store, configure: {})
        _ = try store.appendProcessedMarkdown(sourceID: source.id, content: "Committed before readiness", origin: .source, note: nil)
        #expect(try store.sourceEmbeddingWork(model: model, kind: .upgrade, limit: 10).isEmpty)
        #expect(try store.sourceEmbeddingWork(model: model, kind: .readiness, limit: 10) == [source.id])

        available.withLock { $0 = true }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while clock.now < deadline,
              try !store.sourceEmbeddingWork(model: model, kind: .readiness, limit: 10).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try store.sourceEmbeddingWork(model: model, kind: .readiness, limit: 10).isEmpty)
    }

    enum RetirementInference: CaseIterable, Sendable {
        case pageUpgrade
        case sourceScheduler
    }

    @Test(arguments: RetirementInference.allCases)
    func wikiDeletionDefersArtifactsUntilOffloadedInferenceExits(target: RetirementInference) async throws {
        let directory = tempDirectory()
        let entered = Mutex(false)
        let release = DispatchSemaphore(value: 0)
        let model = SourceEmbeddingModel(identifier: "daemon-retirement-fixture") { _ in
            entered.withLock { $0 = true }
            _ = release.wait(timeout: .now() + .seconds(10))
            return Data([1, 2, 3, 4])
        }
        let daemon = WikiDaemon(
            containerDirectory: directory,
            testFixtureMakeStore: { try GRDBWikiStore(databaseURL: $0, sourceEmbeddingPolicy: $1) },
            testEmbeddingModel: { model })
        let runner = daemon.searchUpgradeRunner
        let outcomes = Mutex<[DaemonSearchUpgradeEvent.State]>([])
        defer {
            release.signal()
            runner.shutdown()
        }

        let data = try #require(daemon.testFixtureCreateWiki(name: "Deleting wiki"))
        let wikiID = try JSONDecoder().decode(WikiDescriptor.self, from: data).id
        let databaseURL = directory.appendingPathComponent("\(wikiID.rawValue).sqlite")
        let store = try daemon.resolvePreparedStore(wikiID: wikiID)
        switch target {
        case .pageUpgrade:
            _ = try store.createPage(title: "Page requiring an embedding", body: "Page body")
            let started = await runner.start(wikiID: wikiID, store: store) { event in
                outcomes.withLock { $0.append(event.state) }
            }
            #expect(started.outcome == .started)
        case .sourceScheduler:
            let source = try store.addSource(filename: "held.txt", data: Data("original".utf8))
            _ = try store.appendProcessedMarkdown(
                sourceID: source.id, content: "Held in the scheduler", origin: .source, note: nil)
        }
        let clock = ContinuousClock()
        let inferenceDeadline = clock.now.advanced(by: .seconds(5))
        while clock.now < inferenceDeadline, !entered.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(entered.withLock { $0 })

        #expect(await daemon.deleteWikiOverSocket(id: wikiID))
        #expect(FileManager.default.fileExists(atPath: databaseURL.path))
        let retriggered = await runner.start(wikiID: wikiID, store: store) { _ in }
        #expect(retriggered.outcome == .embedderUnavailable)
        #expect(runner.hasJobs(wikiID: wikiID))

        release.signal()
        let deletionDeadline = clock.now.advanced(by: .seconds(5))
        while clock.now < deletionDeadline, FileManager.default.fileExists(atPath: databaseURL.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: databaseURL.path) == false)
        #expect(runner.hasJobs(wikiID: wikiID) == false)
        if target == .pageUpgrade {
            #expect(outcomes.withLock { $0.last } == .failed)
        }
        await daemon.shutdown()
    }

    // MARK: - Registry: listWikis

    @Test func listWikisEmptyOnFreshDirectory() {
        let dir = tempDirectory()
        let daemon = makeDaemon(dir: dir)
        let data = daemon.listWikis()
        let wikis = try! JSONDecoder().decode([WikiDescriptor].self, from: data)
        #expect(wikis.isEmpty)
    }

    @Test func listWikisReturnsCreatedWikis() {
        let dir = tempDirectory()
        let daemon = makeDaemon(dir: dir)
        _ = daemon.testFixtureCreateWiki(name: "Alpha")
        _ = daemon.testFixtureCreateWiki(name: "Beta")
        let data = daemon.listWikis()
        let wikis = try! JSONDecoder().decode([WikiDescriptor].self, from: data)
        #expect(wikis.count == 2)
        // MRU: most recently created/used first. Beta was created last.
        #expect(wikis[0].displayName == "Beta")
        #expect(wikis[1].displayName == "Alpha")
    }

    // MARK: - Registry: createWiki

    @Test func createWikiReturnsDescriptor() throws {
        let dir = tempDirectory()
        let daemon = makeDaemon(dir: dir)
        let data = try #require(daemon.testFixtureCreateWiki(name: "My Wiki"))
        let descriptor = try JSONDecoder().decode(WikiDescriptor.self, from: data)
        #expect(descriptor.displayName == "My Wiki")
        #expect(!descriptor.id.rawValue.isEmpty)
        #expect(descriptor.homePageID != nil)  // Home page is seeded
    }

    @Test func createWikiTrimsWhitespace() throws {
        let dir = tempDirectory()
        let daemon = makeDaemon(dir: dir)
        let data = try #require(daemon.testFixtureCreateWiki(name: "  Spaced  "))
        let descriptor = try JSONDecoder().decode(WikiDescriptor.self, from: data)
        #expect(descriptor.displayName == "Spaced")
    }

    @Test func createWikiUsesDefaultNameForEmpty() throws {
        let dir = tempDirectory()
        let daemon = makeDaemon(dir: dir)
        let data = try #require(daemon.testFixtureCreateWiki(name: "   "))
        let descriptor = try JSONDecoder().decode(WikiDescriptor.self, from: data)
        #expect(descriptor.displayName == "Untitled Wiki")
    }

    @Test func createWikiCreatesDBFile() throws {
        let dir = tempDirectory()
        let daemon = makeDaemon(dir: dir)
        let data = try #require(daemon.testFixtureCreateWiki(name: "Test"))
        let descriptor = try JSONDecoder().decode(WikiDescriptor.self, from: data)
        let dbURL = dir.appendingPathComponent("\(descriptor.id.rawValue).sqlite")
        #expect(FileManager.default.fileExists(atPath: dbURL.path))
    }

    @Test func createWikiSeedsHomePage() async throws {
        let dir = tempDirectory()
        let daemon = makeDaemon(dir: dir)
        let data = try #require(daemon.testFixtureCreateWiki(name: "Test"))
        let descriptor = try JSONDecoder().decode(WikiDescriptor.self, from: data)
        #expect(descriptor.homePageID != nil)

        // Verify the Home page actually exists in the DB
        let dbURL = dir.appendingPathComponent("\(descriptor.id.rawValue).sqlite")
        let store = try StoreBackend.current.makeStore(databaseURL: dbURL)
        let pages = try await store.listPages(sortBy: .newestFirst)
        #expect(pages.count == 1)
        #expect(pages[0].title == "Home")
    }

    @Test func createWikiPersistsToRegistry() throws {
        let dir = tempDirectory()
        let daemon = makeDaemon(dir: dir)
        _ = daemon.testFixtureCreateWiki(name: "Persisted")
        // Re-load the registry from disk — it should survive
        let registry = WikiRegistry.load(from: dir)
        #expect(registry.wikis.count == 1)
        #expect(registry.wikis[0].displayName == "Persisted")
    }

    // MARK: - Registry: resolveWiki

    @Test func resolveWikiByULID() throws {
        let dir = tempDirectory()
        let daemon = makeDaemon(dir: dir)
        let createData = try #require(daemon.testFixtureCreateWiki(name: "Find Me"))
        let created = try JSONDecoder().decode(WikiDescriptor.self, from: createData)

        let resolveData = try #require(daemon.resolveWiki(selector: created.id.rawValue))
        let resolved = try JSONDecoder().decode(WikiDescriptor.self, from: resolveData)
        #expect(resolved.id == created.id)
        #expect(resolved.displayName == "Find Me")
    }

    @Test func resolveWikiByDisplayName() throws {
        let dir = tempDirectory()
        let daemon = makeDaemon(dir: dir)
        _ = daemon.testFixtureCreateWiki(name: "By Name")

        let resolveData = try #require(daemon.resolveWiki(selector: "By Name"))
        let resolved = try JSONDecoder().decode(WikiDescriptor.self, from: resolveData)
        #expect(resolved.displayName == "By Name")
    }

    @Test func resolveWikiReturnsNilForUnknown() {
        let dir = tempDirectory()
        let daemon = makeDaemon(dir: dir)
        #expect(daemon.resolveWiki(selector: "nonexistent") == nil)
    }

    @Test func resolveWikiULIDTakesPrecedenceOverDisplayName() throws {
        // If a wiki's displayName happens to match another wiki's ULID,
        // the ULID lookup should win (mirrors WikiResolver behavior).
        let dir = tempDirectory()
        let daemon = makeDaemon(dir: dir)
        let createData = try #require(daemon.testFixtureCreateWiki(name: "Alpha"))
        let alpha = try JSONDecoder().decode(WikiDescriptor.self, from: createData)
        _ = daemon.testFixtureCreateWiki(name: "Beta")
        // Resolve by Alpha's ULID — should get Alpha, not Beta
        let resolveData = try #require(daemon.resolveWiki(selector: alpha.id.rawValue))
        let resolved = try JSONDecoder().decode(WikiDescriptor.self, from: resolveData)
        #expect(resolved.id == alpha.id)
    }

    // MARK: - Registry: deleteWiki

    @Test func deleteWikiRemovesFromRegistry() throws {
        let dir = tempDirectory()
        let daemon = makeDaemon(dir: dir)
        let data = try #require(daemon.testFixtureCreateWiki(name: "Delete Me"))
        let descriptor = try JSONDecoder().decode(WikiDescriptor.self, from: data)

        let success = daemon.testFixtureDeleteWiki(id: descriptor.id)
        #expect(success)

        let registry = WikiRegistry.load(from: dir)
        #expect(registry.wikis.isEmpty)
    }

    @Test func deleteWikiRemovesDBFiles() throws {
        let dir = tempDirectory()
        let daemon = makeDaemon(dir: dir)
        let data = try #require(daemon.testFixtureCreateWiki(name: "Delete Me"))
        let descriptor = try JSONDecoder().decode(WikiDescriptor.self, from: data)
        let dbURL = dir.appendingPathComponent("\(descriptor.id.rawValue).sqlite")
        #expect(FileManager.default.fileExists(atPath: dbURL.path))

        _ = daemon.testFixtureDeleteWiki(id: descriptor.id)
        #expect(!FileManager.default.fileExists(atPath: dbURL.path))
        #expect(!FileManager.default.fileExists(atPath: dbURL.path + "-wal"))
        #expect(!FileManager.default.fileExists(atPath: dbURL.path + "-shm"))
    }

    @Test func productionDeleteSaveFailureRestoresInMemoryDescriptorAndArtifacts() async throws {
        struct ExpectedFailure: Error {}
        let dir = tempDirectory()
        let saves = LockedSaveCounter()
        let persistence = DaemonRegistryPersistence { registry, directory in
            if saves.incrementAndGet() == 1 {
                try registry.save(to: directory)
            } else {
                throw ExpectedFailure()
            }
        }
        let daemon = try await WikiDaemon.profileBackedForTesting(
            containerDirectory: dir,
            registryPersistence: persistence)
        let data = try #require(await daemon.createWiki(name: "Retained"))
        let descriptor = try JSONDecoder().decode(WikiDescriptor.self, from: data)
        let dbURL = dir.appendingPathComponent("\(descriptor.id.rawValue).sqlite")

        #expect(!(await daemon.deleteWiki(id: descriptor.id)))
        let resolvedData = try #require(daemon.resolveWiki(selector: descriptor.id.rawValue))
        #expect(try JSONDecoder().decode(WikiDescriptor.self, from: resolvedData).id == descriptor.id)
        #expect(FileManager.default.fileExists(atPath: dbURL.path))
        await daemon.shutdown()
    }

    // MARK: - Registry: renameWiki

    @Test func renameWikiChangesDisplayNameOnly() throws {
        let dir = tempDirectory()
        let daemon = makeDaemon(dir: dir)
        let data = try #require(daemon.testFixtureCreateWiki(name: "Old Name"))
        let descriptor = try JSONDecoder().decode(WikiDescriptor.self, from: data)

        let success = daemon.renameWiki(id: descriptor.id, name: "New Name")
        #expect(success)

        let resolveData = try #require(daemon.resolveWiki(selector: descriptor.id.rawValue))
        let resolved = try JSONDecoder().decode(WikiDescriptor.self, from: resolveData)
        #expect(resolved.displayName == "New Name")
        #expect(resolved.id == descriptor.id)  // Identity unchanged
    }

    @Test func renameWikiRejectsEmptyName() throws {
        let dir = tempDirectory()
        let daemon = makeDaemon(dir: dir)
        let data = try #require(daemon.testFixtureCreateWiki(name: "Test"))
        let descriptor = try JSONDecoder().decode(WikiDescriptor.self, from: data)

        let success = daemon.renameWiki(id: descriptor.id, name: "   ")
        #expect(!success)
    }

    @Test func renameWikiReturnsFalseForUnknownID() {
        let dir = tempDirectory()
        let daemon = makeDaemon(dir: dir)
        let success = daemon.renameWiki(id: WikiID(rawValue: "nonexistent"), name: "Whatever")
        #expect(!success)
    }

    // MARK: - Store lifecycle: openStore

    @Test func openStoreReturnsTrueForExistingWiki() async throws {
        let dir = tempDirectory()
        let daemon = makeDaemon(dir: dir)
        let data = try #require(daemon.testFixtureCreateWiki(name: "Open Me"))
        let descriptor = try JSONDecoder().decode(WikiDescriptor.self, from: data)

        let success = await daemon.openStore(wikiID: descriptor.id)
        #expect(success)
    }

    @Test func openStoreReturnsFalseForUnknownWiki() async {
        let dir = tempDirectory()
        let daemon = makeDaemon(dir: dir)
        let success = await daemon.openStore(wikiID: WikiID(rawValue: "nonexistent"))
        #expect(!success)
    }

    @Test func openStoreIsIdempotent() async throws {
        let dir = tempDirectory()
        let daemon = makeDaemon(dir: dir)
        let data = try #require(daemon.testFixtureCreateWiki(name: "Test"))
        let descriptor = try JSONDecoder().decode(WikiDescriptor.self, from: data)

        #expect(await daemon.openStore(wikiID: descriptor.id))
        #expect(await daemon.openStore(wikiID: descriptor.id))
    }

    // MARK: - Store lifecycle: closeStore

    @Test func closeStoreDoesNotCrash() async throws {
        let dir = tempDirectory()
        let daemon = makeDaemon(dir: dir)
        let data = try #require(daemon.testFixtureCreateWiki(name: "Close Me"))
        let descriptor = try JSONDecoder().decode(WikiDescriptor.self, from: data)

        _ = await daemon.openStore(wikiID: descriptor.id)
        await daemon.closeStore(wikiID: descriptor.id)

        #expect(await daemon.openStore(wikiID: descriptor.id))
    }

    // MARK: - Store lifecycle: changeToken

    @Test func changeTokenReturnsNonEmptyForOpenStore() async throws {
        let dir = tempDirectory()
        let daemon = makeDaemon(dir: dir)
        let data = try #require(daemon.testFixtureCreateWiki(name: "Token Test"))
        let descriptor = try JSONDecoder().decode(WikiDescriptor.self, from: data)

        _ = await daemon.openStore(wikiID: descriptor.id)
        let token = await daemon.changeToken(wikiID: descriptor.id)
        #expect(!token.isEmpty)
    }

    @Test func changeTokenReturnsEmptyForUnknownWiki() async {
        let dir = tempDirectory()
        let daemon = makeDaemon(dir: dir)
        let token = await daemon.changeToken(wikiID: WikiID(rawValue: "nonexistent"))
        #expect(token.isEmpty)
    }

    /// When the store's `changeToken()` (or its transient open) throws, the
    /// daemon must NOT swallow the error as `""` ("no changes" → stale File
    /// Provider projection, #487). It must log and return a sentinel the caller
    /// can distinguish from a genuine token — and that never matches a cached
    /// anchor, so the enumerator re-syncs.
    @Test func changeTokenReturnsSentinelOnStoreError() async throws {
        let dir = tempDirectory()
        let daemon = makeDaemon(dir: dir)
        let data = try #require(daemon.testFixtureCreateWiki(name: "Corrupt Test"))
        let descriptor = try JSONDecoder().decode(WikiDescriptor.self, from: data)

        // Force the transient-open path (store not held in `openStores`)
        await daemon.closeStore(wikiID: descriptor.id)

        // Corrupt the DB so StoreBackend.current.makeStore(databaseURL:) throws (SQLITE_NOTADB)
        let dbURL = dir.appendingPathComponent("\(descriptor.id.rawValue).sqlite", isDirectory: false)
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: dbURL.path + suffix)
        }
        try Data("not a sqlite database".utf8).write(to: dbURL)

        let token = await daemon.changeToken(wikiID: descriptor.id)
        #expect(token == WikiDaemon.errorTokenSentinel)
        // Sentinel is distinguishable from both a genuine token (colon-joined
        // integers) and from `""` (unknown wiki).
        #expect(!token.isEmpty)
        #expect(!token.contains(":"))
    }

    // MARK: - Multiple wikis

    @Test func multipleWikisAreIndependent() async throws {
        let dir = tempDirectory()
        let daemon = makeDaemon(dir: dir)
        let aData = try #require(daemon.testFixtureCreateWiki(name: "Wiki A"))
        let bData = try #require(daemon.testFixtureCreateWiki(name: "Wiki B"))
        let a = try JSONDecoder().decode(WikiDescriptor.self, from: aData)
        let b = try JSONDecoder().decode(WikiDescriptor.self, from: bData)

        #expect(a.id != b.id)
        #expect(await daemon.openStore(wikiID: a.id))
        #expect(await daemon.openStore(wikiID: b.id))

        let tokenA = await daemon.changeToken(wikiID: a.id)
        let tokenB = await daemon.changeToken(wikiID: b.id)
        #expect(!tokenA.isEmpty)
        #expect(!tokenB.isEmpty)

        _ = daemon.testFixtureDeleteWiki(id: a.id)
        #expect(await daemon.openStore(wikiID: b.id))
    }
}

private final class LockedSaveCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func incrementAndGet() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}
#endif // os(macOS)
