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

@Suite(.serialized, .timeLimit(.minutes(3)))
struct GRPCQueueStoreTests {
    private struct Fixture {
        let directory: URL
        let daemon: WikiDaemon
        let exporter: WikiDaemonExporter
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
            exporter = WikiDaemonExporter(daemon: daemon)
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

        func legacy<T: Codable & Sendable>(
            _ type: T.Type, _ invoke: (@escaping (Data) -> Void) -> Void
        ) async throws -> QueueRPCEnvelope<T> {
            // Cancelling the consumer ends the stream even if the exporter never calls back.
            let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(1))
            invoke { data in
                continuation.yield(data)
                continuation.finish()
            }
            let data = try await withThrowingTaskGroup(of: Data.self) { group in
                group.addTask {
                    for await data in stream { return data }
                    throw CancellationError()
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(5))
                    throw LegacyReplyTimeout()
                }
                defer { group.cancelAll() }
                return try #require(try await group.next())
            }
            return try QueueRPCWire.decode(type, from: data)
        }

        func legacySnapshot() async throws -> QueueSnapshot {
            let envelope = try await legacy(QueueDataPayload.self) { exporter.queueSnapshot(reply: $0) }
            return try JSONDecoder().decode(QueueSnapshot.self, from: envelope.requirePayload().data)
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

    private struct LegacyReplyTimeout: Error {}

    @Test func lifecycleMatchesExporterOnSameStore() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let h = f.handlers
        let s = f.session

        let paused = try await h.pauseQueue(s, .with { $0.kind = .ingestion })
        #expect(try f.store.queueRunState(for: .ingestion) == .paused)
        let resumed = try await h.resumeQueue(s, .with { $0.kind = .ingestion })
        #expect(try f.store.queueRunState(for: .ingestion) != .paused)
        for control in [f.exporter.pauseQueue, f.exporter.resumeQueue, f.exporter.pauseQueue] {
            let reply = try await f.legacy(QueueVoidPayload.self) { control(QueueKind.ingestion.rawValue, $0) }
            _ = try reply.requirePayload()
            #expect(reply.ownershipEpoch.rawValue == paused.ownership.epoch.value)
        }
        #expect(paused.ownership == resumed.ownership)
        #expect(try f.store.queueRunState(for: .ingestion) == .paused)

        let wikiStore = try await f.daemon.domainCommandStore(wikiID: f.wiki)
        let source = try await wikiStore.addSource(filename: "queue.txt", data: Data("source text".utf8)).id
        let grpc = try await h.enqueueItem(s, f.ingestion(source))
        let legacyRequest = try JSONEncoder().encode(QueueItemRequest(
            queue: .ingestion, wikiID: f.wiki, payload: .init(sourceIDs: [source])))
        let legacy = try await f.legacy(QueueItemIDPayload.self) {
            f.exporter.enqueueItem(request: legacyRequest, reply: $0)
        }
        let grpcID = QueueItemID(rawValue: grpc.itemID.value)
        let legacyID = QueueItemID(rawValue: try legacy.requirePayload().itemID)
        #expect(grpcID != legacyID)
        #expect(grpc.ownership.epoch.value == legacy.ownershipEpoch.rawValue)
        let ids = [grpcID, legacyID]
        let snapshot = try await f.snapshot()
        let legacySnapshot = try await f.legacySnapshot()
        #expect(snapshot.rows.map(\.itemID.value) == legacySnapshot.activeItems.map(\.id.rawValue))
        for id in ids {
            let row = try #require(snapshot.rows.first { $0.itemID.value == id.rawValue })
            #expect(row.wikiID == f.wireWiki && row.kind == .ingestion && row.state == .queued)
            #expect(try f.store.getItem(id)?.payload.sourceIDs == [source])
        }

        for id in ids {
            try f.store.markRunning(id: id, providerID: ProviderID(rawValue: "fixture"))
            try f.store.markFailed(id: id, error: "fixture failure")
        }
        let retry = try await h.retryItem(s, .with { $0.itemID.value = grpcID.rawValue })
        let legacyRetry = try await f.legacy(QueueVoidPayload.self) {
            f.exporter.retryItem(id: legacyID.rawValue, reply: $0)
        }
        _ = try legacyRetry.requirePayload()
        #expect(retry.ownership.epoch.value == legacyRetry.ownershipEpoch.rawValue)
        for id in ids { #expect(try f.store.getItem(id)?.state == .queued) }

        let cancel = try await h.cancelItem(s, .with { $0.itemID.value = grpcID.rawValue })
        let legacyCancel = try await f.legacy(QueueVoidPayload.self) {
            f.exporter.cancelItem(id: legacyID.rawValue, reply: $0)
        }
        _ = try legacyCancel.requirePayload()
        #expect(cancel.ownership.epoch.value == legacyCancel.ownershipEpoch.rawValue)
        for id in ids { #expect(try f.store.getItem(id)?.state == .cancelled) }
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
        let global = try await f.legacy(QueueCountPayload.self) { f.exporter.cancelAllInFlight(reply: $0) }
        #expect(try global.requirePayload().count == 1)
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
        let legacy = try await f.legacy(QueueVoidPayload.self) {
            f.exporter.haltQueue(queue: QueueKind.ingestion.rawValue, reply: $0)
        }
        _ = try legacy.requirePayload()
        #expect(try f.store.queueRunState(for: .ingestion) == .paused)
        #expect(try f.store.getItem(running.id)?.state == .queued)
    }

    @Test func reorderAndActiveWorkMatchExporter() async throws {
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
        let legacy = try await f.legacy(QueueVoidPayload.self) {
            f.exporter.reorderItem(id: first.rawValue, beforeItemID: second.rawValue, reply: $0)
        }
        _ = try legacy.requirePayload()
        #expect(try f.store.loadActive().map(\.id) == [first, second])
        let other = try Fixture.createWiki(f.daemon, name: "Empty wiki")
        for (wiki, expected) in [(f.wiki, true), (other, false)] {
            let grpc = try await f.handlers.hasActiveWork(f.session, .with { $0.wikiID.value = wiki.rawValue })
            let xpc = try await f.legacy(QueueBoolPayload.self) {
                f.exporter.hasActiveWork(wikiID: wiki.rawValue, reply: $0)
            }
            #expect(grpc.active == expected)
            #expect(try xpc.requirePayload().value == expected)
        }
    }

    @Test func persistedReadProjectionsMatchExporterWithinSnapshotBounds() async throws {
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
        let legacyTranscript = try await f.legacy(QueueDataPayload.self) { f.exporter.loadTranscript(itemID: id, reply: $0) }
        let exportedItems = try JSONDecoder().decode([ChatTranscriptItem].self, from: legacyTranscript.requirePayload().data)
        #expect(exportedItems == [message])
        #expect(try transcript.items.map(GRPCTranscript.decode) == exportedItems)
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
        // The legacy exporter reads all persisted activity, not just snapshot rows.
        let outsideActivity = try #require(activityReply.rows.first { $0.itemID.value == id })
        let legacyActivity = try await f.legacy(QueueDataPayload.self) { f.exporter.loadAllActivitySnapshots(reply: $0) }
        let activities = try JSONDecoder().decode([String: QueueEngine.ActivitySnapshotData].self,
            from: legacyActivity.requirePayload().data)
        let exportedActivity = try #require(activities[id])
        #expect(Set(activityReply.rows.map { $0.itemID.value }) == Set(activities.keys))
        #expect(outsideActivity.progressLog == exportedActivity.progressLog)
        #expect((outsideActivity.hasLogURL ? outsideActivity.logURL : nil) == exportedActivity.logURL?.absoluteString)
        #expect((outsideActivity.hasDebugURL ? outsideActivity.debugURL : nil) == exportedActivity.debugURL?.absoluteString)
        #expect((outsideActivity.hasUsage ? GRPCSessionUsage.decode(outsideActivity.usage) : nil) == exportedActivity.usage)
        let bounded = try await h.loadQueueReport(s, reportRequest)
        guard case .loaded(let outside) = bounded.outcome else {
            Issue.record("Report should remain available outside the snapshot"); return
        }
        #expect(outside.itemID == loaded.itemID && outside.attempt == loaded.attempt)
        #expect(!outside.hasStartedAt && !outside.hasFinishedAt)
        let legacyReport = try await f.legacy(QueueDataPayload.self) { f.exporter.loadQueueReport(itemID: id, reply: $0) }
        guard case .loaded(let legacyLoaded) = try JSONDecoder().decode(QueueReportLoadResult.self,
            from: legacyReport.requirePayload().data) else {
            Issue.record("Expected legacy report outside the snapshot"); return
        }
        #expect(legacyLoaded.attemptID == attempt)
        let summaries = try await h.loadQueueReportSummaries(s, .with { $0.itemIds = [loaded.itemID] })
        let summary = try #require(summaries.summaries.first)
        #expect(summary.itemID == loaded.itemID && !summary.hasUpdatedAt)
        let rawIDs = try JSONEncoder().encode([id])
        let legacySummaries = try await f.legacy(QueueDataPayload.self) {
            f.exporter.loadQueueReportSummaries(itemIDs: rawIDs, reply: $0)
        }
        guard case .loaded(let values) = try JSONDecoder().decode(QueueReportSummariesResult.self,
            from: legacySummaries.requirePayload().data) else {
            Issue.record("Expected legacy summaries"); return
        }
        #expect(try GRPCQueueReport.decode(loaded) == legacyLoaded)
        #expect(try GRPCQueueReport.decode(outside) == legacyLoaded)
        #expect(try GRPCQueueReport.decode(summary) == values[item.id])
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

    @Test func ownershipStatusAndEmptyRelinquishmentMatchExporter() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let status = try await f.handlers.getQueueOwnershipStatus(f.session, .init())
        let legacy = try await f.legacy(QueueOwnershipStatusPayload.self) { f.exporter.queueOwnershipStatus(reply: $0) }
        let epoch = try legacy.requirePayload().epoch
        #expect(status.hasOwnership && status.ownership.hasEpoch)
        #expect(status.ownership.epoch.value == epoch.rawValue)
        #expect(status.ownership.hostState == .serving && legacy.hostState == .serving)
        let stale = QueueOwnershipEpoch(rawValue: epoch.rawValue ^ 1)
        do {
            _ = try await f.handlers.relinquishQueue(f.session, .with { $0.expectedEpoch.value = stale.rawValue })
            Issue.record("Stale epoch was accepted")
        } catch let failure as AppDaemonFailure {
            #expect(failure.code == .queueOwnershipTransition)
        }
        let staleRequest = try QueueRPCWire.encode(QueueRPCEnvelope<QueueRelinquishmentRequest>.success(
            .init(expectedEpoch: stale), epoch: stale, hostState: .serving))
        let staleReply = try await f.legacy(QueueRelinquishmentSuccess.self) {
            f.exporter.relinquishQueue(request: staleRequest, reply: $0)
        }
        do {
            _ = try staleReply.requirePayload()
            Issue.record("Legacy selector accepted a stale epoch")
        } catch let failure as QueueRPCError {
            #expect(failure.code == .ownershipTransition)
        }
        #expect(staleReply.ownershipEpoch == epoch && staleReply.hostState == .serving)
        let released = try await f.handlers.relinquishQueue(f.session, .with { $0.expectedEpoch.value = epoch.rawValue })
        let request = try QueueRPCWire.encode(QueueRPCEnvelope<QueueRelinquishmentRequest>.success(
            .init(expectedEpoch: epoch), epoch: epoch, hostState: .relinquished))
        let repeated = try await f.legacy(QueueRelinquishmentSuccess.self) {
            f.exporter.relinquishQueue(request: request, reply: $0)
        }
        #expect(released.completedEpoch.value == (try repeated.requirePayload()).completedEpoch.rawValue)
        let after = try await f.handlers.getQueueOwnershipStatus(f.session, .init())
        #expect(after.ownership.hostState == .relinquished && repeated.hostState == .relinquished)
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
