#if os(macOS)
import Foundation
import Synchronization
#if canImport(CSQLite)
import CSQLite
#else
import SQLite3
#endif
import Testing
import WikiDaemonContract
@testable import WikiFSCore
@testable import WikiCtlCore
@testable import WikiFSEngine
@testable import wikid

/// Tests for the daemon workload host scaffold (Phase 0):
///
/// 1. The daemon can construct a `QueueEngine` over a temp `queue.sqlite`.
/// 2. `queueSnapshotData()` returns valid JSON that decodes to `QueueSnapshot`.
/// 3. The full XPC round-trip works: app connects → calls `queueSnapshot` →
///    daemon serves → app decodes.
/// 4. `DaemonWorkloadClient` wraps the XPC call and decodes correctly.
///
/// See `plans/daemon-workloads.md` Phase 0 + correction C5.
struct WikiDaemonWorkloadHostTests {

    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wikid-workload-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makePreparedDaemon(
        directory: URL,
        wikiID: WikiID
    ) async throws -> WikiDaemon {
        var registry = WikiRegistry()
        registry.add(WikiDescriptor(
            id: wikiID,
            displayName: wikiID.rawValue,
            createdAt: Date(timeIntervalSince1970: 1),
            lastUsedAt: Date(timeIntervalSince1970: 1)))
        try registry.save(to: directory)
        let daemon = WikiDaemon(containerDirectory: directory)
        try await daemon.prepareWiki(wikiID)
        return daemon
    }

    private func decodeQueuePayload<Payload: Codable & Sendable>(
        _ type: Payload.Type,
        from data: Data
    ) throws -> Payload {
        let envelope = try QueueRPCWire.decode(type, from: data)
        return try envelope.requirePayload()
    }

    // MARK: - Daemon restart epoch identity

    /// Regression (the menu-bar flicker): the queue host's initial ownership
    /// epoch was the constant 1 on every daemon boot. An app left in
    /// `daemonOwnershipUnresolved(expectedEpoch: 1)` by a daemon restart asked
    /// the restarted daemon for its status, got epoch 1 again, and retried
    /// admission forever at hot-loop speed — the transport state machine
    /// cycled `disconnected → reconnecting → disconnected` tens of times a
    /// second and the menu-bar icon flickered on and off. A restarted daemon
    /// must present an epoch no prior instance served, so the app's
    /// `status.epoch != expectedEpoch` resolution guard can actually pass.
    @Test func restartedDaemonPresentsANewQueueOwnershipEpoch() async throws {
        let first = WikiDaemon(containerDirectory: makeTempDir())
        let second = WikiDaemon(containerDirectory: makeTempDir())

        let firstStatus = await first.daemonQueueHost.status()
        let secondStatus = await second.daemonQueueHost.status()

        #expect(firstStatus.hostState == .serving)
        #expect(secondStatus.hostState == .serving)
        #expect(
            firstStatus.epoch != secondStatus.epoch,
            "a restarted daemon must present a queue ownership epoch the surviving app has never seen")
    }

    // MARK: - Workload host scaffold

    @Test func daemonCanConstructQueueEngine() async throws {
        let dir = makeTempDir()
        let daemon = WikiDaemon(containerDirectory: dir)

        #expect(daemon.canHostWorkloads)

        // The first admitted operation constructs the engine.
        let first = try await daemon.daemonQueueHost.perform { engine in
            await engine.snapshot()
        }
        #expect(first.hostState == .serving)

        // A second admission uses the same live resources.
        let queueDB = dir.appendingPathComponent("queue.sqlite")
        #expect(FileManager.default.fileExists(atPath: queueDB.path))
        let second = try await daemon.daemonQueueHost.perform { engine in
            await engine.snapshot()
        }
        #expect(second.epoch == first.epoch)
        #expect(FileManager.default.fileExists(atPath: queueDB.path))
    }

    @Test func admittedSnapshotStartsEmpty() async throws {
        let dir = makeTempDir()
        let daemon = WikiDaemon(containerDirectory: dir)

        let result = try await daemon.daemonQueueHost.perform { engine in
            await engine.snapshot()
        }
        #expect(result.value.activeItems.isEmpty)
        #expect(result.value.recentItems.isEmpty)
    }

    @Test func queueSnapshotDataDecodesLegacyTranscriptionRowsAsExtraction() async throws {
        let dir = makeTempDir()
        let queueURL = dir.appendingPathComponent("queue.sqlite")
        let store = try QueueStore(databaseURL: queueURL)
        let item = try store.enqueue(
            QueueItemRequest(
                queue: .extraction,
                wikiID: WikiID(rawValue: "legacy-wiki"),
                payload: QueueItemPayload(sourceIDs: [SourceID(rawValue: "legacy-src")])
            )
        )
        store.close()

        var db: OpaquePointer?
        #expect(sqlite3_open(queueURL.path, &db) == SQLITE_OK)
        let updateSQL = "UPDATE queue_items SET queue = 'transcription' WHERE id = '\(item.id.rawValue)';"
        #expect(sqlite3_exec(db, updateSQL, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let daemon = WikiDaemon(containerDirectory: dir)
        let result = try await daemon.daemonQueueHost.perform { engine in
            await engine.snapshot()
        }

        let restored = result.value.activeItems.first { $0.id == item.id }
        #expect(restored != nil)
        #expect(restored?.queue == .extraction)
    }

    @Test func admittedSnapshotsAreConsistent() async throws {
        let dir = makeTempDir()
        let daemon = WikiDaemon(containerDirectory: dir)

        let first = try await daemon.daemonQueueHost.perform { engine in
            await engine.snapshot()
        }
        let second = try await daemon.daemonQueueHost.perform { engine in
            await engine.snapshot()
        }

        #expect(first.value.activeItems.count == second.value.activeItems.count)
        #expect(first.epoch == second.epoch)
    }

    /// Regression: the app creates wikis out-of-process (`WikiRegistryClient`
    /// writes `wikis.json` + the `<ulid>.sqlite` directly), while the daemon
    /// loads its registry once at init. A wiki created after the daemon started
    /// must still be enqueueable — the live bug: user creates a wiki, customizes
    /// its strategy, imports a source, presses Ingest, and the enqueue RPC fails
    /// with `DaemonStoreResolutionError.unavailable` (surfaced in Console.app
    /// only as a useless `QueueRPCError error 1`), so nothing happens.
    ///
    /// Mirrors the exact `enqueueItem` seam (`Sources/wikid/main.swift`):
    /// `prepareWiki` first, then the engine enqueue.
    @Test func enqueueSucceedsForWikiRegisteredAfterDaemonStart() async throws {
        let dir = makeTempDir()
        // Daemon starts first — its in-memory registry snapshot predates the wiki.
        let daemon = WikiDaemon(containerDirectory: dir)

        // Then the app-side flow: registry row + database appear on disk.
        let wikiID = WikiID(rawValue: "late-created-wiki")
        var registry = WikiRegistry()
        registry.add(WikiDescriptor(
            id: wikiID,
            displayName: "Late Created Wiki",
            createdAt: Date(timeIntervalSince1970: 1),
            lastUsedAt: Date(timeIntervalSince1970: 1)))
        try registry.save(to: dir)
        _ = try GRDBWikiStore(
            databaseURL: dir.appendingPathComponent("\(wikiID.rawValue).sqlite", isDirectory: false))

        // The enqueue the Ingest button performs. Must not throw.
        try await daemon.prepareWiki(wikiID)
        let result = try await daemon.daemonQueueHost.perform { engine in
            try await engine.enqueue(
                QueueItemRequest(
                    queue: .ingestion,
                    wikiID: wikiID,
                    payload: QueueItemPayload(sourceIDs: [SourceID(rawValue: "src1")])))
        }
        #expect(!result.value.rawValue.isEmpty)

        // The item is durably queued for the late-created wiki.
        let snapshot = try await daemon.daemonQueueHost.perform { engine in
            await engine.snapshot()
        }
        #expect(snapshot.value.activeItems.contains { $0.wikiID == wikiID })
    }

    /// Registry coherence — rename: an app-side rename (the app rewrites
    /// `wikis.json` out-of-process) must surface in the daemon's read views
    /// (`listWikis`, `resolveWiki`) without a daemon restart.
    @Test func listAndResolveReflectAppSideRenameAfterDaemonStart() async throws {
        let dir = makeTempDir()
        let wikiID = WikiID(rawValue: "rename-wiki")
        let daemon = try await makePreparedDaemon(directory: dir, wikiID: wikiID)

        // Pre-rename sanity: the daemon serves the original name.
        let before = try JSONDecoder().decode([WikiDescriptor].self, from: daemon.listWikis())
        #expect(before.contains { $0.id == wikiID && $0.displayName == wikiID.rawValue })

        // App-side rename: load-modify-save wikis.json, identity untouched.
        var registry = WikiRegistry.load(from: dir)
        registry.rename(id: wikiID, to: "Renamed By App")
        try registry.save(to: dir)

        let after = try JSONDecoder().decode([WikiDescriptor].self, from: daemon.listWikis())
        #expect(after.contains { $0.id == wikiID && $0.displayName == "Renamed By App" })

        // Display-name selectors resolve to the fresh name too.
        let resolvedData = try #require(daemon.resolveWiki(selector: "Renamed By App"))
        let resolved = try JSONDecoder().decode(WikiDescriptor.self, from: resolvedData)
        #expect(resolved.id == wikiID)
    }

    /// Registry coherence — delete: after the app deletes a wiki whose
    /// services the daemon already cached, the wiki must be evicted (cannot
    /// enqueue, cannot reopen) and its database must NOT be recreated by the
    /// failed operations.
    @Test func deletedWikiIsEvictedCannotReopenAndDoesNotRecreateDatabase() async throws {
        let dir = makeTempDir()
        let wikiID = WikiID(rawValue: "deleted-wiki")
        let daemon = try await makePreparedDaemon(directory: dir, wikiID: wikiID)
        let databaseURL = dir.appendingPathComponent("\(wikiID.rawValue).sqlite", isDirectory: false)
        #expect(FileManager.default.fileExists(atPath: databaseURL.path))

        // App-side delete: registry row removed + DB files removed.
        var registry = WikiRegistry.load(from: dir)
        registry.remove(id: wikiID)
        try registry.save(to: dir)
        let fileManager = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            let path = databaseURL.path + suffix
            guard fileManager.fileExists(atPath: path) else { continue }
            try fileManager.removeItem(atPath: path)
        }

        // The enqueue gateway (prepareWiki) refuses and evicts.
        await #expect(throws: DaemonStoreResolutionError.self) {
            try await daemon.prepareWiki(wikiID)
        }
        #expect(await daemon.openStore(wikiID: wikiID) == false)
        // Repeated attempts keep failing without recreating the database.
        #expect(await daemon.openStore(wikiID: wikiID) == false)
        await #expect(throws: DaemonStoreResolutionError.self) {
            try await daemon.prepareWiki(wikiID)
        }
        #expect(!FileManager.default.fileExists(atPath: databaseURL.path))
    }

    /// Registry coherence — deletion masked by read-view adoption: a wiki the
    /// daemon already serves gets deleted app-side, then `listWikis` /
    /// `resolveWiki` adopt the on-disk registry and drop the deleted
    /// descriptor WITHOUT eviction. The subsequent prepare/open/changeToken
    /// boundaries must still detect the deletion (via the daemon's held
    /// lifecycle state, not just the memory registry), evict for real —
    /// prepared services, open store, chat host, child profile — and leave no
    /// recreated database behind.
    @Test func readViewAdoptionDoesNotMaskDeletionAndTearsDownHeldServices() async throws {
        let dir = makeTempDir()
        let daemon = try await WikiDaemon.profileBackedForTesting(containerDirectory: dir)
        let created = try #require(await daemon.createWiki(name: "Adopted Delete Wiki"))
        let wiki = try JSONDecoder().decode(WikiDescriptor.self, from: created)
        let databaseURL = dir.appendingPathComponent("\(wiki.id.rawValue).sqlite", isDirectory: false)

        // Daemon holds services + an open store + a chat host for the wiki.
        try await daemon.prepareWiki(wiki.id)
        let chatHost = try await daemon.ensureChatHost(wikiID: wiki.id)
        _ = try daemon.resolvePreparedStore(wikiID: wiki.id)  // cache present pre-eviction

        // App-side delete: registry row + DB files.
        var registry = WikiRegistry.load(from: dir)
        registry.remove(id: wiki.id)
        try registry.save(to: dir)
        let fileManager = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            let path = databaseURL.path + suffix
            guard fileManager.fileExists(atPath: path) else { continue }
            try fileManager.removeItem(atPath: path)
        }

        // THE BUG TRIGGER: the read views adopt the on-disk registry, wiping
        // the deleted descriptor from the daemon's in-memory registry
        // without any eviction.
        _ = daemon.listWikis()
        _ = daemon.resolveWiki(selector: wiki.id.rawValue)

        // The async boundaries must refuse AND evict.
        await #expect(throws: DaemonStoreResolutionError.self) {
            try await daemon.prepareWiki(wiki.id)
        }
        #expect(await daemon.openStore(wikiID: wiki.id) == false)
        #expect(await daemon.changeToken(wikiID: wiki.id) == "")

        // ACTUAL teardown, not just refusal:
        // - the open-store cache is gone (internal resolution seam throws)
        #expect(throws: DaemonStoreResolutionError.self) {
            _ = try daemon.resolvePreparedStore(wikiID: wiki.id)
        }
        // - the previously handed-out chat host was shut down
        #expect(await chatHost.liveControllerCountForTesting() == 0)
        // - no chat host can be recreated for the deleted wiki
        await #expect(throws: (any Error).self) {
            _ = try await daemon.ensureChatHost(wikiID: wiki.id)
        }
        // - no database file was recreated by the refused operations
        #expect(!fileManager.fileExists(atPath: databaseURL.path))
    }

    /// Registry coherence — deletion DURING the profile boot (the prepare
    /// race): the coherence gate passes, the wiki is deleted on disk while
    /// `profileOwner.wiki` boots, and the admission re-check must reject the
    /// boot AND clean it up immediately — booted profile, recreated database —
    /// not leave them for a hypothetical next operation. Deterministic via
    /// the narrow `testPreAdmissionHook` seam (nil in production).
    @Test func midBootDeletionRejectsAdmissionAndCleansUpImmediately() async throws {
        let dir = makeTempDir()
        let daemon = try await WikiDaemon.profileBackedForTesting(containerDirectory: dir)
        let created = try #require(await daemon.createWiki(name: "Race Wiki"))
        let wiki = try JSONDecoder().decode(WikiDescriptor.self, from: created)
        let databaseURL = dir.appendingPathComponent("\(wiki.id.rawValue).sqlite", isDirectory: false)

        // Drop the daemon's held services WITHOUT touching the registry row
        // or files, so the next prepare actually boots a profile.
        await daemon.removeWikiProfile(wiki.id)
        #expect(FileManager.default.fileExists(atPath: databaseURL.path))

        // The app deletes the registry row exactly between boot completion
        // and admission publish (the app deletes the row first, files after).
        daemon.testPreAdmissionHook = { deletedWikiID in
            var registry = WikiRegistry.load(from: dir)
            registry.remove(id: deletedWikiID)
            do {
                try registry.save(to: dir)
            } catch {
                Issue.record("test hook could not rewrite the registry: \(error)")
            }
        }
        defer { daemon.testPreAdmissionHook = nil }

        // Prepare must reject the boot…
        await #expect(throws: DaemonStoreResolutionError.self) {
            try await daemon.prepareWiki(wiki.id)
        }
        // …and clean up IMMEDIATELY: the recreated database file is gone
        // (nothing else ran between the throw and this check)…
        #expect(!FileManager.default.fileExists(atPath: databaseURL.path))
        // …nothing was admitted…
        #expect(throws: DaemonStoreResolutionError.self) {
            _ = try daemon.resolvePreparedStore(wikiID: wiki.id)
        }
        // …and later boundaries keep refusing without recreating anything.
        #expect(await daemon.openStore(wikiID: wiki.id) == false)
        #expect(!FileManager.default.fileExists(atPath: databaseURL.path))
    }

    /// Registry coherence — a registry file that VANISHES while the daemon
    /// serves wikis is unreadable, not "all wikis deleted": new admissions
    /// fail distinctly, serving wikis keep serving, and no database is
    /// destroyed. (The app's real deletion rewrites the file without the row;
    /// it never removes the file first.)
    @Test func vanishedRegistryFileIsUnreadableNotMassDeletion() async throws {
        let dir = makeTempDir()
        let daemon = try await WikiDaemon.profileBackedForTesting(containerDirectory: dir)
        let created = try #require(await daemon.createWiki(name: "Serving Wiki"))
        let wiki = try JSONDecoder().decode(WikiDescriptor.self, from: created)
        try await daemon.prepareWiki(wiki.id)
        let databaseURL = dir.appendingPathComponent("\(wiki.id.rawValue).sqlite", isDirectory: false)
        #expect(FileManager.default.fileExists(atPath: databaseURL.path))

        // The registry file disappears (failed save, backup tooling — never
        // the app's deletion path).
        try FileManager.default.removeItem(
            at: dir.appendingPathComponent(WikiRegistry.fileName, isDirectory: false))

        // New admissions fail with the DISTINCT unreadable error — not
        // `unavailable`, and not a silent empty-registry adoption.
        do {
            try await daemon.prepareWiki(WikiID(rawValue: "some-other-wiki"))
            Issue.record("prepareWiki unexpectedly succeeded with a vanished registry file")
        } catch let error as DaemonStoreResolutionError {
            switch error {
            case .registryUnreadable: break
            default: Issue.record("expected registryUnreadable, got \(error)")
            }
        }

        // The serving wiki keeps serving, and its database survives — no
        // mass eviction, no artifact destruction.
        #expect(await daemon.openStore(wikiID: wiki.id) == true)
        #expect(FileManager.default.fileExists(atPath: databaseURL.path))

        // Read views serve the in-memory view rather than an empty list.
        let stale = try JSONDecoder().decode([WikiDescriptor].self, from: daemon.listWikis())
        #expect(stale.contains { $0.id == wiki.id })
    }

    /// Registry coherence — deletion AFTER service publish, BEFORE chat-host
    /// install: the install fence (admission epoch + disk recheck) must
    /// reject the newly constructed host, shut it down, and run the full
    /// gate-free eviction. Deterministic via the narrow `testPreInstallHook`
    /// seam (nil in production).
    @Test func deletionAfterPublishBeforeInstallRejectsAndTearsDownHost() async throws {
        let dir = makeTempDir()
        let daemon = try await WikiDaemon.profileBackedForTesting(containerDirectory: dir)
        let created = try #require(await daemon.createWiki(name: "Install Fence Wiki"))
        let wiki = try JSONDecoder().decode(WikiDescriptor.self, from: created)
        let databaseURL = dir.appendingPathComponent("\(wiki.id.rawValue).sqlite", isDirectory: false)

        // The app deletes the registry row exactly between service publish
        // and host install (row first, files after — files still exist here,
        // which is what makes this the sharpest form of the race).
        daemon.testPreInstallHook = { deletedWikiID in
            var registry = WikiRegistry.load(from: dir)
            registry.remove(id: deletedWikiID)
            do {
                try registry.save(to: dir)
            } catch {
                Issue.record("test hook could not rewrite the registry: \(error)")
            }
        }
        defer { daemon.testPreInstallHook = nil }

        // Host creation must reject…
        await #expect(throws: DaemonStoreResolutionError.self) {
            _ = try await daemon.ensureChatHost(wikiID: wiki.id)
        }
        // …and tear down: nothing admitted, nothing cached…
        #expect(throws: DaemonStoreResolutionError.self) {
            _ = try daemon.resolvePreparedStore(wikiID: wiki.id)
        }
        // …the database file is gone (eviction cleaned the app's leftover
        // files too — deletion semantics, not just refusal)…
        #expect(!FileManager.default.fileExists(atPath: databaseURL.path))
        // …and repeated host creation keeps refusing without recreating.
        await #expect(throws: DaemonStoreResolutionError.self) {
            _ = try await daemon.ensureChatHost(wikiID: wiki.id)
        }
        #expect(!FileManager.default.fileExists(atPath: databaseURL.path))
    }

    /// Registry coherence — a CACHED chat host for a wiki deleted on disk
    /// must be rejected directly by the next `ensureChatHost` (no prior
    /// prepare/open call) and evicted: the coherence gate runs before the
    /// cache return, so the deleted wiki cannot keep chat operations alive.
    @Test func cachedEnsureChatHostRejectsDirectlyAfterDiskDeletion() async throws {
        let dir = makeTempDir()
        let daemon = try await WikiDaemon.profileBackedForTesting(containerDirectory: dir)
        let created = try #require(await daemon.createWiki(name: "Cached Host Wiki"))
        let wiki = try JSONDecoder().decode(WikiDescriptor.self, from: created)
        let databaseURL = dir.appendingPathComponent("\(wiki.id.rawValue).sqlite", isDirectory: false)

        // Host cached and held by the test.
        let chatHost = try await daemon.ensureChatHost(wikiID: wiki.id)

        // App-side delete: registry row + files.
        var registry = WikiRegistry.load(from: dir)
        registry.remove(id: wiki.id)
        try registry.save(to: dir)
        let fileManager = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            let path = databaseURL.path + suffix
            guard fileManager.fileExists(atPath: path) else { continue }
            try fileManager.removeItem(atPath: path)
        }

        // The very next ensureChatHost — with NO intervening prepare/open —
        // must reject directly and evict the cached host.
        await #expect(throws: DaemonStoreResolutionError.self) {
            _ = try await daemon.ensureChatHost(wikiID: wiki.id)
        }
        #expect(await chatHost.liveControllerCountForTesting() == 0)
        #expect(throws: DaemonStoreResolutionError.self) {
            _ = try daemon.resolvePreparedStore(wikiID: wiki.id)
        }
        #expect(!fileManager.fileExists(atPath: databaseURL.path))
    }

    /// Registry coherence — unreadable: a corrupt `wikis.json` fails DISTINCTLY
    /// from a valid empty registry, keeps the in-memory view and live services,
    /// and recovers once the file is readable again.
    @Test func unreadableRegistryFailsDistinctlyAndPreservesServingWikis() async throws {
        let dir = makeTempDir()
        let wikiID = WikiID(rawValue: "serving-wiki")
        let daemon = try await makePreparedDaemon(directory: dir, wikiID: wikiID)
        try await daemon.prepareWiki(wikiID)  // daemon now holds services

        let registryURL = dir.appendingPathComponent(WikiRegistry.fileName, isDirectory: false)
        try Data("not a registry".utf8).write(to: registryURL)

        // An already-SERVING wiki keeps serving through corruption — the
        // daemon's admitted state is trusted evidence the wiki exists, and a
        // corrupt file must not tear down live wikis.
        try await daemon.prepareWiki(wikiID)
        #expect(await daemon.openStore(wikiID: wikiID) == true)

        // Read views serve the stale in-memory view rather than an empty list.
        let stale = try JSONDecoder().decode([WikiDescriptor].self, from: daemon.listWikis())
        #expect(stale.contains { $0.id == wikiID })

        // Contrast: an UNKNOWN wiki with an unreadable registry is still the
        // unreadable error — corruption never masquerades as "no such wiki".
        do {
            try await daemon.prepareWiki(WikiID(rawValue: "other-wiki"))
            Issue.record("prepareWiki unexpectedly succeeded with a corrupt registry")
        } catch let error as DaemonStoreResolutionError {
            switch error {
            case .registryUnreadable: break
            default: Issue.record("expected registryUnreadable, got \(error)")
            }
        }

        // Repair the file: normal service resumes.
        var registry = WikiRegistry()
        registry.add(WikiDescriptor(
            id: wikiID,
            displayName: wikiID.rawValue,
            createdAt: Date(timeIntervalSince1970: 1),
            lastUsedAt: Date(timeIntervalSince1970: 1)))
        try registry.save(to: dir)
        try await daemon.prepareWiki(wikiID)
    }

    @Test func ownershipStatusDoesNotConstructQueueResources() async throws {
        let directory = makeTempDir()
        let daemon = WikiDaemon(containerDirectory: directory)
        let status = await daemon.queueHostStatus()

        #expect(status.hostState == .serving)
        #expect(!FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("queue.sqlite").path))
    }

    // MARK: - DaemonWorkloadClient wrapper

    @Test func daemonWorkloadClientSnapshotShapeStartsEmpty() async throws {
        let dir = makeTempDir()
        let daemon = WikiDaemon(containerDirectory: dir)

        let result = try await daemon.daemonQueueHost.perform { engine in
            await engine.snapshot()
        }

        #expect(result.value.activeItems.isEmpty)
        #expect(result.value.recentItems.isEmpty)
        #expect(result.hostState == .serving)
    }

    // MARK: - RC2: daemon-persistence integration (gRPC enqueue path)

    /// AC.1: extraction survives client disconnect. Enqueue over the
    /// daemon's admission boundary, then assert the engine still holds the
    /// item (the gRPC enqueue path drives the same admission).
    @Test func testExtractionSurvivesClientDisconnect() async throws {
        let dir = makeTempDir()
        let wikiID = WikiID(rawValue: "test-wiki")
        let daemon = try await makePreparedDaemon(directory: dir, wikiID: wikiID)

        let request = QueueItemRequest(
            queue: .extraction, wikiID: wikiID,
            payload: QueueItemPayload(sourceIDs: [SourceID(rawValue: "src1")]))

        let itemID = try await daemon.daemonQueueHost.perform { engine in
            try await engine.enqueue(request)
        }
        #expect(!itemID.value.rawValue.isEmpty)

        // The daemon host still has the item after any client disconnect.
        let admitted = try await daemon.daemonQueueHost.perform { engine in
            await engine.snapshot()
        }
        let itemExists = admitted.value.activeItems.contains { $0.id.rawValue == itemID.value.rawValue }
        #expect(itemExists)
    }

    /// RC4: waitForCompletion round-trip — the typed wait resolves a
    /// cancelled item as a queue-domain failure, not a transport failure.
    @Test func testWaitForCompletionForCancelledItem() async throws {
        let dir = makeTempDir()
        let wikiID = WikiID(rawValue: "wait-wiki")
        let daemon = try await makePreparedDaemon(directory: dir, wikiID: wikiID)

        // Enqueue an item through the daemon admission boundary.
        let request = QueueItemRequest(
            queue: .extraction, wikiID: wikiID,
            payload: QueueItemPayload(sourceIDs: [SourceID(rawValue: "src1")]))
        let itemID = try await daemon.daemonQueueHost.perform { engine in
            try await engine.enqueue(request)
        }

        // Cancel the item through the same boundary so the wait resolves
        // immediately.
        _ = try await daemon.daemonQueueHost.perform { engine in
            await engine.cancelItem(itemID.value)
        }

        // A cancelled item is a queue-domain failure, not a transport
        // failure: the wait returns the failure payload without throwing
        // (the app-side completion wait rides the gRPC event stream with
        // these same semantics — see XPCQueueEngineProxy).
        let completion = try await daemon.daemonQueueHost.perform { engine in
            await engine.waitForCompletion(of: itemID.value)
        }
        if case .failure(let error) = completion.value {
            #expect(error.localizedDescription.isEmpty == false)
        } else {
            Issue.record("expected a queue-domain failure for the cancelled item")
        }
    }
}

@Suite(.serialized, .timeLimit(.minutes(1)))
struct DaemonQueueHostTests {
    @Test func concurrentAdmissionsShareOneResourceBuild() async throws {
        let directory = makeHostTempDirectory()
        let buildStarted = HostTestSignal()
        let releaseBuild = HostTestSignal()
        let buildCount = HostTestCounter()
        let admissions = HostTestCountGate(target: 2)
        let host = DaemonQueueHost(onAdmission: {
            admissions.record()
        }) {
            buildCount.increment()
            buildStarted.signal()
            await releaseBuild.wait()
            return try await makeIdleHostResources(
                databaseURL: directory.appendingPathComponent("queue.sqlite"))
        }

        let first = Task { try await host.perform { _ in 1 } }
        await buildStarted.wait()
        let second = Task { try await host.perform { _ in 2 } }
        await admissions.wait()

        #expect(buildCount.value == 1)
        releaseBuild.signal()
        let firstResult = try await first.value
        let secondResult = try await second.value
        #expect(Set([firstResult.value, secondResult.value]) == [1, 2])
        #expect(firstResult.epoch == secondResult.epoch)

        let success = try await host.relinquish(expectedEpoch: firstResult.epoch)
        #expect(success.isComplete)
    }

    @Test func relinquishmentDrainsAdmissionsAndPermanentlyRejectsNewWork() async throws {
        let directory = makeHostTempDirectory()
        let operationStarted = HostTestSignal()
        let releaseOperation = HostTestSignal()
        let relinquishing = HostTestSignal()
        let relinquishmentFinished = HostTestSignal()
        let buildCount = HostTestCounter()
        let order = HostTestOrder()
        let epoch = QueueOwnershipEpoch(rawValue: 41)
        let host = DaemonQueueHost(
            initialEpoch: epoch,
            onStateChange: { state in
                if state == .relinquishing { relinquishing.signal() }
            }
        ) {
            buildCount.increment()
            return try await makeIdleHostResources(
                databaseURL: directory.appendingPathComponent("queue.sqlite"))
        }

        let operation = Task {
            try await host.perform { _ in
                operationStarted.signal()
                await releaseOperation.wait()
                order.append("operation")
                return 7
            }
        }
        await operationStarted.wait()

        let relinquishment = Task {
            let result = try await host.relinquish(expectedEpoch: epoch)
            order.append("relinquishment")
            relinquishmentFinished.signal()
            return result
        }
        await relinquishing.wait()
        #expect(!relinquishmentFinished.isSignaled)

        try await expectOwnershipError(
            { try await host.perform { _ in () } },
            epoch: epoch,
            state: .relinquishing)
        try await expectRelinquishmentError(
            { try await host.relinquish(
                expectedEpoch: QueueOwnershipEpoch(rawValue: 40)) },
            epoch: epoch,
            state: .relinquishing)

        releaseOperation.signal()
        #expect(try await operation.value.value == 7)
        let success = try await relinquishment.value
        #expect(success.isComplete)
        #expect(order.values == ["operation", "relinquishment"])

        try await expectOwnershipError(
            { try await host.perform { _ in () } },
            epoch: epoch,
            state: .relinquished)
        #expect(buildCount.value == 1)
    }

    @Test func blockedShutdownRetainsResourcesUntilExplicitRetry() async throws {
        let directory = makeHostTempDirectory()
        let control = HostUncooperativeWorkerControl()
        let deadline = HostManualDeadlineSource()
        let buildCount = HostTestCounter()
        let itemID = HostTestValue<QueueItem.ID?>(nil)
        let epoch = QueueOwnershipEpoch(rawValue: 73)
        let host = DaemonQueueHost(initialEpoch: epoch) {
            buildCount.increment()
            let store = try QueueStore(
                databaseURL: directory.appendingPathComponent("queue.sqlite"))
            let factory = HostClosureWorkerFactory(
                providerID: ProviderID(rawValue: "blocked-provider"),
                body: { item in await control.execute(item) })
            let engine = QueueEngine(
                store: store,
                workerFactory: factory,
                shutdownPolicy: QueueEngineShutdownPolicy(
                    workerSettlementDeadline: .seconds(1)),
                deadlineSource: deadline)
            let queuedID = try await engine.enqueue(QueueItemRequest(
                queue: .extraction,
                wikiID: WikiID(rawValue: "blocked-host-wiki"),
                payload: QueueItemPayload(sourceIDs: [SourceID(rawValue: "blocked-source")])) )
            itemID.value = queuedID
            await engine.start()
            await control.awaitStarted()
            let forwardingTask = Task {
                for await _ in engine.events {}
            }
            return DaemonQueueResources(
                engine: engine,
                store: store,
                forwardingTask: forwardingTask)
        }

        _ = try await host.perform { _ in () }
        let expectedItemID = try #require(itemID.value)
        let firstRelinquishment = Task {
            try await host.relinquish(expectedEpoch: epoch)
        }
        await control.awaitCancellationObserved()
        await deadline.awaitWaiting()
        deadline.fire()

        try await expectRelinquishmentError(
            { try await firstRelinquishment.value },
            epoch: epoch,
            state: .shutdownBlocked,
            activeItemIDs: [expectedItemID.rawValue])
        let status = await host.status()
        #expect(status.epoch == epoch)
        #expect(status.hostState == .shutdownBlocked)
        try await expectOwnershipError(
            { try await host.perform { _ in () } },
            epoch: epoch,
            state: .shutdownBlocked,
            activeItemIDs: [expectedItemID.rawValue])
        #expect(buildCount.value == 1)

        control.release()
        await control.awaitFinished()
        let success = try await host.relinquish(expectedEpoch: epoch)
        #expect(success.isComplete)
        #expect(buildCount.value == 1)
    }

    /// Relinquish must never hang behind a hung admitted RPC: the
    /// admission-drain deadline force-finishes the stuck admission (with
    /// deficit accounting so the RPC's late `finishAdmission` cannot trip the
    /// admissions-pair invariant) and relinquishment proceeds.
    @Test func admissionDrainDeadlineForceFinishesAndRelinquishProceeds() async throws {
        let directory = makeHostTempDirectory()
        let hangGate = HostTestSignal()
        let operationStarted = HostTestSignal()
        let manual = HostManualDeadlineSource()
        let epoch = QueueOwnershipEpoch(rawValue: 91)
        let host = DaemonQueueHost(
            initialEpoch: epoch,
            admissionDrainDeadline: .seconds(60),
            deadlineSource: manual) {
            let store = try QueueStore(
                databaseURL: directory.appendingPathComponent("queue.sqlite"))
            let factory = HostClosureWorkerFactory(
                providerID: ProviderID(rawValue: "drain-provider"),
                body: { _ in })
            let engine = QueueEngine(store: store, workerFactory: factory)
            await engine.start()
            let forwardingTask = Task {
                for await _ in engine.events {}
            }
            return DaemonQueueResources(
                engine: engine,
                store: store,
                forwardingTask: forwardingTask)
        }

        // An admitted operation that hangs: relinquish would wait forever on
        // it without the drain deadline.
        let performTask = Task {
            try await host.perform { _ in
                operationStarted.signal()
                await hangGate.wait()
            }
        }
        await operationStarted.wait()

        let relinquishTask = Task {
            try await host.relinquish(expectedEpoch: epoch)
        }
        await manual.awaitWaiting()
        manual.fire()

        let success = try await relinquishTask.value
        #expect(success.isComplete)
        let status = await host.status()
        #expect(status.epoch == epoch)
        #expect(status.hostState == .relinquished)

        // Release the hung RPC: its late finishAdmission consumes the forced
        // drain's deficit (an invariant failure here would abort the run).
        hangGate.signal()
        _ = try await performTask.value

        let lateStatus = await host.status()
        #expect(lateStatus.hostState == .relinquished)
    }

    private func expectOwnershipError<Value: Sendable>(
        _ operation: @Sendable () async throws -> DaemonQueueOperationResult<Value>,
        epoch: QueueOwnershipEpoch,
        state: QueueDaemonHostState,
        activeItemIDs: [String] = []
    ) async throws {
        do {
            _ = try await operation()
            Issue.record("Expected a queue ownership transition error")
        } catch {
            let queueError = try #require(error as? QueueRPCError)
            #expect(queueError.code == .ownershipTransition)
            #expect(queueError.ownership?.epoch == epoch)
            #expect(queueError.ownership?.hostState == state)
            #expect(queueError.ownership?.activeItemIDs == activeItemIDs)
        }
    }

    private func expectRelinquishmentError(
        _ operation: @Sendable () async throws -> QueueRelinquishmentSuccess,
        epoch: QueueOwnershipEpoch,
        state: QueueDaemonHostState,
        activeItemIDs: [String] = []
    ) async throws {
        do {
            _ = try await operation()
            Issue.record("Expected a queue relinquishment error")
        } catch {
            let queueError = try #require(error as? QueueRPCError)
            #expect(queueError.code == .ownershipTransition)
            #expect(queueError.ownership?.epoch == epoch)
            #expect(queueError.ownership?.hostState == state)
            #expect(queueError.ownership?.activeItemIDs == activeItemIDs)
        }
    }
}

// MARK: - Test helpers

private func makeHostTempDirectory() -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("daemon-queue-host-tests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: true)
    return directory
}

private func makeIdleHostResources(databaseURL: URL) async throws -> DaemonQueueResources {
    let store = try QueueStore(databaseURL: databaseURL)
    let engine = QueueEngine(store: store, workerFactory: HostNoopWorkerFactory())
    await engine.start()
    let forwardingTask = Task {
        for await _ in engine.events {}
    }
    return DaemonQueueResources(
        engine: engine,
        store: store,
        forwardingTask: forwardingTask)
}

private final class HostTestSignal: Sendable {
    private struct State: Sendable {
        var isSignaled = false
        var continuation: AsyncStream<Void>.Continuation?
    }

    private let state = Mutex(State())

    var isSignaled: Bool {
        state.withLock { $0.isSignaled }
    }

    func signal() {
        let continuation = state.withLock { state -> AsyncStream<Void>.Continuation? in
            guard !state.isSignaled else { return nil }
            state.isSignaled = true
            let continuation = state.continuation
            state.continuation = nil
            return continuation
        }
        continuation?.yield(())
        continuation?.finish()
    }

    func wait() async {
        let pair = AsyncStream<Void>.makeStream()
        let completeNow = state.withLock { state -> Bool in
            if state.isSignaled { return true }
            state.continuation = pair.continuation
            return false
        }
        if completeNow {
            pair.continuation.finish()
        }
        for await _ in pair.stream { break }
    }
}

private final class HostTestCountGate: Sendable {
    private struct State: Sendable {
        var count = 0
        var continuation: AsyncStream<Void>.Continuation?
    }

    private let target: Int
    private let state = Mutex(State())

    init(target: Int) {
        self.target = target
    }

    func record() {
        let continuation = state.withLock { state -> AsyncStream<Void>.Continuation? in
            state.count += 1
            guard state.count >= target else { return nil }
            let continuation = state.continuation
            state.continuation = nil
            return continuation
        }
        continuation?.yield(())
        continuation?.finish()
    }

    func wait() async {
        let pair = AsyncStream<Void>.makeStream()
        let completeNow = state.withLock { state -> Bool in
            if state.count >= target { return true }
            state.continuation = pair.continuation
            return false
        }
        if completeNow {
            pair.continuation.finish()
        }
        for await _ in pair.stream { break }
    }
}

private final class HostTestCounter: Sendable {
    private let count = Mutex(0)

    var value: Int { count.withLock { $0 } }

    func increment() {
        count.withLock { $0 += 1 }
    }
}

private final class HostTestOrder: Sendable {
    private let storage = Mutex<[String]>([])

    var values: [String] { storage.withLock { $0 } }

    func append(_ value: String) {
        storage.withLock { $0.append(value) }
    }
}

private final class HostTestValue<Value: Sendable>: Sendable {
    private let storage: Mutex<Value>

    init(_ value: Value) {
        storage = Mutex(value)
    }

    var value: Value {
        get { storage.withLock { $0 } }
        set { storage.withLock { $0 = newValue } }
    }
}

private struct HostNoopWorkerFactory: QueueWorkerFactory {
    func providerID(for item: QueueItem) async -> ProviderID? { nil }

    func worker(for item: QueueItem) async throws -> any QueueWorker {
        throw QueueIngestionError.noSources
    }
}

private struct HostClosureWorkerFactory: QueueWorkerFactory {
    let providerIDValue: ProviderID
    let body: @Sendable (QueueItem) async throws -> Void

    init(
        providerID: ProviderID,
        body: @escaping @Sendable (QueueItem) async throws -> Void
    ) {
        self.providerIDValue = providerID
        self.body = body
    }

    func providerID(for item: QueueItem) async -> ProviderID? {
        providerIDValue
    }

    func worker(for item: QueueItem) async throws -> any QueueWorker {
        HostClosureWorker(body: body)
    }
}

private struct HostClosureWorker: QueueWorker {
    let body: @Sendable (QueueItem) async throws -> Void

    func execute(_ item: QueueItem) async throws {
        try await body(item)
    }
}

private final class HostUncooperativeWorkerControl: Sendable {
    private let started = HostTestSignal()
    private let cancellation = HostTestSignal()
    private let releaseGate = HostTestSignal()
    private let finished = HostTestSignal()

    func execute(_ item: QueueItem) async {
        started.signal()
        let releaseTask = Task { await releaseGate.wait() }
        await withTaskCancellationHandler {
            await releaseTask.value
        } onCancel: {
            cancellation.signal()
        }
        finished.signal()
    }

    func awaitStarted() async { await started.wait() }
    func awaitCancellationObserved() async { await cancellation.wait() }
    func release() { releaseGate.signal() }
    func awaitFinished() async { await finished.wait() }
}

private final class HostManualDeadlineSource: QueueEngineDeadlineSource, Sendable {
    private struct State: Sendable {
        var waiters: [UUID: AsyncStream<Void>.Continuation] = [:]
    }

    private let state = Mutex(State())
    private let waiting = HostTestSignal()

    func stream(after duration: Duration) -> AsyncStream<Void> {
        let pair = AsyncStream<Void>.makeStream()
        let id = UUID()
        pair.continuation.onTermination = { [self] _ in
            state.withLock { _ = $0.waiters.removeValue(forKey: id) }
        }
        state.withLock { $0.waiters[id] = pair.continuation }
        waiting.signal()
        return pair.stream
    }

    func awaitWaiting() async { await waiting.wait() }

    func fire() {
        let waiters = state.withLock { state -> [AsyncStream<Void>.Continuation] in
            let waiters = Array(state.waiters.values)
            state.waiters.removeAll()
            return waiters
        }
        for waiter in waiters { waiter.finish() }
    }
}
#endif
