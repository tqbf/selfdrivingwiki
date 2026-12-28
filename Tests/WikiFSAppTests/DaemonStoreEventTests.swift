#if os(macOS)
import Foundation
import Testing
import WikiDaemonContract
import WikiFSCore
import WikiFSTypes
@testable import WikiFSEngine
@testable import wikid

// The store EVENT CONTRACT coordinator (`DaemonStoreEventCoordinator`):
// epoch + monotonic per-wiki sequence stamping, the bounded replay ring,
// and the cursor walk the gRPC store-event streams ride. (The former XPC
// sink fan-out and its handshake replay were removed with the dead XPC
// workload surface; the stream delivery itself is covered by the hosted
// `AppDaemonEventFamiliesTests` store-family tests and the client-side
// watermark behavior by `RemoteWikiStoreTests`.)
//
// Note on the fixture's seeded Home page: `testFixtureCreateWiki` seeds a
// Home page, so each fixture wiki emits one `page` event before a test's own
// commits. Sequences therefore start at 1 (the Home event) and ascend per
// commit.
//
// Suite discipline per AGENTS.md #1051: `.serialized` + `.timeLimit`, and
// waiting is a non-blocking poll — no test blocks a cooperative pool thread.
@Suite(.serialized, .timeLimit(.minutes(5)))
struct DaemonStoreEventTests {

    // MARK: - Fixtures (same shape as DaemonStoreCommandExecutorTests)

    private func makeContainer() throws -> URL {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "dse-events-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(
            at: container, withIntermediateDirectories: true)
        return container
    }

    private func makeDaemon() throws -> WikiDaemon {
        WikiDaemon(containerDirectory: try makeContainer())
    }

    private func fixtureWiki(
        _ daemon: WikiDaemon, name: String = "Store Events Fixture"
    ) throws -> WikiID {
        let data = try #require(daemon.testFixtureCreateWiki(name: name))
        return try JSONDecoder().decode(WikiDescriptor.self, from: data).id
    }

    /// Real store commit through the daemon's prepared-store seam — the
    /// same admitted path the executor serves, so every commit emits one
    /// `ResourceChangeEvent` onto the wired bus.
    private func commitPage(
        _ daemon: WikiDaemon, wikiID: WikiID, title: String
    ) async throws {
        let store = try await daemon.domainCommandStore(wikiID: wikiID)
        _ = try await store.createPage(
            title: title, body: "event fixture body",
            createdBy: nil, provenance: [])
    }

    /// Ingest rides the bus's async handler tasks — a commit returning does
    /// not mean its stamp landed. Poll the coordinator's counter with a
    /// diagnosed timeout (AGENTS.md #1051: never block the pool).
    private func waitForStamps(
        _ daemon: WikiDaemon, wikiID: WikiID, count: UInt64,
        timeout: Duration = .seconds(10)
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while daemon.storeEvents.ingestedSequenceCount(wikiID: wikiID.rawValue) < count {
            if ContinuousClock.now >= deadline {
                let have = daemon.storeEvents.ingestedSequenceCount(wikiID: wikiID.rawValue)
                Issue.record(
                    "timed out waiting for event ingest; have \(have) of \(count)")
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Walk the coordinator's ring from `sequence 0` and return every event
    /// currently visible to a fresh cursor (the gRPC store stream's read).
    private func readAll(
        _ coordinator: DaemonStoreEventCoordinator, wikiID: WikiID
    ) throws -> [DaemonStoreEvent] {
        var cursor = coordinator.startCursor(wikiID: wikiID)
        cursor.sequence = 0
        var events: [DaemonStoreEvent] = []
        while let event = try coordinator.nextEvent(wikiID: wikiID, cursor: &cursor) {
            events.append(event)
        }
        return events
    }

    // MARK: - Sequence stamping + batch completeness

    @Test func eventsCarryEpochAndMonotonicPerWikiSequencesWithCompleteBatches()
        async throws {
        let daemon = try makeDaemon()
        let wikiID = try fixtureWiki(daemon)

        try await commitPage(daemon, wikiID: wikiID, title: "Seq One")
        try await commitPage(daemon, wikiID: wikiID, title: "Seq Two")
        // Seeded Home + two commits.
        try await waitForStamps(daemon, wikiID: wikiID, count: 3)

        let envelopes = try readAll(daemon.storeEvents, wikiID: wikiID)
        #expect(envelopes.count == 3)
        for (index, event) in envelopes.enumerated() {
            #expect(event.epoch == daemon.daemonEpoch)
            #expect(event.wikiID == wikiID.rawValue)
            #expect(event.sequence == UInt64(index + 1))
            // One commit = one complete batch (one event today).
            #expect(event.batch.count == 1)
            let mirror = try #require(event.batch.first)
            #expect(mirror.kind == "page")
        }
    }

    // MARK: - Bounded ring + cursors

    @Test func sameWikiCursorsAdvanceIndependentlyAndOnlyLaggingCursorOverflows() throws {
        let coordinator = DaemonStoreEventCoordinator(epoch: 42)
        let wikiID = WikiID(rawValue: ULID.generate())
        let change = ResourceChangeEvent(wikiID: wikiID, kind: .page, id: ULID.generate(), change: .updated)
        var fast = coordinator.startCursor(wikiID: wikiID)
        var slow = fast
        coordinator.ingest(event: change, changeToken: nil)
        #expect(try coordinator.nextEvent(wikiID: wikiID, cursor: &fast)?.sequence == 1)
        #expect(slow.sequence == 0)
        #expect(try coordinator.nextEvent(wikiID: wikiID, cursor: &slow)?.sequence == 1)
        #expect(try coordinator.nextEvent(wikiID: wikiID, cursor: &fast) == nil)
        for index in 1...DaemonStoreLimits.sinkEventBufferCapacity + 1 {
            coordinator.ingest(event: change, changeToken: nil)
            #expect(try coordinator.nextEvent(wikiID: wikiID, cursor: &fast)?.sequence == UInt64(index + 1))
        }
        // The lagging cursor fell outside the bounded ring: the stream
        // resyncs (typed error), never replays silently wrong data.
        #expect(throws: DaemonStoreEventCoordinator.CursorError.self) {
            try coordinator.nextEvent(wikiID: wikiID, cursor: &slow)
        }
        let replacement = DaemonStoreEventCoordinator(epoch: 43)
        var stale = DaemonStoreEventCoordinator.Cursor(epoch: 42, sequence: 0)
        #expect(throws: DaemonStoreEventCoordinator.CursorError.self) {
            try replacement.nextEvent(wikiID: wikiID, cursor: &stale)
        }
    }

    // MARK: - Daemon restart epoch change

    @Test func freshDaemonCarriesNewEpochAndSequenceRestartsLow()
        async throws {
        let daemonA = try makeDaemon()
        let wikiA = try fixtureWiki(daemonA, name: "Epoch A")
        try await commitPage(daemonA, wikiID: wikiA, title: "Epoch One")
        try await commitPage(daemonA, wikiID: wikiA, title: "Epoch Two")
        try await waitForStamps(daemonA, wikiID: wikiA, count: 3)
        let eventsA = try readAll(daemonA.storeEvents, wikiID: wikiA)
        let lastSequenceA = try #require(eventsA.last?.sequence)
        #expect(lastSequenceA == 3)
        #expect(eventsA.allSatisfy { $0.epoch == daemonA.daemonEpoch })

        // "Restart": a fresh daemon instance claims the next global epoch.
        let daemonB = try makeDaemon()
        #expect(daemonB.daemonEpoch != daemonA.daemonEpoch)

        let wikiB = try fixtureWiki(daemonB, name: "Epoch B")
        try await commitPage(daemonB, wikiID: wikiB, title: "Epoch Fresh")
        try await waitForStamps(daemonB, wikiID: wikiB, count: 2)
        let eventsB = try readAll(daemonB.storeEvents, wikiID: wikiB)

        // The fresh daemon's events carry ITS epoch and its sequences
        // start low again — a client holding epoch A's watermark treats
        // these as a new epoch (epoch-keyed watermarks), never as stale
        // duplicates of A's higher sequence.
        for event in eventsB {
            #expect(event.epoch == daemonB.daemonEpoch)
            #expect(event.epoch != daemonA.daemonEpoch)
        }
        #expect(eventsB.map(\.sequence) == [1, 2])
        #expect(lastSequenceA > (eventsB.map(\.sequence).last ?? 0))
    }

    // MARK: - Envelope round trip (contract)

    @Test func storeEventEnvelopeRoundTripsAndStaysDisjointFromQueueEnvelope()
        throws {
        let event = DaemonStoreEvent(
            epoch: 7,
            wikiID: "01JWIKI0000000000000000AB",
            sequence: 42,
            changeToken: "1:2:3:4:5:6:7:8:9:10:11:12:13:14:15:16:17",
            batch: [
                DaemonResourceChangeEvent(
                    kind: "page", id: "01PAGE0000000000000000AA",
                    change: "created", seq: 1),
                DaemonResourceChangeEvent(
                    kind: "source", id: "01SRCE0000000000000000AA",
                    change: "updated", seq: 2),
            ])
        let envelope = DaemonStoreEventEnvelope(event: event)

        let data = try JSONEncoder().encode(envelope)
        let decoded = try JSONDecoder().decode(
            DaemonStoreEventEnvelope.self, from: data)
        #expect(decoded == envelope)
        #expect(decoded.wire == DaemonStoreEventWire.marker)
        #expect(decoded.event.batch.count == 2)
        #expect(decoded.event.batch.map(\.change) == ["created", "updated"])
        #expect(decoded.event.batch.map(\.seq) == [1, 2])

        // Grammar disjointness (both directions): a store envelope is NOT a
        // queue envelope (no `kind` key) and a queue envelope is NOT a
        // store envelope (no `wire`/`event`) — the app's decoder dispatches
        // deterministically either by try order or by the marker.
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(QueueEventEnvelope.self, from: data)
        }
        let queueJSON = try JSONEncoder().encode(
            QueueEventEnvelope(kind: .enqueued))
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(DaemonStoreEventEnvelope.self, from: queueJSON)
        }
    }
}
#endif
