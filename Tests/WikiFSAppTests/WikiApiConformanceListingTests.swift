import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import Testing
@testable import wikid
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiAPIContract
import WikiAPIGRPC
import WikiFSCore
import WikiFSSearch
import WikiFSTypes

/// The `wiki.api.v1` listing, cursor, watch, and stream conformance
/// scenarios (plans/application-protocol-v1.md rows U24, U25, U40, U41,
/// U42, U45, U51), driven on the daemon's live Unix socket through the
/// REAL QueueStore-backed adapter (`WikiApiJobOperations.jobs`).
///
/// The harness mounts the same shape the job socket suite mounts — the
/// engine's store-level seams drive the same QueueStore the production
/// engine drives — and wires `reads.readContent` for the wiki-index arm
/// from a real GRDBWikiStore, the same store shape the production adapter
/// reads.
@Suite("WikiApi conformance listing", .serialized, .timeLimit(.minutes(6)))
struct WikiApiConformanceListingTests {

    // MARK: - Fixture

    static let fixtureWikiID = "01HZY4WXQ8PJ7RKP3GV9X8QW2T"
    static let fixtureCaller = "listing-user"
    static let inlineBytes = Data("Listing conformance fixture content.".utf8)

    /// The created sources and their bytes, shared between the engine's
    /// createSource seam and the readContent fixture.
    private final class SourceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var sources: [String: Data] = [:]

        func create() -> SourceID {
            let id = SourceID(rawValue: ULID.generate())
            lock.withLock { sources[id.rawValue] = Data() }
            return id
        }

        func setBytes(_ bytes: Data, for id: SourceID) {
            lock.withLock { sources[id.rawValue] = bytes }
        }

        func bytes(for sourceID: String) -> Data? {
            lock.withLock { sources[sourceID] }
        }
    }

    /// A state write the listing's snapshot-window test seam performed, with
    /// the error it hit (if any) — the seam closure cannot throw, so the
    /// failure stays visible for the test to assert instead of being
    /// swallowed.
    private final class SeamWriteOutcome: @unchecked Sendable {
        private let lock = NSLock()
        private var _error: (any Error)?

        func record(_ error: any Error) {
            lock.withLock { _error = error }
        }

        var error: (any Error)? {
            lock.withLock { _error }
        }
    }

    /// The messages and terminal failure one watch stream produced, so a
    /// test can observe message-then-status (U45) in one call. The test
    /// owns the capture, the stream task fills it, and a bounded wait lets
    /// the test proceed on the first delivery.
    private final class StreamCapture: @unchecked Sendable {
        private let lock = NSLock()
        private var _messages: [WikiAPIJobEvent] = []
        private var _failure: RPCError?

        func append(_ event: WikiAPIJobEvent) {
            lock.withLock { _messages.append(event) }
        }

        func fail(_ error: RPCError) {
            lock.withLock { _failure = error }
        }

        var messages: [WikiAPIJobEvent] {
            lock.withLock { _messages }
        }

        var failure: RPCError? {
            lock.withLock { _failure }
        }

        /// Bounded wait until `count` messages have been delivered.
        func waitForMessageCount(_ count: Int) async throws -> Bool {
            for _ in 0 ..< 300 {
                if messages.count >= count { return true }
                try await Task.sleep(for: .milliseconds(10))
            }
            return messages.count >= count
        }
    }

    // MARK: - Harness

    private struct Harness {
        let container: URL
        let listener: DaemonGRPCListener
        let store: DaemonSessionStore
        let queueStore: QueueStore
        let jobEventHub: WikiApiJobEventHub?
        let wikiStore: GRDBWikiStore?
        let sources: SourceBox

        /// `withJobWatch` false constructs the seam WITHOUT the event hub —
        /// the hub-less server U41 needs. `listMessageBudget` sizes the
        /// lists' page ender; nil keeps the production default.
        static func make(
            withJobWatch: Bool = true,
            listMessageBudget: UInt64? = nil
        ) async throws -> Harness {
            let suffix = String(format: "%08llx", UInt64.random(in: 0 ..< UInt64.max))
            let base = URL(fileURLWithPath: "/tmp/wg-wikiapi-listing-\(suffix)", isDirectory: true)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let store = DaemonSessionStore()
            let hub = DaemonRegistryEventHub()
            let queueStore = try QueueStore(
                databaseURL: base.appendingPathComponent("queue.sqlite", isDirectory: false))
            let sources = SourceBox()
            let uploadSessions = WikiApiUploadSessions()

            let engine = WikiApiJobEngine(
                enqueue: { _, request, dedupeKey in
                    try queueStore.enqueue(QueueItemRequest(
                        queue: request.queue, wikiID: request.wikiID,
                        payload: request.payload, dedupeKey: dedupeKey,
                        retryOfJobID: request.retryOfJobID)).id
                },
                cancel: { _, itemID in
                    try queueStore.markCancelled(id: itemID)
                },
                retry: { _, itemID in
                    try queueStore.retryItem(id: itemID)
                },
                createSource: { _, command in
                    let id = sources.create()
                    sources.setBytes(command.bytes, for: id)
                    return id
                },
                resolveWorkspaceConflict: { _, _, _, _, _ in },
                withdrawConflict: { _, _, _, _ in },
                retryMerge: { _, _, _ in
                    WorkspaceMergeOutcome(pageCommits: [], indexVersion: nil)
                })

            // The watch hub only when the mount advertises job_watch; the
            // store's post-commit job-change notifications feed it.
            let jobEventHub = withJobWatch ? WikiApiJobEventHub() : nil

            // A real store behind the wiki-index read arm (U25): the same
            // read the production adapter serves through the daemon's
            // prepared stores.
            let wikiStore = try GRDBWikiStore(
                databaseURL: base.appendingPathComponent("wiki.sqlite", isDirectory: false))

            let provider = AppDaemonServiceProvider(
                store: store, hub: hub,
                handlers: .init(listWikis: { AppDaemonListWikisReply() }))
            var reads = WikiApiServiceProvider.Reads()
            reads.readContent = { _, wikiID, target in
                guard case .wikiIndexVersion(let version) = target,
                      wikiID == WikiApiConformanceListingTests.fixtureWikiID
                else { return nil }
                do {
                    let index = try wikiStore.getWikiIndex()
                    // The reported version is the store's current index
                    // version; any other version is the typed not-found.
                    guard index.version == Int(version) else { return nil }
                    let bytes = Data(index.body.utf8)
                    return .init(data: bytes, totalSize: UInt64(bytes.count))
                } catch {
                    // A store read failure is the typed not-found here, the
                    // production adapter's answer for an unresolvable read.
                    return nil
                }
            }
            let wikiAPI = WikiApiServiceProvider(
                authorizer: WikiApiAuthorizer(
                    store: store,
                    localLogin: { WikiApiConformanceListingTests.fixtureCaller }),
                principal: { caller in
                    WikiApiServiceProvider.Principal(login: caller.login)
                },
                reads: reads,
                uploads: .sessions(uploadSessions),
                jobs: WikiApiJobOperations.jobs(
                    queueStore: queueStore, uploadSessions: uploadSessions,
                    engine: engine, eventHub: jobEventHub,
                    listMessageBudget: listMessageBudget))
            let listener = try DaemonGRPCListener(
                containerDirectory: base,
                provider: provider,
                wikiAPIProvider: wikiAPI,
                onShutdown: { store.revokeAll(); hub.closeAll() })
            try listener.start()
            try await listener.waitUntilServing(timeout: .seconds(10))
            return Harness(
                container: base, listener: listener, store: store,
                queueStore: queueStore, jobEventHub: jobEventHub,
                wikiStore: wikiStore, sources: sources)
        }

        /// Bounded wait until `count` watch streams have registered on the
        /// hub, so a test's state writes cannot race its subscriptions.
        func awaitRegistrations(count: Int, wikiID: String) async throws {
            guard let jobEventHub else {
                Issue.record("the hub-less harness never registers streams")
                return
            }
            for _ in 0 ..< 200 {
                if jobEventHub.streamCount(wikiID: wikiID) >= count { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            Issue.record("\(count) watch streams did not register in time")
        }

        func validBearer(connectionID: String) throws -> String {
            guard let offer = store.admissionOffer(
                socketPath: listener.socketPath, connectionID: connectionID),
                  let bearer = store.exchange(bootstrapHex: offer.bootstrapCredentialHex)
            else {
                throw WikiApiFailure(
                    code: .unavailable, reason: .unavailable, message: "admission refused")
            }
            return bearer
        }

        func stop() async {
            await listener.stop()
            // Best-effort test-container cleanup; a leftover temp dir
            // cannot fail an assertion (the store's file handle may still
            // be open at this point).
            // swiftlint:disable:next silent_try_optional
            try? FileManager.default.removeItem(at: container)
        }
    }

    /// A raw WikiApi client over the socket carrying the listing/watch/read
    /// calls these scenarios need.
    private final class ListingClient: @unchecked Sendable {
        private let client: GRPCClient<HTTP2ClientTransport.Posix>
        private let stub: WikiAPIWikiApi.Client<HTTP2ClientTransport.Posix>
        private let runTask: Task<Void, Never>

        init(socketPath: String) throws {
            let transport = try HTTP2ClientTransport.Posix(
                target: .unixDomainSocket(path: socketPath, authority: "localhost"),
                transportSecurity: .plaintext)
            self.client = GRPCClient(transport: transport)
            self.stub = WikiAPIWikiApi.Client(wrapping: client)
            self.runTask = Task { [client] in
                do {
                    try await client.runConnections()
                } catch is CancellationError {
                    // Normal shutdown path.
                } catch {
                    // Transport death surfaces on the next call.
                }
            }
        }

        func close() {
            client.beginGracefulShutdown()
            runTask.cancel()
        }

        deinit {
            client.beginGracefulShutdown()
        }

        private static func callOptions() -> CallOptions {
            var options = CallOptions.defaults
            options.timeout = .seconds(10)
            return options
        }

        private static func authorization(_ bearerHex: String?) -> GRPCCore.Metadata {
            var metadata = GRPCCore.Metadata()
            if let bearerHex {
                metadata.addString("Bearer \(bearerHex)", forKey: "authorization")
            }
            return metadata
        }

        func submitInline(
            submissionID: String, data: Data, bearer: String
        ) async throws -> WikiAPISubmitJobReply {
            try await stub.submitJob(
                request: ClientRequest(
                    message: WikiAPISubmitJobRequest.with {
                        $0.wikiID = .with {
                            $0.value = WikiApiConformanceListingTests.fixtureWikiID
                        }
                        $0.submissionID = .with { $0.value = submissionID }
                        $0.inline = .with {
                            $0.displayName = "inline.md"
                            $0.mediaType = "text/markdown"
                            $0.data = data
                        }
                        $0.convert = .init()
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func listJobs(
            pageSize: UInt32 = 0, cursor: String? = nil, bearer: String
        ) async throws -> WikiAPIListJobsReply {
            try await stub.listJobs(
                request: ClientRequest(
                    message: WikiAPIListJobsRequest.with {
                        $0.wikiID = .with {
                            $0.value = WikiApiConformanceListingTests.fixtureWikiID
                        }
                        $0.pageSize = pageSize
                        if let cursor { $0.pageCursor = cursor }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func listJobChanges(
            _ jobID: String, pageSize: UInt32 = 0, cursor: String? = nil, bearer: String
        ) async throws -> WikiAPIListJobChangesReply {
            try await stub.listJobChanges(
                request: ClientRequest(
                    message: WikiAPIListJobChangesRequest.with {
                        $0.wikiID = .with {
                            $0.value = WikiApiConformanceListingTests.fixtureWikiID
                        }
                        $0.jobID = .with { $0.value = jobID }
                        $0.pageSize = pageSize
                        if let cursor { $0.pageCursor = cursor }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func getCapabilities(bearer: String) async throws -> WikiAPIGetCapabilitiesReply {
            try await stub.getCapabilities(
                request: ClientRequest(
                    message: WikiAPIGetCapabilitiesRequest.with { _ in },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func readIndexVersion(
            version: Int64, offset: UInt64, limit: UInt32, bearer: String
        ) async throws -> WikiAPIReadContentReply {
            try await stub.readContent(
                request: ClientRequest(
                    message: WikiAPIReadContentRequest.with {
                        $0.wikiID = .with {
                            $0.value = WikiApiConformanceListingTests.fixtureWikiID
                        }
                        $0.reference = .with {
                            $0.wikiIndexVersion = .with { $0.version = version }
                        }
                        $0.offset = offset
                        $0.limit = limit
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        func getJobReply(
            jobID: String, bearer: String
        ) async throws -> WikiAPIGetJobReply {
            try await stub.getJob(
                request: ClientRequest(
                    message: WikiAPIGetJobRequest.with {
                        $0.wikiID = .with {
                            $0.value = WikiApiConformanceListingTests.fixtureWikiID
                        }
                        $0.jobID = .with { $0.value = jobID }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions())
        }

        /// Collect `count` JobEvents from a watch stream; the stream ends
        /// (cleanly or failing) when the events arrive or the server fails.
        func watchEvents(
            resumeCursor: WikiAPIJobEventCursor?, count: Int, bearer: String
        ) async throws -> [WikiAPIJobEvent] {
            try await stub.watchJobs(
                request: ClientRequest(
                    message: WikiAPIWatchJobsRequest.with {
                        $0.wikiID = .with {
                            $0.value = WikiApiConformanceListingTests.fixtureWikiID
                        }
                        if let resumeCursor { $0.resumeCursor = resumeCursor }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions()
            ) { response in
                var collected: [WikiAPIJobEvent] = []
                for try await event in response.messages {
                    collected.append(event)
                    if collected.count >= count { break }
                }
                return collected
            }
        }

        /// Run a watch stream to its end, capturing BOTH the messages it
        /// delivered and the status it failed with — the message-then-status
        /// observation (U45). A clean end leaves `failure` nil. The caller
        /// owns `capture` and may poll it while the stream is still open.
        func watchStreamOutcome(
            resumeCursor: WikiAPIJobEventCursor?, bearer: String,
            into capture: StreamCapture
        ) async throws {
            _ = try await stub.watchJobs(
                request: ClientRequest(
                    message: WikiAPIWatchJobsRequest.with {
                        $0.wikiID = .with {
                            $0.value = WikiApiConformanceListingTests.fixtureWikiID
                        }
                        if let resumeCursor { $0.resumeCursor = resumeCursor }
                    },
                    metadata: Self.authorization(bearer)),
                options: Self.callOptions()
            ) { response in
                do {
                    for try await event in response.messages {
                        capture.append(event)
                    }
                } catch let error as RPCError {
                    capture.fail(error)
                }
                return capture.messages
            }
        }
    }

    // MARK: - Failure assertions

    private static func requireDetail(
        _ error: any Error, code: GRPCCore.RPCError.Code, reason: WikiAPIReason,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> WikiAPIErrorDetail {
        guard let rpcError = error as? RPCError else {
            Issue.record(
                "expected an RPCError, got \(type(of: error))", sourceLocation: sourceLocation)
            throw error
        }
        #expect(rpcError.code == code, "gRPC status \(rpcError.code), wanted \(code)",
                sourceLocation: sourceLocation)
        guard let status = try rpcError.unpackGoogleRPCStatus() else {
            Issue.record("RPC error carried no rich status", sourceLocation: sourceLocation)
            throw WikiApiFailure(code: .internalError, reason: .unspecified, message: "no status")
        }
        var details: [WikiAPIErrorDetail] = []
        for detail in status.details {
            if let any = detail.any {
                details.append(try WikiAPIErrorDetail(unpackingAny: any))
            }
        }
        #expect(details.count == 1, "expected exactly one typed detail, got \(details.count)",
                sourceLocation: sourceLocation)
        guard let detail = details.first else {
            throw WikiApiFailure(code: .internalError, reason: .unspecified, message: "no detail")
        }
        #expect(detail.reason == reason, "reason \(detail.reason), wanted \(reason)",
                sourceLocation: sourceLocation)
        return detail
    }

    // MARK: - Submission helper

    /// Submit `count` inline jobs, returning their ids newest-submission
    /// first is NOT guaranteed (same-millisecond acceptances order by id) —
    /// the tests read the listing's own order.
    private func submitJobs(
        _ count: Int, prefix: String, client: ListingClient, bearer: String
    ) async throws -> [String] {
        var ids: [String] = []
        for index in 0 ..< count {
            let reply = try await client.submitInline(
                submissionID: String(
                    format: "01JLIST%@%02d", prefix, index),
                data: Self.inlineBytes, bearer: bearer)
            ids.append(reply.job.jobID.value)
        }
        return ids
    }

    // MARK: - U24: three pages while a job changes; the watch delivers it

    @Test("U24 list three pages of jobs while one job changes between pages — the watch from snapshot_cursor delivers the change")
    func threePageListingChangeDeliveredBySnapshotWatch() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try ListingClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "listing-u24")

        let submitted = try await submitJobs(
            5, prefix: "A", client: client, bearer: bearer)

        // Page 1 of a three-page listing (page_size 2): every page carries
        // the listing's snapshot cursor, identical on all pages. The first
        // submission sorts last (oldest acceptance), so its row lands on
        // the final page.
        let page1 = try await client.listJobs(pageSize: 2, bearer: bearer)
        #expect(page1.jobs.count == 2)
        #expect(page1.hasSnapshotCursor)
        #expect(page1.hasNextPageCursor)
        let snapshot = page1.snapshotCursor

        // One job changes BETWEEN pages: a real store state write, fed to
        // the hub by the post-commit observer — after page 1's snapshot.
        let changedID = submitted[0]
        let changedItem = try #require(
            try harness.queueStore.item(forJobID: JobID(rawValue: changedID)))
        try harness.queueStore.markRunning(
            id: changedItem.id, providerID: ProviderID(rawValue: "fixture-engine"))

        let page2 = try await client.listJobs(
            pageSize: 2, cursor: page1.nextPageCursor, bearer: bearer)
        let page3 = try await client.listJobs(
            pageSize: 2, cursor: page2.nextPageCursor, bearer: bearer)
        #expect(page2.jobs.count == 2)
        #expect(page3.jobs.count == 1)
        #expect(page3.jobs[0].jobID.value == changedID)
        // Identical on all pages of the listing (contract § ListJobs).
        #expect(page2.snapshotCursor.epoch == snapshot.epoch)
        #expect(page2.snapshotCursor.sequence == snapshot.sequence)
        #expect(page3.snapshotCursor.epoch == snapshot.epoch)
        #expect(page3.snapshotCursor.sequence == snapshot.sequence)
        #expect(!page3.hasNextPageCursor)

        // The watch from the snapshot cursor delivers the mid-listing
        // change, once, after the cursor.
        let events = try await client.watchEvents(
            resumeCursor: snapshot, count: 1, bearer: bearer)
        #expect(events.count == 1)
        #expect(events[0].jobID.value == changedID)
        #expect(events[0].cursor.sequence > snapshot.sequence)
        #expect(events[0].cursor.epoch == snapshot.epoch)
    }

    // MARK: - U40: a change between the snapshot and the first page

    @Test("U40 change a job between the snapshot cursor and the first page — the watch from snapshot_cursor delivers the change")
    func changeInSnapshotWindowDeliveredByWatch() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try ListingClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "listing-u40")

        let submitted = try await submitJobs(
            2, prefix: "B", client: client, bearer: bearer)
        let windowJob = submitted[0]
        let windowItem = try #require(
            try harness.queueStore.item(forJobID: JobID(rawValue: windowJob)))

        // The snapshot→first-page window: the hub's test seam performs a
        // REAL store state write after the listing takes its snapshot and
        // before it reads its first page. The write's failure (if any)
        // stays visible for the assertion below.
        let outcome = SeamWriteOutcome()
        harness.jobEventHub?.setListSnapshotHook { [queueStore = harness.queueStore] in
            do {
                try queueStore.markRunning(
                    id: windowItem.id, providerID: ProviderID(rawValue: "fixture-engine"))
            } catch {
                outcome.record(error)
            }
        }
        defer { harness.jobEventHub?.setListSnapshotHook(nil) }

        // A multi-page listing, so the reply's snapshot cursor is the one
        // the first page bound to its cursor (taken before the window).
        let page1 = try await client.listJobs(pageSize: 1, bearer: bearer)
        try #require(outcome.error == nil, "the snapshot-window write failed")
        #expect(page1.hasSnapshotCursor)
        let snapshot = page1.snapshotCursor

        let page2 = try await client.listJobs(
            pageSize: 1, cursor: page1.nextPageCursor, bearer: bearer)
        // The change happened between the snapshot and the first page; the
        // binding keeps every page's cursor identical to the first page's.
        #expect(page2.snapshotCursor.sequence == snapshot.sequence)
        #expect(page2.snapshotCursor.epoch == snapshot.epoch)

        // The watch from the snapshot cursor delivers the change the
        // window carried (contract § Events: no change falls between the
        // listing and the replay).
        let events = try await client.watchEvents(
            resumeCursor: snapshot, count: 1, bearer: bearer)
        #expect(events.count == 1)
        #expect(events[0].jobID.value == windowJob)
        #expect(events[0].cursor.sequence > snapshot.sequence)
    }

    // MARK: - U41: a server without job_watch

    @Test("U41 list jobs on a server without job_watch — no snapshot_cursor, and polling converges on every retained job's current state")
    func hubLessServerListsAndPollingConverges() async throws {
        let harness = try await Harness.make(withJobWatch: false)
        defer { Task { await harness.stop() } }
        let client = try ListingClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "listing-u41")

        let submitted = try await submitJobs(
            3, prefix: "C", client: client, bearer: bearer)

        // The mount advertises no job_watch.
        let capabilities = try await client.getCapabilities(bearer: bearer)
        #expect(!capabilities.features.contains("job_watch"))

        // No snapshot cursor on the first page…
        let firstPoll = try await client.listJobs(pageSize: 2, bearer: bearer)
        #expect(firstPoll.jobs.count == 2)
        #expect(!firstPoll.hasSnapshotCursor)
        // …nor on the continuation page.
        let secondPoll = try await client.listJobs(
            pageSize: 2, cursor: firstPoll.nextPageCursor, bearer: bearer)
        #expect(secondPoll.jobs.count == 1)
        #expect(!secondPoll.hasSnapshotCursor)

        // WatchJobs fails typed UNIMPLEMENTED (contract § Events).
        do {
            _ = try await client.watchEvents(resumeCursor: nil, count: 1, bearer: bearer)
            Issue.record("WatchJobs on a hub-less server must fail")
        } catch {
            _ = try Self.requireDetail(
                error, code: .unimplemented, reason: .notImplemented)
        }

        // Polling converges on every retained job's current state. The
        // intermediate states between two polls may go unseen.
        let converged = try await client.listJobs(bearer: bearer)
        #expect(Set(converged.jobs.map(\.jobID.value)) == Set(submitted))
        for row in converged.jobs where row.jobID.value == submitted[0] {
            #expect(row.state == .queued)
        }
        let polled = try #require(
            try harness.queueStore.item(forJobID: JobID(rawValue: submitted[0])))
        try harness.queueStore.markRunning(
            id: polled.id, providerID: ProviderID(rawValue: "fixture-engine"))
        try harness.queueStore.markFailed(id: polled.id, error: "poll convergence")

        let finalPoll = try await client.listJobs(bearer: bearer)
        for row in finalPoll.jobs {
            if row.jobID.value == submitted[0] {
                #expect(row.state == .failed)
            } else {
                #expect(row.state == .queued)
            }
        }
    }

    // MARK: - U42: convergence across pages and polls

    @Test("U42 a job changes state between two pages and between two polls — the client converges on its current state")
    func stateChangeBetweenPagesAndPollsConverges() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try ListingClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "listing-u42")

        let submitted = try await submitJobs(
            2, prefix: "D", client: client, bearer: bearer)
        let changedID = submitted[0]
        let changedItem = try #require(
            try harness.queueStore.item(forJobID: JobID(rawValue: changedID)))

        // Two pages; the job changes between them.
        let page1 = try await client.listJobs(pageSize: 1, bearer: bearer)
        #expect(page1.jobs.count == 1)
        try harness.queueStore.markRunning(
            id: changedItem.id, providerID: ProviderID(rawValue: "fixture-engine"))
        let page2 = try await client.listJobs(
            pageSize: 1, cursor: page1.nextPageCursor, bearer: bearer)
        #expect(page2.jobs.count == 1)
        // The live keyset pages cover every job once across the two pages.
        let listed = Set(page1.jobs.map(\.jobID.value))
            .union(page2.jobs.map(\.jobID.value))
        #expect(listed == Set(submitted))

        // Two polls; the second converges on the job's current state. The
        // RUNNING intermediate between the two polls may go unseen.
        try harness.queueStore.markFailed(id: changedItem.id, error: "u42 convergence")
        let finalPoll = try await client.listJobs(bearer: bearer)
        let row = try #require(
            finalPoll.jobs.first { $0.jobID.value == changedID })
        #expect(row.state == .failed)
        let direct = try await client.getJobReply(jobID: changedID, bearer: bearer)
        #expect(direct.job.state == row.state)
    }

    // MARK: - U45: one message, then a typed failure

    @Test("U45 a stream delivers one message, then fails — the message is delivered, then the final status with its detail")
    func streamDeliversOneMessageThenTypedFailure() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try ListingClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "listing-u45")

        let submitted = try await submitJobs(
            1, prefix: "E", client: client, bearer: bearer)
        let jobID = submitted[0]
        let item = try #require(try harness.queueStore.item(forJobID: JobID(rawValue: jobID)))

        // Subscribe at the end of the log: the collector first, so the
        // server-side registration lands before any live append. The test
        // owns the capture and waits on the FIRST delivery before the
        // second append — otherwise both appends could land in one batch.
        let capture = StreamCapture()
        let collector = Task {
            try await client.watchStreamOutcome(
                resumeCursor: nil, bearer: bearer, into: capture)
        }
        try await harness.awaitRegistrations(count: 1, wikiID: Self.fixtureWikiID)
        harness.jobEventHub?.armStreamFailureAfterNextDelivery(wikiID: Self.fixtureWikiID)

        // First live append: ONE message delivered.
        try harness.queueStore.markRunning(
            id: item.id, providerID: ProviderID(rawValue: "fixture-engine"))
        let delivered = try await capture.waitForMessageCount(1)
        #expect(delivered, "the stream's first message did not arrive in time")

        // Second live append: the stream fails typed mid-stream.
        try harness.queueStore.markFailed(id: item.id, error: "u45 stream failure")

        _ = try await collector.value
        #expect(capture.messages.count == 1)
        #expect(capture.messages[0].jobID.value == jobID)
        let failure = try #require(capture.failure, "the stream must fail after its one message")
        _ = try Self.requireDetail(
            failure, code: .failedPrecondition, reason: .resyncRequired)
    }

    // MARK: - U51: the size-bound page ender

    @Test("U51 a list whose next row would exceed the message bound — the page ends before that row and the cursor advances")
    func pageEndsBeforeOversizedRowAndCursorAdvances() async throws {
        // A 256-byte page budget: one ~250-byte job row fits, a second
        // cannot — every page holds one row and the cursor advances past
        // exactly the row returned.
        let harness = try await Harness.make(listMessageBudget: 256)
        defer { Task { await harness.stop() } }
        let client = try ListingClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "listing-u51")

        let submitted = try await submitJobs(
            3, prefix: "F", client: client, bearer: bearer)

        let page1 = try await client.listJobs(pageSize: 50, bearer: bearer)
        // The page ended before the oversized row, below page_size.
        #expect(page1.jobs.count == 1)
        #expect(page1.hasNextPageCursor)
        // The cursor advances past exactly the row returned.
        let page2 = try await client.listJobs(
            pageSize: 50, cursor: page1.nextPageCursor, bearer: bearer)
        #expect(page2.jobs.count == 1)
        #expect(page2.jobs[0].jobID.value != page1.jobs[0].jobID.value)
        let seen = Set(page1.jobs.map(\.jobID.value))
            .union(page2.jobs.map(\.jobID.value))
        #expect(seen.count == 2)
        // The last row is a page of its own and ends the listing.
        let page3 = try await client.listJobs(
            pageSize: 50, cursor: page2.nextPageCursor, bearer: bearer)
        #expect(page3.jobs.count == 1)
        #expect(!page3.hasNextPageCursor)
        let allSeen = seen.union(page3.jobs.map(\.jobID.value))
        #expect(allSeen == Set(submitted))

        // If even the FIRST row of a page cannot fit, the list fails
        // REASON_TOO_LARGE — it never makes no progress.
        let tinyHarness = try await Harness.make(listMessageBudget: 64)
        defer { Task { await tinyHarness.stop() } }
        let tinyClient = try ListingClient(socketPath: tinyHarness.listener.socketPath)
        defer { tinyClient.close() }
        let tinyBearer = try tinyHarness.validBearer(connectionID: "listing-u51-large")
        _ = try await tinyClient.submitInline(
            submissionID: "01JLISTG00", data: Self.inlineBytes, bearer: tinyBearer)
        do {
            _ = try await tinyClient.listJobs(pageSize: 50, bearer: tinyBearer)
            Issue.record("a first row above the budget must fail the list")
        } catch {
            _ = try Self.requireDetail(
                error, code: .resourceExhausted, reason: .tooLarge)
        }
    }

    @Test("U51 ListJobChanges pages end before a publication row that would exceed the bound, never splitting a publication")
    func changesPageEndsBeforeOversizedPublicationRow() async throws {
        let harness = try await Harness.make(listMessageBudget: 120)
        defer { Task { await harness.stop() } }
        let client = try ListingClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "listing-u51-changes")

        let submitted = try await submitJobs(
            1, prefix: "H", client: client, bearer: bearer)
        let jobID = submitted[0]

        // Two publication ROWS: the first (one page change, ~74 bytes)
        // fits the 120-byte budget; the second (three page changes) does
        // not — the page unit is a whole publication and is never split.
        let pageA = PageID(rawValue: ULID.generate())
        let pageB = PageID(rawValue: ULID.generate())
        let pageC = PageID(rawValue: ULID.generate())
        try harness.queueStore.recordJobPublication(
            jobID: JobID(rawValue: jobID), changes: [.page(pageID: pageA, versionID: nil)])
        try harness.queueStore.recordJobPublication(
            jobID: JobID(rawValue: jobID), changes: [
                .page(pageID: pageB, versionID: nil),
                .page(pageID: pageC, versionID: nil),
                .index(version: 3),
            ])

        let page1 = try await client.listJobChanges(
            jobID, pageSize: 10, bearer: bearer)
        // The first publication's one change served; the oversized row
        // ended the page.
        #expect(page1.changes.count == 1)
        #expect(page1.hasNextPageCursor)

        // The next page's first row cannot fit at all: REASON_TOO_LARGE.
        do {
            _ = try await client.listJobChanges(
                jobID, pageSize: 10, cursor: page1.nextPageCursor, bearer: bearer)
            Issue.record("an oversized first publication row must fail the list")
        } catch {
            _ = try Self.requireDetail(
                error, code: .resourceExhausted, reason: .tooLarge)
        }
    }

    // MARK: - U25: reading an index version after a later publication

    @Test("U25 read an index version after a later publication — the text of the reported version, unchanged across chunks")
    func indexVersionReadStaysStableAcrossChunks() async throws {
        let harness = try await Harness.make()
        defer { Task { await harness.stop() } }
        let client = try ListingClient(socketPath: harness.listener.socketPath)
        defer { client.close() }
        let bearer = try harness.validBearer(connectionID: "listing-u25")
        guard let wikiStore = harness.wikiStore else {
            Issue.record("the harness carries no wiki store")
            return
        }

        // Two index publications: the first commits version one, the later
        // one commits the version the store reports next (the store's own
        // index-commit write bumps the singleton's version).
        let supersededBody = "Index body one.\n- entry\n"
        let publishedBody = "Index body two.\n- entry\n- later entry\n"
        try wikiStore.updateWikiIndex(body: supersededBody)
        let supersededVersion = try wikiStore.getWikiIndex().version
        try wikiStore.updateWikiIndex(body: publishedBody)
        let current = try wikiStore.getWikiIndex()
        let reportedVersion = current.version
        #expect(reportedVersion == supersededVersion + 1)

        // The reported version's text, read in chunks: every chunk's bytes
        // and offsets line up, and content ends at total_size.
        let reported = Int64(reportedVersion)
        let total = UInt64(publishedBody.utf8.count)
        var collected = Data()
        var offset: UInt64 = 0
        while offset < total {
            let chunk = try await client.readIndexVersion(
                version: reported, offset: offset, limit: 8, bearer: bearer)
            #expect(chunk.totalSize == total)
            #expect(chunk.nextOffset == min(offset + 8, total))
            collected.append(chunk.data)
            offset = chunk.nextOffset
        }
        #expect(collected == Data(publishedBody.utf8))
        // offset == totalSize reads the (empty) end.
        let tail = try await client.readIndexVersion(
            version: reported, offset: total, limit: 8, bearer: bearer)
        #expect(tail.data.isEmpty)
        #expect(tail.nextOffset == total)

        // A superseded version is the typed CONTENT_NOT_FOUND: the store's
        // wiki index is a singleton, so no earlier body is retained to
        // serve (the gap this build's index-version reads carry).
        do {
            _ = try await client.readIndexVersion(
                version: Int64(supersededVersion), offset: 0, limit: 8, bearer: bearer)
            Issue.record("a superseded index version must fail typed")
        } catch {
            _ = try Self.requireDetail(
                error, code: .notFound, reason: .contentNotFound)
        }
    }
}
