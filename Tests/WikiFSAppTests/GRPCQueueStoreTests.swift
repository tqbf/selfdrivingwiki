#if os(macOS)
import Foundation
import GRPCCore
import SwiftProtobuf
import Testing
import WikiCtlCore
import WikiDaemonContract
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiFSCore
import WikiFSEngine
@testable import wikid

// The gRPC queue lifecycle over the daemon's queue store. (The former
// "matches the exporter" parity legs were removed with the dead XPC
// workload surface; the socket CLI path shares the same
// `DaemonQueueWorkload` handlers for the verbs it serves.)
@Suite(.serialized, .timeLimit(.minutes(3)))
struct GRPCQueueStoreTests {
    private struct Fixture {
        let directory: URL
        let daemon: WikiDaemon
        let handlers: AppDaemonServiceProvider.Handlers
        let wiki: WikiID
        let store: QueueStore
        let session = DaemonSessionStore.SessionContext(
            credentialHex: String(repeating: "a", count: 64), connectionID: "queue-test-session")
        var wireWiki: AppDaemonWikiId { .with { $0.value = wiki.rawValue } }

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            daemon = WikiDaemon(containerDirectory: directory)
            handlers = makeGRPCStoreHandlers(daemon: daemon)
            do {
                wiki = try Self.createWiki(daemon, name: "Queue fixture")
                store = try QueueStore(databaseURL: directory.appendingPathComponent("queue.sqlite"))
            } catch {
                Self.remove(directory)
                throw error
            }
        }

        static func createWiki(_ daemon: WikiDaemon, name: String) throws -> WikiID {
            try JSONDecoder().decode(WikiDescriptor.self,
                from: #require(daemon.testFixtureCreateWiki(name: name))).id
        }

        func cleanup() { store.close(); Self.remove(directory) }

        private static func remove(_ directory: URL) {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Fixture cleanup failed: \(error)") }
        }

        func snapshot() async throws -> AppDaemonGetQueueSnapshotReply {
            try await handlers.getQueueSnapshot(session, .init())
        }

        func ingestion(_ source: SourceID) -> AppDaemonEnqueueItemRequest {
            .with { request in
                request.wikiID = wireWiki
                request.kind = .ingestion
                request.ingestion = .with {
                    $0.wikiID = wireWiki
                    $0.source = .existing
                    $0.sourceID.value = source.rawValue
                }
            }
        }
    }

    @Test func lifecycleDrivesQueueStoreThroughGRPC() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let h = f.handlers
        let s = f.session

        let paused = try await h.pauseQueue(s, .with { $0.kind = .ingestion })
        #expect(try f.store.queueRunState(for: .ingestion) == .paused)
        let resumed = try await h.resumeQueue(s, .with { $0.kind = .ingestion })
        #expect(try f.store.queueRunState(for: .ingestion) != .paused)
        _ = try await h.pauseQueue(s, .with { $0.kind = .ingestion })
        #expect(try f.store.queueRunState(for: .ingestion) == .paused)
        #expect(paused.ownership == resumed.ownership)

        let wikiStore = try await f.daemon.domainCommandStore(wikiID: f.wiki)
        let source = try await wikiStore.addSource(filename: "queue.txt", data: Data("source text".utf8)).id
        let grpc = try await h.enqueueItem(s, f.ingestion(source))
        let grpcID = QueueItemID(rawValue: grpc.itemID.value)
        #expect(!grpcID.rawValue.isEmpty)
        let snapshot = try await f.snapshot()
        let row = try #require(snapshot.rows.first { $0.itemID.value == grpcID.rawValue })
        #expect(row.wikiID == f.wireWiki && row.kind == .ingestion && row.state == .queued)
        #expect(try f.store.getItem(grpcID)?.payload.sourceIDs == [source])

        try f.store.markRunning(id: grpcID, providerID: ProviderID(rawValue: "fixture"))
        try f.store.markFailed(id: grpcID, error: "fixture failure")
        let retry = try await h.retryItem(s, .with { $0.itemID.value = grpcID.rawValue })
        #expect(retry.ownership.hasEpoch)
        #expect(try f.store.getItem(grpcID)?.state == .queued)

        let cancel = try await h.cancelItem(s, .with { $0.itemID.value = grpcID.rawValue })
        #expect(cancel.ownership.hasEpoch)
        #expect(try f.store.getItem(grpcID)?.state == .cancelled)
    }

    @Test func cancelAllTargetsOnlyRunningItemsInRequestedWiki() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        _ = try await f.handlers.pauseQueue(f.session, .with { $0.kind = .ingestion })
        let other = try Fixture.createWiki(f.daemon, name: "Other queue wiki")
        let target = try f.store.enqueue(.init(queue: .ingestion, wikiID: f.wiki, payload: .init(sourceIDs: [])))
        let untouched = try f.store.enqueue(.init(queue: .ingestion, wikiID: other, payload: .init(sourceIDs: [])))
        let queued = try f.store.enqueue(.init(queue: .ingestion, wikiID: f.wiki, payload: .init(sourceIDs: [])))
        // Seed after boot recovery. No worker is attached to these running rows.
        for item in [target, untouched] {
            try f.store.markRunning(id: item.id, providerID: ProviderID(rawValue: "fixture"))
        }
        let reply = try await f.handlers.cancelAllInFlight(f.session, .with { $0.wikiID = f.wireWiki })
        #expect(reply.cancelled == 1)
        #expect(try f.store.getItem(target.id)?.state == .cancelled)
        #expect(try f.store.getItem(untouched.id)?.state == .running)
        #expect(try f.store.getItem(queued.id)?.state == .queued)
        // The app-wide scope cancels every running item in every lane.
        let global = try await f.handlers.cancelAllInFlight(f.session, .init())
        #expect(global.cancelled == 1)
        #expect(try f.store.getItem(untouched.id)?.state == .cancelled)
        #expect(try f.store.getItem(queued.id)?.state == .queued)
    }

    @Test func haltCountsPreHaltRunningRowsAndRequeuesThem() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        _ = try await f.handlers.pauseQueue(f.session, .with { $0.kind = .ingestion })
        let running = try f.store.enqueue(.init(queue: .ingestion, wikiID: f.wiki, payload: .init(sourceIDs: [])))
        let queued = try f.store.enqueue(.init(queue: .ingestion, wikiID: f.wiki, payload: .init(sourceIDs: [])))
        let provider = ProviderID(rawValue: "fixture")
        try f.store.markRunning(id: running.id, providerID: provider)
        let before = try await f.snapshot()
        try #require(before.rows.filter { $0.kind == .ingestion && $0.state == .running }.count == 1)
        let halt = try await f.handlers.haltQueue(f.session, .with { $0.kind = .ingestion })
        #expect(halt.halted == 1)
        #expect(try f.store.queueRunState(for: .ingestion) == .paused)
        #expect(try f.store.getItem(running.id)?.state == .queued)
        #expect(try f.store.getItem(queued.id)?.state == .queued)
        let repeatHalt = try await f.handlers.haltQueue(f.session, .with { $0.kind = .ingestion })
        #expect(repeatHalt.halted == 0)
        try f.store.markRunning(id: running.id, providerID: provider)
        let reHalt = try await f.handlers.haltQueue(f.session, .with { $0.kind = .ingestion })
        #expect(reHalt.halted == 1)
        #expect(try f.store.queueRunState(for: .ingestion) == .paused)
        #expect(try f.store.getItem(running.id)?.state == .queued)
    }

    @Test func reorderMovesItemAndActiveWorkReportsPerWiki() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        _ = try await f.handlers.pauseQueue(f.session, .with { $0.kind = .ingestion })
        let request = QueueItemRequest(queue: .ingestion, wikiID: f.wiki, payload: .init(sourceIDs: []))
        let first = try f.store.enqueue(request).id
        let second = try f.store.enqueue(request).id
        _ = try await f.handlers.reorderItem(f.session, .with {
            $0.itemID.value = second.rawValue; $0.beforeItemID.value = first.rawValue
        })
        #expect(try f.store.loadActive().map(\.id) == [second, first])
        // Reorder back to the original order.
        _ = try await f.handlers.reorderItem(f.session, .with {
            $0.itemID.value = first.rawValue; $0.beforeItemID.value = second.rawValue
        })
        #expect(try f.store.loadActive().map(\.id) == [first, second])
        let other = try Fixture.createWiki(f.daemon, name: "Empty wiki")
        for (wiki, expected) in [(f.wiki, true), (other, false)] {
            let grpc = try await f.handlers.hasActiveWork(f.session, .with { $0.wikiID.value = wiki.rawValue })
            #expect(grpc.active == expected)
        }
    }

    @Test func persistedReadProjectionsServeWithinAndBeyondSnapshotBounds() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let h = f.handlers
        let s = f.session
        _ = try await h.pauseQueue(s, .with { $0.kind = .ingestion })
        let source = SourceID(rawValue: ULID.generate())
        let request = QueueItemRequest(queue: .ingestion, wikiID: f.wiki, payload: .init(sourceIDs: [source]))
        let item = try f.store.enqueue(request)
        let id = item.id.rawValue
        let attempt = QueueAttemptID(itemID: item.id, attempt: item.attempt)
        try f.store.markRunning(id: item.id, providerID: ProviderID(rawValue: "fixture"))
        let message = ChatTranscriptItem.message(.init(messageID: .init(rawValue: ULID.generate()),
            turnID: .init(rawValue: ULID.generate()), role: .assistant, text: "Queue transcript fixture",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)))
        try f.store.upsertTranscriptItems(attemptID: attempt, items: [message])
        try f.store.appendItemProgress(itemID: item.id, line: "Queue progress fixture")
        _ = try f.store.beginReport(attemptID: attempt, executionID: .init(rawValue: UUID()),
            operation: .ingest, scope: .targets([.init(target: .source(source), state: .planned)]))
        try f.store.markCompleted(id: item.id)

        let transcript = try await h.loadQueueTranscript(s, .with { $0.itemID.value = id })
        #expect(try transcript.items.map(GRPCTranscript.decode) == [message])
        #expect(transcript.rows.count == 1)
        let activity = try await h.loadQueueActivitySnapshots(s, .init())
        let activityRow = try #require(activity.rows.first { $0.itemID.value == id })
        #expect(activityRow.state == .completed && activityRow.hasUpdatedAt)
        let reportRequest = AppDaemonLoadQueueReportRequest.with { $0.itemID.value = id }
        let report = try await h.loadQueueReport(s, reportRequest)
        guard case .loaded(let loaded) = report.outcome else {
            Issue.record("Expected a persisted report"); return
        }
        #expect(loaded.itemID.value == id && loaded.attempt == UInt64(item.attempt))
        #expect(loaded.hasStartedAt && loaded.hasFinishedAt)

        // Fill the recent snapshot without invoking engine pruning or starting workers.
        for _ in 0..<QueueEngineConfig().recentLimit {
            let filler = try f.store.enqueue(request)
            try f.store.markRunning(id: filler.id, providerID: ProviderID(rawValue: "fixture"))
            try f.store.markCompleted(id: filler.id)
        }
        let snapshot = try await f.snapshot()
        try #require(!snapshot.rows.contains { $0.itemID.value == id })
        let activityReply = try await h.loadQueueActivitySnapshots(s, .init())
        // The activity read serves ALL persisted activity, not just snapshot rows.
        let outsideActivity = try #require(activityReply.rows.first { $0.itemID.value == id })
        #expect(outsideActivity.progressLog == activityRow.progressLog)
        let bounded = try await h.loadQueueReport(s, reportRequest)
        guard case .loaded(let outside) = bounded.outcome else {
            Issue.record("Report should remain available outside the snapshot"); return
        }
        #expect(outside.itemID == loaded.itemID && outside.attempt == loaded.attempt)
        #expect(!outside.hasStartedAt && !outside.hasFinishedAt)
        let summaries = try await h.loadQueueReportSummaries(s, .with { $0.itemIds = [loaded.itemID] })
        let summary = try #require(summaries.summaries.first)
        #expect(summary.itemID == loaded.itemID && !summary.hasUpdatedAt)
        #expect(try GRPCQueueReport.decode(loaded) == GRPCQueueReport.decode(outside))
    }

    @Test func enqueueRejectsUnrepresentableFields() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let source = SourceID(rawValue: ULID.generate())
        var content = f.ingestion(source)
        content.ingestion.content = Data("inline".utf8)
        var title = f.ingestion(source)
        title.ingestion.title = "Inline title"
        let job = AppDaemonEnqueueItemRequest.with {
            $0.wikiID = f.wireWiki
            $0.kind = .transcription
            $0.transcription = .with {
                $0.wikiID = f.wireWiki
                $0.sourceID.value = source.rawValue
                $0.jobReference = "provider job"
            }
        }
        for request in [content, title, job] {
            do {
                _ = try await f.handlers.enqueueItem(f.session, request)
                Issue.record("Unsupported enqueue shape was accepted")
            } catch let failure as AppDaemonFailure {
                #expect(failure.code == .invalidRequest)
            }
        }
        #expect(try f.store.loadActive().isEmpty)
    }

    @Test func ownershipStatusAndEmptyRelinquishment() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let status = try await f.handlers.getQueueOwnershipStatus(f.session, .init())
        #expect(status.hasOwnership && status.ownership.hasEpoch)
        #expect(status.ownership.hostState == .serving)
        let epoch = status.ownership.epoch.value
        let stale = QueueOwnershipEpoch(rawValue: epoch ^ 1)
        do {
            _ = try await f.handlers.relinquishQueue(f.session, .with { $0.expectedEpoch.value = stale.rawValue })
            Issue.record("Stale epoch was accepted")
        } catch let failure as AppDaemonFailure {
            #expect(failure.code == .queueOwnershipTransition)
        }
        let released = try await f.handlers.relinquishQueue(f.session, .with { $0.expectedEpoch.value = epoch })
        #expect(released.completedEpoch.value == epoch)
        let after = try await f.handlers.getQueueOwnershipStatus(f.session, .init())
        #expect(after.ownership.hostState == .relinquished)
    }

    @Test func coordinatorDispatchesAuthenticatedGetQueueSnapshot() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        _ = try await f.handlers.pauseQueue(f.session, .with { $0.kind = .ingestion })
        let item = try f.store.enqueue(.init(queue: .ingestion, wikiID: f.wiki, payload: .init(sourceIDs: [])))
        let sessions = DaemonSessionStore()
        let provider = DaemonGRPCAdmissionCoordinator.makeProvider(store: sessions, hub: DaemonRegistryEventHub(),
            listWikisHandler: { AppDaemonListWikisReply() }, registryMutations: f.handlers)
        sessions.seedBootstrapForFixtures(bootstrapHex: String(repeating: "b", count: 64),
            sessionHex: f.session.credentialHex, connectionID: f.session.connectionID)
        let reply = try await provider.getQueueSnapshot(request: .init(
            metadata: ["authorization": "Bearer \(f.session.credentialHex)"], message: .init()),
            context: .init(descriptor: .init(fullyQualifiedService: "appdaemon.AppDaemon", method: "GetQueueSnapshot"),
                           remotePeer: "fixture", localPeer: "fixture", cancellation: .init()))
        let message = try reply.message
        #expect(message.rows.map(\.itemID.value) == [item.id.rawValue])
        #expect(message.hasOwnership)
    }
}
#endif
