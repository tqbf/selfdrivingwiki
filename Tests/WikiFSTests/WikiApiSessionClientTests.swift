#if os(macOS)
import CryptoKit
import Foundation
import GRPCCore
import Testing
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiAPIContract
import WikiAPIGRPC
@testable import WikiCtlCore
import WikiFSCore
import WikiFSTypes
import wikid

/// Behavioral contract of the app's typed `wiki.api.v1` session client
/// (the adoption vehicle of `plans/single-application-api.md` Phase 2
/// item 4): the client shares the app–daemon session's connection and
/// bearer, sends the typed request fields, decodes the wire replies, and
/// maps the contract's single `ErrorDetail` onto the app's
/// `AppDaemonFailure` vocabulary — including the identifier context the
/// store executor's error contract defines for not-found reads.
///
/// The suite drives the client against the real daemon listener (both
/// services on one socket, the production wiring shape), with the read
/// seams recording what the client's requests decoded into.
@Suite("WikiApi session client", .serialized, .timeLimit(.minutes(4)))
struct WikiApiSessionClientTests {

    // MARK: - Fixture

    static let fixtureWikiID = "01HZY4WXQ8PJ7RKP3GV9X8QW2T"
    static let fixturePageID = "01JAAXQ8PJ7RKP3GV9X8QW2T00"
    static let fixtureSourceID = "01JAAXQ8PJ7RKP3GV9X8QW2T22"
    static let fixtureUnknownID = "01JAAXQ8PJ7RKP3GV9X8QW2T99"
    static let fixtureHeadVersionID = "01JAAXQ8PJ7RKP3GV9X8QW2T33"
    static let fixturePageBody = "Fixture page body, served through ReadContent."
    static let fixtureDate = Date(timeIntervalSince1970: 1_700_000_000)

    /// Records the decoded requests the read seams receive, so tests can
    /// assert the fields the client put on the wire.
    private final class ReadRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var pages: [AppDaemonGetPageRequest] = []
        private var pageListings: [AppDaemonListPagesRequest] = []

        func recordPage(_ request: AppDaemonGetPageRequest) {
            lock.withLock { pages.append(request) }
        }

        func recordPageListing(_ request: AppDaemonListPagesRequest) {
            lock.withLock { pageListings.append(request) }
        }

        var recordedPages: [AppDaemonGetPageRequest] {
            lock.withLock { pages }
        }

        var recordedPageListings: [AppDaemonListPagesRequest] {
            lock.withLock { pageListings }
        }
    }

    /// Records the bytes the jobs engine's `createSource` seam receives,
    /// so the real-path submission test can assert the job pipeline got
    /// exactly the uploaded content — the daemon hands the sealed upload's
    /// verified bytes to that seam.
    private final class SourceRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [Data] = []

        func record(_ bytes: Data) {
            lock.withLock { recorded.append(bytes) }
        }

        var all: [Data] {
            lock.withLock { recorded }
        }
    }

    /// The read seams this suite drives: the fixture wiki's data, with a
    /// recorder watching the page reads.
    private static func fixtureReads(recorder: ReadRecorder) -> WikiApiServiceProvider.Reads {
        .init(
            listWikis: { _ in
                AppDaemonListWikisReply.with {
                    $0.wikis = [AppDaemonWikiDescriptor.with {
                        $0.id = AppDaemonWikiId.with { $0.value = fixtureWikiID }
                        $0.displayName = "Fixture Wiki"
                        $0.createdAt = .init(date: fixtureDate)
                        $0.lastUsedAt = .init(date: fixtureDate.addingTimeInterval(60))
                        $0.homePageID = AppDaemonPageId.with { $0.value = fixturePageID }
                    }]
                }
            },
            getPage: { _, request in
                recorder.recordPage(request)
                guard request.wikiID.value == fixtureWikiID,
                      request.pageID.value == fixturePageID else {
                    return WikiApiServiceProvider.PageRead(
                        reply: AppDaemonGetPageReply(), headVersionID: nil)
                }
                return WikiApiServiceProvider.PageRead(
                    reply: .with {
                        $0.page = .with {
                            $0.pageID = AppDaemonPageId.with { $0.value = fixturePageID }
                            $0.title = "Fixture Page"
                            $0.slug = "fixture-page"
                            $0.body = fixturePageBody
                            $0.version = 3
                            $0.createdBy = "fixture-agent"
                            $0.lastEditedBy = "fixture-editor"
                            $0.createdAt = .init(date: fixtureDate)
                            $0.updatedAt = .init(date: fixtureDate)
                        }
                    },
                    headVersionID: fixtureHeadVersionID)
            },
            listPages: { _, request in
                recorder.recordPageListing(request)
                guard request.wikiID.value == fixtureWikiID else {
                    throw AppDaemonFailure(code: .wikiNotFound, message: "wiki not found")
                }
                return .with {
                    $0.pages = [
                        .with {
                            $0.pageID = AppDaemonPageId.with { $0.value = fixturePageID }
                            $0.title = "Fixture Page"
                            $0.createdAt = .init(date: fixtureDate)
                            $0.updatedAt = .init(date: fixtureDate)
                        },
                    ]
                }
            },
            getSource: { _, wikiID, sourceID in
                guard wikiID == fixtureWikiID, sourceID == fixtureSourceID else { return nil }
                return .init(
                    displayName: "Fixture Source",
                    mediaType: "application/pdf",
                    byteSize: 128,
                    createdAt: fixtureDate)
            },
            readContent: { _, wikiID, target in
                switch target {
                case .pageBody(let pageID, let versionID)
                    where pageID == fixturePageID && wikiID == fixtureWikiID
                        && (versionID == nil || versionID == fixtureHeadVersionID):
                    let bytes = Data(fixturePageBody.utf8)
                    return .init(data: bytes, totalSize: UInt64(bytes.count))
                default:
                    return nil
                }
            })
    }

    // MARK: - Harness

    /// One listener serving BOTH services over a private temp container
    /// (D3), one session store — exactly the production wiring shape.
    private struct Harness {
        let container: URL
        let listener: DaemonGRPCListener
        let store: DaemonSessionStore
        /// The real queue store behind the wired jobs seam; nil on the
        /// read-only fixture.
        let queueStore: QueueStore?
        /// What the jobs engine's createSource seam received.
        let sources: SourceRecorder?

        static func make(recorder: ReadRecorder) async throws -> Harness {
            try await make(recorder: recorder, wiringJobs: false)
        }

        /// `wiringJobs` mounts the REAL upload sessions and job operations
        /// (the submission path's server side) against a real QueueStore —
        /// the conformance harness's shape — so upload and submission
        /// tests run the production paths, not fixture stubs.
        static func make(recorder: ReadRecorder, wiringJobs: Bool) async throws -> Harness {
            let suffix = String(format: "%08llx", UInt64.random(in: 0 ..< UInt64.max))
            let base = URL(fileURLWithPath: "/tmp/wg-wikiapi-client-\(suffix)", isDirectory: true)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let store = DaemonSessionStore()
            let hub = DaemonRegistryEventHub()

            var queueStore: QueueStore?
            var sources: SourceRecorder?
            var uploads: WikiApiServiceProvider.Uploads = .unwired("Uploads")
            var jobs: WikiApiServiceProvider.Jobs = .unwired("Jobs")
            if wiringJobs {
                let queue = try QueueStore(
                    databaseURL: base.appendingPathComponent("queue.sqlite", isDirectory: false))
                let uploadSessions = WikiApiUploadSessions()
                let sourceRecorder = SourceRecorder()
                let engine = WikiApiJobEngine(
                    enqueue: { _, request, dedupeKey in
                        // The Phase 1 enqueue path: the store creates the
                        // QUEUED job row and links queue_items.job_id in
                        // one call.
                        try queue.enqueue(QueueItemRequest(
                            queue: request.queue, wikiID: request.wikiID,
                            payload: request.payload, dedupeKey: dedupeKey,
                            retryOfJobID: request.retryOfJobID)).id
                    },
                    cancel: { _, itemID in
                        try queue.markCancelled(id: itemID)
                    },
                    retry: { _, itemID in
                        try queue.retryItem(id: itemID)
                    },
                    createSource: { _, command in
                        sourceRecorder.record(command.bytes)
                        return SourceID(rawValue: ULID.generate())
                    })
                queueStore = queue
                sources = sourceRecorder
                uploads = .sessions(uploadSessions)
                jobs = WikiApiJobOperations.jobs(
                    queueStore: queue, uploadSessions: uploadSessions, engine: engine)
            }

            let provider = AppDaemonServiceProvider(
                store: store,
                hub: hub,
                handlers: .init(listWikis: { AppDaemonListWikisReply() }))
            let wikiAPI = WikiApiServiceProvider(
                authorizer: WikiApiAuthorizer(store: store),
                principal: { _ in WikiApiServiceProvider.Principal(login: NSUserName()) },
                reads: fixtureReads(recorder: recorder),
                // The production socket wiring names the session store's
                // per-process instance (DaemonGRPCAdmissionCoordinator).
                serverInstanceID: store.daemonInstanceID,
                uploads: uploads,
                jobs: jobs)
            let listener = try DaemonGRPCListener(
                containerDirectory: base,
                provider: provider,
                wikiAPIProvider: wikiAPI,
                onShutdown: { store.revokeAll(); hub.closeAll() })
            try listener.start()
            try await listener.waitUntilServing(timeout: .seconds(10))
            return Harness(
                container: base, listener: listener, store: store,
                queueStore: queueStore, sources: sources)
        }

        /// Mint one admitted session and the clients on top of it: the
        /// app–daemon bootstrap (the same path the app runs) and the
        /// wiki.api.v1 session client sharing its connection and bearer.
        func makeClients(connectionID: String) async throws
            -> (session: AppDaemonSessionClient, wikiAPI: WikiApiSessionClient) {
            guard let offer = store.admissionOffer(
                socketPath: listener.socketPath, connectionID: connectionID)
            else {
                throw WikiApiFailure(
                    code: .unavailable, reason: .unavailable, message: "admission refused")
            }
            let admission = AppDaemonAdmission(
                socketPath: offer.socketPath,
                bootstrapCredentialHex: offer.bootstrapCredentialHex,
                daemonInstanceID: offer.daemonInstanceID,
                expiresAt: offer.expiresAt)
            let session = try AppDaemonSessionClient(admission: admission)
            try await session.bootstrap()
            return (session, WikiApiSessionClient(session: session))
        }

        func stop(session: AppDaemonSessionClient) async {
            session.close()
            await listener.stop()
            // Test-container cleanup is best-effort; a failure leaves a
            // temp dir for the next run's OS cleanup and cannot fail an
            // assertion.
            // swiftlint:disable:next silent_try_optional
            try? FileManager.default.removeItem(at: container)
        }
    }

    private func withClients(
        connectionID: String,
        _ body: (WikiApiSessionClient, ReadRecorder) async throws -> Void
    ) async throws {
        let recorder = ReadRecorder()
        let harness = try await Harness.make(recorder: recorder)
        let (session, wikiAPI) = try await harness.makeClients(connectionID: connectionID)
        do {
            try await body(wikiAPI, recorder)
        } catch {
            await harness.stop(session: session)
            throw error
        }
        await harness.stop(session: session)
    }

    /// The upload-adoption variant: the harness wires the REAL upload
    /// sessions and job operations, and the body gets the session client
    /// (for the queue command client) and the queue store (for job-count
    /// assertions) beside the wiki.api.v1 client.
    private func withUploadClients(
        connectionID: String,
        _ body: (WikiApiSessionClient, AppDaemonSessionClient, QueueStore, SourceRecorder)
            async throws -> Void
    ) async throws {
        let harness = try await Harness.make(recorder: ReadRecorder(), wiringJobs: true)
        let (session, wikiAPI) = try await harness.makeClients(connectionID: connectionID)
        do {
            try await body(
                wikiAPI, session, harness.queueStore!, harness.sources!)
        } catch {
            await harness.stop(session: session)
            throw error
        }
        await harness.stop(session: session)
    }

    // MARK: - GetPage

    @Test("getPage sends the typed ids and decodes the page")
    func getPageDecodesTheWirePage() async throws {
        try await withClients(connectionID: "get-page") { wikiAPI, recorder in
            let reply = try await wikiAPI.getPage(
                wikiID: WikiID(rawValue: Self.fixtureWikiID),
                pageID: PageID(rawValue: Self.fixturePageID))

            // The request fields the client sent decoded into the seam's
            // app–daemon-shaped request unchanged.
            let seen = recorder.recordedPages
            #expect(seen.count == 1)
            #expect(seen.first?.wikiID.value == Self.fixtureWikiID)
            #expect(seen.first?.pageID.value == Self.fixturePageID)

            // The decoded reply model: the resolved head version id names
            // the exact version on the page AND its content reference, and
            // the authorship rides along.
            let page = reply.page
            #expect(page.pageID.value == Self.fixturePageID)
            #expect(page.title == "Fixture Page")
            #expect(page.slug == "fixture-page")
            #expect(page.versionNumber == 3)
            #expect(page.versionID.value == Self.fixtureHeadVersionID)
            #expect(page.createdBy == "fixture-agent")
            #expect(page.lastEditedBy == "fixture-editor")
            #expect(page.createdAt.date == Self.fixtureDate)
            #expect(page.updatedAt.date == Self.fixtureDate)
            guard case .pageVersion(let reference) = page.content.reference else {
                Issue.record("GetPage reply carried no pageVersion content reference")
                return
            }
            #expect(reference.pageID.value == Self.fixturePageID)
            #expect(reference.versionID.value == Self.fixtureHeadVersionID)
        }
    }

    @Test("getPage not-found maps to the store surface with identifier context")
    func getPageNotFoundCarriesIdentifierContext() async throws {
        try await withClients(connectionID: "get-page-missing") { wikiAPI, _ in
            do {
                _ = try await wikiAPI.getPage(
                    wikiID: WikiID(rawValue: Self.fixtureWikiID),
                    pageID: PageID(rawValue: Self.fixtureUnknownID))
                Issue.record("getPage of an unknown page must fail")
            } catch let failure as AppDaemonFailure {
                // Identical to the app–daemon path's typed surface.
                #expect(failure.code == .pageNotFound)
                #expect(failure.storeError == .notFound(Self.fixtureUnknownID))
            }
        }
    }

    // MARK: - ListPages

    @Test("listPages passes the cursor and sort, and decodes rows")
    func listPagesPassesCursorAndDecodesRows() async throws {
        try await withClients(connectionID: "list-pages") { wikiAPI, recorder in
            let reply = try await wikiAPI.listPages(
                wikiID: WikiID(rawValue: Self.fixtureWikiID),
                pageCursor: "cursor-1",
                sortBy: .titleAz)

            let seen = recorder.recordedPageListings
            #expect(seen.count == 1)
            #expect(seen.first?.wikiID.value == Self.fixtureWikiID)
            #expect(seen.first?.continuationToken == "cursor-1")
            // The sort reaches the store read as its matching order.
            #expect(seen.first?.sortOrder == .title)

            #expect(reply.pages.count == 1)
            #expect(reply.pages.first?.pageID.value == Self.fixturePageID)
            #expect(reply.pages.first?.title == "Fixture Page")
            #expect(reply.pages.first?.updatedAt.date == Self.fixtureDate)
            #expect(reply.pages.first?.createdAt.date == Self.fixtureDate)
            // The fixture serves the whole listing in one page, so the
            // reply is the last page: cursor absence means the end.
            #expect(!reply.hasNextPageCursor)
        }
    }

    @Test("listPages of an unknown wiki maps wikiNotFound through the wire")
    func listPagesUnknownWikiMapsWikiNotFound() async throws {
        try await withClients(connectionID: "list-pages-missing") { wikiAPI, _ in
            do {
                _ = try await wikiAPI.listPages(
                    wikiID: WikiID(rawValue: Self.fixtureUnknownID))
                Issue.record("listPages of an unknown wiki must fail")
            } catch let failure as AppDaemonFailure {
                // Seam threw AppDaemonFailure(.wikiNotFound); the provider
                // translated it to NOT_FOUND + REASON_WIKI_NOT_FOUND; the
                // client maps that back to the same typed family.
                #expect(failure.code == .wikiNotFound)
            }
        }
    }

    // MARK: - ListWikis

    @Test("listWikis decodes the registry page")
    func listWikisDecodesTheRegistry() async throws {
        try await withClients(connectionID: "list-wikis") { wikiAPI, _ in
            let reply = try await wikiAPI.listWikis()
            #expect(reply.wikis.count == 1)
            #expect(reply.wikis.first?.wikiID.value == Self.fixtureWikiID)
            #expect(reply.wikis.first?.displayName == "Fixture Wiki")
            #expect(reply.wikis.first?.createdAt.date == Self.fixtureDate)
            #expect(reply.wikis.first?.lastUsedAt.date == Self.fixtureDate.addingTimeInterval(60))
            #expect(reply.wikis.first?.homePageID.value == Self.fixturePageID)
            #expect(!reply.hasNextPageCursor)
        }
    }

    // MARK: - GetSource

    @Test("getSource decodes the record and maps sourceNotFound")
    func getSourceDecodesAndMapsNotFound() async throws {
        try await withClients(connectionID: "get-source") { wikiAPI, _ in
            let reply = try await wikiAPI.getSource(
                wikiID: WikiID(rawValue: Self.fixtureWikiID),
                sourceID: SourceID(rawValue: Self.fixtureSourceID))
            #expect(reply.source.sourceID.value == Self.fixtureSourceID)
            #expect(reply.source.displayName == "Fixture Source")
            #expect(reply.source.mediaType == "application/pdf")

            do {
                _ = try await wikiAPI.getSource(
                    wikiID: WikiID(rawValue: Self.fixtureWikiID),
                    sourceID: SourceID(rawValue: Self.fixtureUnknownID))
                Issue.record("getSource of an unknown source must fail")
            } catch let failure as AppDaemonFailure {
                #expect(failure.code == .sourceNotFound)
                #expect(failure.storeError == .sourceNotFound(Self.fixtureUnknownID))
            }
        }
    }

    // MARK: - ReadContent

    @Test("readContent decodes bytes, offsets, and the total size")
    func readContentDecodesBytesAndOffsets() async throws {
        try await withClients(connectionID: "read-content") { wikiAPI, _ in
            let expected = Data(Self.fixturePageBody.utf8)
            let reply = try await wikiAPI.readContent(
                wikiID: WikiID(rawValue: Self.fixtureWikiID),
                reference: .pageVersion(.with {
                    $0.pageID = .with { $0.value = Self.fixturePageID }
                }),
                offset: 0,
                limit: 1024)
            #expect(reply.data == expected)
            #expect(reply.totalSize == UInt64(expected.count))
            #expect(reply.nextOffset == UInt64(expected.count), "a full read ends at total_size")

            // A bounded slice at an offset.
            let tail = try await wikiAPI.readContent(
                wikiID: WikiID(rawValue: Self.fixtureWikiID),
                reference: .pageVersion(.with {
                    $0.pageID = .with { $0.value = Self.fixturePageID }
                }),
                offset: 8,
                limit: 1024)
            #expect(tail.data == expected.subdata(in: 8 ..< expected.count))
            #expect(tail.nextOffset == UInt64(expected.count))
        }
    }

    // MARK: - Upload session (the app's upload adoption)

    @Test("beginUpload is idempotent on the same request id and metadata")
    func beginUploadReplaysTheSameUpload() async throws {
        try await withUploadClients(connectionID: "begin-idempotent") { wikiAPI, _, _, _ in
            let wikiID = WikiID(rawValue: Self.fixtureWikiID)
            let first = try await wikiAPI.beginUpload(
                wikiID: wikiID, uploadRequestID: "client-begin-1",
                displayName: "fixture.md", mediaType: "text/markdown", totalBytes: 12)
            // The same key with the same metadata returns the SAME
            // unexpired upload: id, expiry, and chunk bound.
            let replay = try await wikiAPI.beginUpload(
                wikiID: wikiID, uploadRequestID: "client-begin-1",
                displayName: "fixture.md", mediaType: "text/markdown", totalBytes: 12)
            #expect(replay.uploadID == first.uploadID)
            #expect(replay.expiresAt.date == first.expiresAt.date)
            #expect(replay.maxChunkBytes == first.maxChunkBytes)

            // Different metadata under the same key is REASON_INVALID_REQUEST.
            do {
                _ = try await wikiAPI.beginUpload(
                    wikiID: wikiID, uploadRequestID: "client-begin-1",
                    displayName: "fixture.md", mediaType: "text/markdown", totalBytes: 13)
                Issue.record("a different total under the same key must fail")
            } catch let failure as AppDaemonFailure {
                #expect(failure.code == .invalidRequest)
            }
        }
    }

    @Test("beginUpload above the server's upload bound is REASON_TOO_LARGE")
    func beginUploadTooLargeSurfacesResourceExhausted() async throws {
        try await withUploadClients(connectionID: "begin-too-large") { wikiAPI, _, _, _ in
            // The bound comes from the capabilities reply — the contract's
            // stated source — which also exercises the session cache.
            let capabilities = try await wikiAPI.capabilities()
            do {
                _ = try await wikiAPI.beginUpload(
                    wikiID: WikiID(rawValue: Self.fixtureWikiID),
                    uploadRequestID: "client-too-large",
                    displayName: "big.bin", mediaType: "application/octet-stream",
                    totalBytes: capabilities.maxUploadBytes + 1)
                Issue.record("a total above max_upload_bytes must fail")
            } catch let failure as AppDaemonFailure {
                // The wire's REASON_TOO_LARGE maps onto the app's
                // resourceExhausted code.
                #expect(failure.code == .resourceExhausted)
            }
        }
    }

    @Test("finishUpload with a wrong digest fails typed and the server discards the upload")
    func finishUploadDigestMismatchFailsAndDiscards() async throws {
        try await withUploadClients(connectionID: "finish-digest") { wikiAPI, _, _, _ in
            let wikiID = WikiID(rawValue: Self.fixtureWikiID)
            let bytes = Data("content whose finish will carry the wrong digest".utf8)
            let begun = try await wikiAPI.beginUpload(
                wikiID: wikiID, uploadRequestID: "client-digest",
                displayName: "fixture.md", mediaType: "text/markdown",
                totalBytes: UInt64(bytes.count))
            let uploadID = UploadID(rawValue: begun.uploadID.value)
            _ = try await wikiAPI.writeUpload(
                wikiID: wikiID, uploadID: uploadID, offset: 0, data: bytes)

            let wrongDigest = Data(SHA256.hash(data: Data("different".utf8)))
            do {
                _ = try await wikiAPI.finishUpload(
                    wikiID: wikiID, uploadID: uploadID, sha256: wrongDigest)
                Issue.record("a digest mismatch must fail")
            } catch let failure as AppDaemonFailure {
                // A contract rejection through the existing unary mapping:
                // the conservative unavailable code, and NOT retryable —
                // the contract's retryable is never permission to replay
                // a write.
                #expect(failure.code == .unavailable)
                #expect(!failure.retryable)
            }

            // The server discarded the upload: a status read no longer
            // finds it.
            do {
                _ = try await wikiAPI.writeUpload(
                    wikiID: wikiID, uploadID: uploadID, offset: 0, data: Data())
                Issue.record("a discarded upload must be gone")
            } catch let failure as AppDaemonFailure {
                #expect(failure.code == .unavailable)
                #expect(!failure.retryable)
            }
        }
    }

    @Test("stageUpload seals the content and a repeat finish returns the same reply")
    func stageUploadSealsIdempotently() async throws {
        try await withUploadClients(connectionID: "finish-seal") { wikiAPI, _, _, _ in
            let wikiID = WikiID(rawValue: Self.fixtureWikiID)
            let bytes = Data("content that seals cleanly".utf8)
            let sealed = try await wikiAPI.stageUpload(
                wikiID: wikiID, uploadRequestID: "client-seal",
                displayName: "fixture.md", mediaType: "text/markdown", content: bytes)
            #expect(sealed.totalBytes == UInt64(bytes.count))
            #expect(sealed.sha256 == Data(SHA256.hash(data: bytes)))

            // A repeat finish with the same digest returns the same reply.
            let again = try await wikiAPI.finishUpload(
                wikiID: wikiID, uploadID: sealed.uploadID, sha256: sealed.sha256)
            #expect(again.uploadID.value == sealed.uploadID.rawValue)
            #expect(again.totalBytes == sealed.totalBytes)
            #expect(again.sha256 == sealed.sha256)
            #expect(again.expiresAt.date == sealed.expiresAt)
        }
    }

    // MARK: - Real-path submission (the upload arm end to end)

    @Test("a submission above the inline bound runs on the exact bytes, replays, and leaves the upload unconsumed")
    func contentSubmissionAboveTheInlineBoundRunsTheRealPath() async throws {
        try await withUploadClients(connectionID: "submit-upload-path") {
            wikiAPI, session, queueStore, sources in
            let wikiID = WikiID(rawValue: Self.fixtureWikiID)
            // One byte above the session's inline bound: the split must
            // stage this through the upload session, not ride it inline.
            let capabilities = try await wikiAPI.capabilities()
            let content = Data((0 ..< Int(capabilities.maxInlineBytes) + 1).map {
                UInt8(truncatingIfNeeded: $0)
            })
            let submission = SubmissionID(rawValue: "01JSUBMISSIONUPLOAD00000000001")
            let commands = GRPCQueueCommandClient(session: session)

            let acceptedJob = try await commands.submitContent(
                wikiID: wikiID, queue: .extraction, displayName: "big.md",
                mediaType: "text/markdown", content: content, submission: submission)
            #expect(!acceptedJob.rawValue.isEmpty)
            // The job pipeline received EXACTLY the uploaded bytes: the
            // daemon handed the sealed upload's verified bytes to the
            // engine's createSource seam.
            #expect(sources.all == [content])

            // The byte-identical replay (same SubmissionId, same content)
            // returns the original job: the recorded command is compared
            // before any upload check, so the sealed upload's state never
            // blocks it.
            let replayJob = try await commands.submitContent(
                wikiID: wikiID, queue: .extraction, displayName: "big.md",
                mediaType: "text/markdown", content: content, submission: submission)
            #expect(replayJob == acceptedJob)
            #expect(try queueStore.jobs(wikiID: wikiID).count == 1)

            // The ownership rule: a job input NEVER consumes the upload.
            // The same sealed upload — found again under the derived
            // upload_request_id — is still usable by another submission id,
            // and the server re-verifies the digest over the stored bytes
            // at that acceptance, which also proves the bytes are intact.
            let staged = try await wikiAPI.beginUpload(
                wikiID: wikiID,
                uploadRequestID: GRPCQueueCommandClient.uploadRequestID(for: submission),
                displayName: "big.md", mediaType: "text/markdown",
                totalBytes: UInt64(content.count))
            let digest = Data(SHA256.hash(data: content))
            let second = try await wikiAPI.submitJob(WikiAPISubmitJobRequest.with {
                $0.wikiID = .with { $0.value = wikiID.rawValue }
                $0.submissionID = .with { $0.value = "01JSUBMISSIONUPLOAD00000000002" }
                $0.upload = .with {
                    $0.uploadID = .with { $0.value = staged.uploadID.value }
                    $0.sha256 = digest
                }
                $0.convert = .init()
            })
            #expect(second.job.jobID.value != acceptedJob.rawValue)
            #expect(second.job.state == .queued)
            #expect(try queueStore.jobs(wikiID: wikiID).count == 2)
        }
    }

    // MARK: - Failure mapping

    @Test("a revoked session surfaces as the typed unauthenticated failure")
    func revokedSessionMapsToUnauthenticated() async throws {
        let harness = try await Harness.make(recorder: ReadRecorder())
        let (session, wikiAPI) = try await harness.makeClients(connectionID: "revoked")
        do {
            harness.store.revokeSession(connectionID: "revoked")
            do {
                _ = try await wikiAPI.listWikis()
                Issue.record("a revoked session must fail")
            } catch let failure as AppDaemonFailure {
                #expect(failure.code == .unauthenticated)
                // The wire detail's server instance id rides through, so the
                // app keeps its daemon-session-rejection semantics.
                #expect(failure.daemonInstanceID == harness.store.daemonInstanceID)
                #expect(failure.isDaemonSessionRejection)
            }
            await harness.stop(session: session)
        } catch {
            await harness.stop(session: session)
            throw error
        }
    }
}
#endif
