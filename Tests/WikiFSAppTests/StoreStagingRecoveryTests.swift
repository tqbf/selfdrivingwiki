#if os(macOS)
import CryptoKit
import Foundation
import GRPCCore
import SwiftProtobuf
import Synchronization
import Testing
@testable import WikiCtlCore
import WikiDaemonContract
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiFSCore
@testable import wikid

@Suite(.serialized, .timeLimit(.minutes(3)))
struct StoreStagingRecoveryTests {
    @Test func consumedHandleRetainsOnlyMetadataUntilExpiry() throws {
        let now = Date()
        let elapsed = Synchronization.Mutex<TimeInterval>(0)
        let staging = DaemonPayloadStagingStore(clock: {
            now.addingTimeInterval(elapsed.withLock { $0 })
        })
        let owner = "fixture-owner"
        let bytes = Data("single use".utf8)
        let handle = staging.commitCompleteBytes(bytes, connectionID: owner)
        #expect(try staging.consume(matching: handle) == bytes)
        #expect(try staging.resolve(id: handle.id, connectionID: owner) == handle)
        #expect(throws: DaemonStoreError.self) { try staging.consume(matching: handle) }
        #expect(throws: DaemonStoreError.self) { try staging.resolve(id: handle.id, connectionID: "other") }
        elapsed.withLock { $0 = DaemonStoreLimits.committedHandleTTLSeconds }
        #expect(throws: DaemonStoreError.self) { try staging.resolve(id: handle.id, connectionID: owner) }
    }

    private struct Fixture {
        let directory: URL
        let daemon: WikiDaemon
        let exporter: FixtureStoreExporter
        let wiki: WikiID
        let owner = "fixture-owner"
        let other = "fixture-other"
        var wireWiki: AppDaemonWikiId { .with { $0.value = wiki.rawValue } }

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            daemon = WikiDaemon(containerDirectory: directory)
            exporter = FixtureStoreExporter(daemon: daemon)
            wiki = try JSONDecoder().decode(WikiDescriptor.self,
                from: #require(daemon.testFixtureCreateWiki(name: "Staging recovery"))).id
        }

        func cleanup() {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Fixture cleanup failed: \(error)") }
        }

        func raw(_ operation: DaemonStoreOperation, _ payload: Data? = nil,
                 stamp: DaemonMutationStamp? = nil, session: String? = nil) async throws -> Data {
            let scope = [.payloadChunk, .payloadCommit, .payloadRead].contains(operation) ? "" : wiki.rawValue
            let envelope = try GRPCStoreMapping.storeEnvelope(wikiID: scope,
                operation: operation.rawValue, stamp: stamp, payload: payload)
            return await daemon.storeOperationData(wikiID: scope, request: envelope, connectionID: session ?? owner)
        }

        // The daemon boundary returns a domain envelope, like the XPC exporter.
        func result(_ operation: DaemonStoreOperation, _ payload: Data? = nil,
                    stamp: DaemonMutationStamp? = nil, session: String? = nil) async throws -> Data {
            let outer = try JSONDecoder().decode(DaemonDomainReply.self,
                from: await raw(operation, payload, stamp: stamp, session: session))
            let inner = try #require(outer.payload)
            let reply = try DaemonStoreWire.decodeReply(inner)
            if let error = reply.error { throw error }
            return try GRPCStoreMapping.decodedResult(from: inner)
        }

        func xpc(_ operation: DaemonStoreOperation, _ payload: Data,
                 stamp: DaemonMutationStamp? = nil) async throws -> Data {
            let transport = InProcessStoreTransport(invoker: { wiki, request, reply in
                exporter.storeOperation(wiki, request: request, reply: reply)
            })
            let envelope = try GRPCStoreMapping.storeEnvelope(wikiID: wiki.rawValue,
                operation: operation.rawValue, stamp: stamp, payload: payload)
            let reply = try await transport.send(DaemonDomainRequest(requestID: ULID.generate(),
                family: .store, operation: "store", payload: envelope))
            return try GRPCStoreMapping.decodedResult(from: #require(reply.payload))
        }

        func begin(_ bytes: Data, session: String? = nil) async throws -> Data {
            let request = AppDaemonBeginPayloadUploadRequest.with {
                $0.wikiID = wireWiki
                $0.totalBytes = UInt64(bytes.count)
                $0.sha256 = Data(SHA256.hash(data: bytes))
            }
            let scope = try GRPCStoreMapping.stagingWikiID(request.wikiID, present: request.hasWikiID)
            #expect(scope == wiki.rawValue)
            return try GRPCStoreMapping.beginPayloadUploadReply(await result(.payloadBegin,
                GRPCStoreMapping.stagingRequest(request), session: session)).uploadID
        }

        func append(_ id: Data, _ bytes: Data, index: Int = 0, prefix: Data? = nil,
                    session: String? = nil) async throws {
            let request = AppDaemonAppendPayloadChunkRequest.with {
                $0.uploadID = id
                $0.chunkIndex = UInt64(index)
                $0.chunk = bytes
                $0.runningSha256 = Data(SHA256.hash(data: prefix ?? bytes))
            }
            _ = try await result(.payloadChunk, GRPCStoreMapping.stagingRequest(request), session: session)
        }

        func commit(_ id: Data, session: String? = nil) async throws -> AppDaemonCommitPayloadUploadReply {
            let request = AppDaemonCommitPayloadUploadRequest.with { $0.uploadID = id }
            return try GRPCStoreMapping.commitPayloadUploadReply(await result(.payloadCommit,
                GRPCStoreMapping.stagingRequest(request), session: session))
        }

        func read(_ handle: AppDaemonPayloadHandleRef, index: Int = 0,
                  session: String? = nil) async throws -> AppDaemonReadPayloadChunkReply {
            let request = AppDaemonReadPayloadChunkRequest.with {
                $0.handle = handle
                $0.chunkIndex = UInt64(index)
            }
            let read = try GRPCStoreMapping.stagingRequest(request)
            _ = try daemon.storeCommandExecutor().payloadStaging.resolve(
                id: read.handleID, connectionID: session ?? owner)
            return try GRPCStoreMapping.readPayloadChunkReply(await result(.payloadRead,
                JSONEncoder().encode(read), session: session))
        }
    }

    @Test func processedMarkdownSeedCommitPreservesSizeAndDigest() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let bytes = Data(String(repeating: "# Café\n\nExtracted text.\n\n", count: 4_400).utf8)
        let id = try await fixture.begin(bytes)
        try await fixture.append(id, bytes)
        let request = AppDaemonCommitPayloadUploadRequest.with { $0.uploadID = id }
        let result = try await fixture.result(.payloadCommit, GRPCStoreMapping.stagingRequest(request))
        let legacy = try JSONDecoder().decode(DaemonPayloadCommitReply.self, from: result)
        #expect(legacy.handle.declaredByteCount == bytes.count)
        #expect(legacy.handle.sha256Hex == hex(bytes))
        let mapped = try GRPCStoreMapping.commitPayloadUploadReply(result)
        #expect(mapped.size == UInt64(bytes.count))
        #expect(mapped.sha256 == Data(SHA256.hash(data: bytes)))
        let read = try await fixture.read(mapped.handle)
        #expect(read.chunk == bytes)
    }

    private func hex(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private func reject(_ message: String, _ operation: () async throws -> Void) async throws {
        do {
            try await operation()
            Issue.record("Expected typed rejection containing: \(message)")
        } catch let error as DaemonStoreError {
            guard case .unexpected(let detail) = error else {
                Issue.record("Expected an unexpected-store rejection, got \(error)")
                return
            }
            #expect(detail.contains(message))
            let failure = AppDaemonFailure(storeError: error)
            #expect(failure.code == .storeUnexpected)
            #expect(failure.message == "unexpected store failure")
        }
    }

    @Test func uploadReadAndConsumeMatchesXPC() async throws {
        let grpc = try Fixture()
        defer { grpc.cleanup() }
        let xpc = try Fixture()
        defer { xpc.cleanup() }
        let cap = 1024 * 1024
        let first = Data(repeating: 65, count: cap)
        let last = Data("last chunk".utf8)
        let bytes = first + last
        let id = try await grpc.begin(bytes)
        #expect(!id.isEmpty)
        try await reject("1048576-byte chunk limit") { try await grpc.append(id, bytes) }
        try await reject("out of order") { try await grpc.append(id, last, index: 1, prefix: bytes) }
        try await grpc.append(id, first)
        try await reject("running hash mismatch") { try await grpc.append(id, last, index: 1) }
        try await grpc.append(id, last, index: 1, prefix: bytes)
        let committed = try await grpc.commit(id)
        #expect(committed.hasHandle && !committed.handle.id.isEmpty)
        #expect(committed.size == UInt64(bytes.count))
        #expect(committed.sha256 == Data(SHA256.hash(data: bytes)))
        #expect(committed.hasExpiresAt && committed.expiresAt.date > Date())
        let head = try await grpc.read(committed.handle)
        let tail = try await grpc.read(committed.handle, index: 1)
        #expect(head.chunk == first && tail.chunk == last)
        #expect(head.totalSize == UInt64(bytes.count) && tail.totalSize == head.totalSize)
        #expect(head.chunkCount == 2 && tail.chunkCount == 2)
        #expect(!head.isFinal && tail.isFinal)

        let legacyID = try JSONDecoder().decode(DaemonPayloadBeginReply.self,
            from: await xpc.xpc(.payloadBegin, JSONEncoder().encode(DaemonPayloadBeginRequest(
                declaredByteCount: bytes.count, sha256Hex: hex(bytes))))).uploadID
        for (index, chunk) in [first, last].enumerated() {
            let prefix = index == 0 ? first : bytes
            let receipt = try JSONDecoder().decode(DaemonPayloadChunkReply.self,
                from: await xpc.xpc(.payloadChunk, JSONEncoder().encode(DaemonPayloadChunkRequest(
                    uploadID: legacyID, orderIndex: index, bytes: chunk, runningSHA256Hex: hex(prefix)))))
            #expect(receipt.receivedChunkCount == index + 1)
            #expect(receipt.receivedByteCount == prefix.count)
        }
        let legacy = try JSONDecoder().decode(DaemonPayloadCommitReply.self,
            from: await xpc.xpc(.payloadCommit, JSONEncoder().encode(DaemonPayloadCommitRequest(uploadID: legacyID))))
        #expect(legacy.handle.declaredByteCount == Int(committed.size))
        #expect(legacy.handle.sha256Hex == hex(bytes))
        #expect(legacy.expiresAt > Date())

        let filename = "staged.txt"
        let grpcStamp = DaemonMutationStamp(requestID: ULID.generate(), expectedEpoch: grpc.daemon.daemonEpoch)
        let request = AppDaemonAddSourceRequest.with {
            $0.stamp.requestID = Data(grpcStamp.requestID.utf8)
            $0.stamp.expectedEpoch = grpcStamp.expectedEpoch
            $0.filename = filename
            $0.data = committed.handle
            $0.detectionHints.filenameExtension = "txt"
            $0.role = .primary
        }
        let (operation, stamp, payload) = try GRPCStoreMapping.blobRequest(from: .addSource(request)) { ref in
            try grpc.daemon.storeCommandExecutor().payloadStaging.resolve(
                id: String(decoding: ref, as: UTF8.self), connectionID: grpc.owner)
        }
        #expect(operation == DaemonStoreOperation.addSource.rawValue)
        #expect(stamp == grpcStamp)
        let grpcResult = try await grpc.result(.addSource, payload, stamp: stamp)
        guard case .addSource(let added) = try GRPCStoreMapping.blobReply(operation: operation, resultJSON: grpcResult) else {
            Issue.record("Expected addSource reply")
            return
        }
        let legacyRequest = DaemonAddSourceRequest(filename: filename, data: legacy.handle,
            detectionHints: .init(declaredMIME: nil, filenameExtension: "txt", utiMIME: nil),
            ingestMetadata: nil, provenance: nil, role: .primary, originalPath: nil,
            activityID: nil, resolvedDisplayName: nil)
        let xpcStamp = DaemonMutationStamp(requestID: ULID.generate(), expectedEpoch: xpc.daemon.daemonEpoch)
        let legacyAdded = try JSONDecoder().decode(DaemonAddSourceReply.self,
            from: await xpc.xpc(.addSource, JSONEncoder().encode(legacyRequest), stamp: xpcStamp))
        #expect(legacyAdded.outcome.status == .committed)
        #expect(added.outcome.stamp.expectedEpoch == grpcStamp.expectedEpoch)
        #expect(added.source.filename == legacyAdded.source.filename)
        for fixture in [grpc, xpc] {
            let store = try await fixture.daemon.domainCommandStore(wikiID: fixture.wiki)
            let sources = try await store.listSources()
            #expect(sources.count == 1)
            let source = try #require(sources.first)
            #expect(source.filename == filename)
            #expect(try await store.sourceContent(id: source.id) == bytes)
        }
        try await reject("not found") { _ = try await grpc.read(committed.handle) }
    }

    @Test func beginValidatesWikiPresenceAndDigest() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        for present in [false, true] {
            do {
                _ = try GRPCStoreMapping.stagingWikiID(.init(), present: present)
                Issue.record("Expected invalid wiki ID")
            } catch let failure as AppDaemonFailure {
                #expect(failure.code == .invalidRequest)
            }
        }
        var begin = AppDaemonBeginPayloadUploadRequest.with {
            $0.wikiID = fixture.wireWiki
            $0.sha256 = Data(SHA256.hash(data: Data()))
        }
        let digest = hex(Data())
        begin.purpose = "fixture-purpose"
        let mapped = try #require(JSONSerialization.jsonObject(with: GRPCStoreMapping.stagingRequest(begin)) as? [String: Any])
        #expect(Set(mapped.keys) == ["declaredByteCount", "sha256Hex"])
        #expect(mapped["sha256Hex"] as? String == digest)
        for invalid in [String(digest.dropLast()), digest.uppercased(), String(repeating: "g", count: 64)] {
            try await reject("64 lowercase hex") {
                _ = try await fixture.result(.payloadBegin, JSONEncoder().encode(
                    DaemonPayloadBeginRequest(declaredByteCount: 0, sha256Hex: invalid)))
            }
        }
    }

    @Test func disconnectRemovesOnlyThatSessionsUploadsAndHandles() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let bytes = Data("disconnect fixture".utf8)
        let partial = try await fixture.begin(bytes)
        let complete = try await fixture.begin(bytes)
        try await fixture.append(complete, bytes)
        let handle = try await fixture.commit(complete).handle
        let survivor = try await fixture.begin(bytes, session: fixture.other)
        fixture.daemon.dropStoreUploads(connectionID: fixture.owner)
        try await reject("staging upload not found") { try await fixture.append(partial, bytes) }
        try await reject("staging upload not found") { _ = try await fixture.commit(partial) }
        try await reject("not found") { _ = try await fixture.read(handle) }
        try await fixture.append(survivor, bytes, session: fixture.other)
        let kept = try await fixture.commit(survivor, session: fixture.other)
        #expect(try await fixture.read(kept.handle, session: fixture.other).chunk == bytes)
    }

    @Test func rejectsOtherSessionsAppendAndCommit() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let bytes = Data("ownership fixture".utf8)
        let partial = try await fixture.begin(bytes)
        let complete = try await fixture.begin(bytes)
        try await fixture.append(complete, bytes)
        // Only the owning session may append or commit an upload.
        try await reject("not found") { try await fixture.append(partial, bytes, session: fixture.other) }
        try await reject("not found") { _ = try await fixture.commit(complete, session: fixture.other) }
        let readUpload = try await fixture.begin(bytes)
        try await fixture.append(readUpload, bytes)
        let handle = try await fixture.commit(readUpload).handle
        try await reject("another session") { _ = try await fixture.read(handle, session: fixture.other) }
    }

    @Test func resolveReturnsOriginalBytesWithoutWritingAgain() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let operation = DaemonStoreOperation.addBytelessSource
        let stamp = DaemonMutationStamp(requestID: ULID.generate(), expectedEpoch: fixture.daemon.daemonEpoch)
        let payload = try JSONEncoder().encode(DaemonAddBytelessSourceRequest(
            filename: "recovery.pdf", mimeType: "application/pdf",
            provenance: .init(agentName: "test", agentKind: "software", agentVersion: "1",
                activityKind: "fetch", plan: "https://example.test/recovery",
                externalRef: "https://example.test/recovery", externalIdentity: "recovery"), role: .primary))
        let original = try await fixture.result(operation, payload, stamp: stamp)
        let store = try await fixture.daemon.domainCommandStore(wikiID: fixture.wiki)
        let ids = try await store.listSources().map(\.id)
        #expect(ids.count == 1)
        let token = await fixture.daemon.changeToken(wikiID: fixture.wiki)
        var request = AppDaemonResolveStoreOutcomeRequest.with {
            $0.wikiID = fixture.wireWiki
            $0.stamp = .with {
                $0.requestID = Data(stamp.requestID.utf8)
                $0.expectedEpoch = stamp.expectedEpoch
            }
            $0.originalArm = 2 // StoreMutationRequest.add_byteless_source field number.
            $0.originalPayloadDigest = Data(SHA256.hash(data: Data(operation.rawValue.utf8) + payload))
        }
        func resolvePayload(_ request: AppDaemonResolveStoreOutcomeRequest) throws -> Data {
            try JSONEncoder().encode(GRPCStoreMapping.resolveOutcomeRequest(request))
        }
        let resolution = try resolvePayload(request)
        let known = try GRPCStoreMapping.resolveStoreOutcomeReply(await fixture.result(.resolveOutcome, resolution))
        #expect(known.outcome == .known(.with { $0.originalReplyPayload = original }))
        request.stamp.expectedEpoch = stamp.expectedEpoch &- 1
        let stale = try GRPCStoreMapping.resolveStoreOutcomeReply(await fixture.result(.resolveOutcome, resolvePayload(request)))
        #expect(stale.outcome == .unknown(.init()))
        request.stamp.expectedEpoch = stamp.expectedEpoch
        request.originalPayloadDigest = Data(repeating: 0, count: 32)
        let wrong = try resolvePayload(request)
        try await reject("different") { _ = try await fixture.result(.resolveOutcome, wrong) }

        // Same wiki and epoch, empty ledger: isolate the cache loss from the epoch check.
        let fresh = DaemonStoreCommandExecutor(daemon: fixture.daemon)
        let envelope = try GRPCStoreMapping.storeEnvelope(wikiID: fixture.wiki.rawValue,
            operation: DaemonStoreOperation.resolveOutcome.rawValue, stamp: nil, payload: resolution)
        let reply = await fresh.handleStoreOperation(.init(requestID: ULID.generate(), family: .store,
            operation: "store", payload: envelope), expectedWikiID: fixture.wiki.rawValue)
        let missed = try GRPCStoreMapping.resolveStoreOutcomeReply(
            GRPCStoreMapping.decodedResult(from: #require(reply.payload)))
        #expect(missed.outcome == .unknown(.init()))
        #expect(try await store.listSources().map(\.id) == ids)
        #expect(await fixture.daemon.changeToken(wikiID: fixture.wiki) == token)
    }

    @Test func inFlightResolutionJoinsAndMapsOriginalBytes() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let ledger = DaemonStoreMutationLedger()
        let stamp = DaemonMutationStamp(requestID: ULID.generate(), expectedEpoch: fixture.daemon.daemonEpoch)
        let operation = DaemonStoreOperation.addBytelessSource
        let payload = try JSONEncoder().encode(DaemonAddBytelessSourceRequest(
            filename: "in-flight.pdf", mimeType: "application/pdf",
            provenance: .init(agentName: "test", agentKind: "software", agentVersion: "1",
                activityKind: "fetch", plan: "https://example.test/flight",
                externalRef: "https://example.test/flight", externalIdentity: "flight"), role: .primary))
        let digest = SHA256.hash(data: Data(operation.rawValue.utf8) + payload)
        let request = AppDaemonResolveStoreOutcomeRequest.with {
            $0.wikiID = fixture.wireWiki
            $0.stamp = .with {
                $0.requestID = Data(stamp.requestID.utf8)
                $0.expectedEpoch = stamp.expectedEpoch
            }
            $0.originalArm = 2 // StoreMutationRequest.add_byteless_source field number.
            $0.originalPayloadDigest = Data(digest)
        }
        let mapped = try GRPCStoreMapping.resolveOutcomeRequest(request)
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (release, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        async let winner = ledger.perform(wikiID: mapped.wikiID, stamp: stamp,
            operation: mapped.operation, fingerprint: mapped.payloadFingerprintSHA256Hex) {
            signal.yield(())
            signal.finish()
            for await _ in release { break }
            try Task.checkCancellation()
            return try await fixture.result(operation, payload, stamp: stamp)
        }
        for await _ in started { break }
        // The private executor ledger has no admission hook. Exercise its ledger
        // directly, and use the production store executor for the admitted work.
        async let resolution = ledger.resolve(wikiID: mapped.wikiID, stamp: mapped.stamp,
            operation: mapped.operation, fingerprint: mapped.payloadFingerprintSHA256Hex,
            localFingerprint: hex(Data(mapped.operation.utf8)))
        // Give resolve a chance to join before releasing the mutation. Assert
        // .joined below so a cache hit cannot accidentally satisfy this test.
        do { try await Task.sleep(for: .milliseconds(100)) }
        catch { gate.finish(); throw error }
        gate.finish()
        let resolved = try await resolution
        let original = try await winner.result
        #expect(resolved.status == .joined)
        let reply = try GRPCStoreMapping.resolveStoreOutcomeReply(JSONEncoder().encode(resolved))
        #expect(reply.outcome == .known(.with { $0.originalReplyPayload = original }))
        let store = try await fixture.daemon.domainCommandStore(wikiID: fixture.wiki)
        #expect(try await store.listSources().count == 1)
    }

    @Test func bootstrapMapsAuthoritativeClaimsTokenAndStrategyOnly() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = try await fixture.daemon.domainCommandStore(wikiID: fixture.wiki)
        store.registeredExtractionInputs = .init(claims: [
            .init(kind: .html, mimeTypes: ["text/html", "application/xhtml+xml"], filenameExtensions: ["html", "htm"]),
            .init(kind: .docx, mimeTypes: ["application/vnd.openxmlformats-officedocument.wordprocessingml.document"],
                filenameExtensions: ["docx"], wantsAgentCleanup: true),
        ])
        let catalog = await RendererCatalogResolution.productionSourceTypes()
        store.registeredRendererSourceTypes = catalog
        let saved = try await store.saveWikiStrategy(name: "Recovery strategy", instructions: "Keep pages short.", expectedRevision: nil)
        guard case .saved(let revision, _) = saved else {
            Issue.record("Expected a changed strategy save")
            return
        }
        let request = AppDaemonGetStoreSessionBootstrapRequest.with { $0.wikiID = fixture.wireWiki }
        #expect(try GRPCStoreMapping.stagingWikiID(request.wikiID, present: request.hasWikiID) == fixture.wiki.rawValue)
        let daemonEpoch = fixture.daemon.daemonEpoch
        let cursor = fixture.daemon.storeEvents.startCursor(wikiID: fixture.wiki)
        let raw = try await fixture.result(.sessionBootstrap)
        let reply = try GRPCStoreMapping.storeSessionBootstrapReply(
            raw, daemonEpoch: daemonEpoch,
            eventCursorEpoch: cursor.epoch, eventCursorSequence: cursor.sequence)
        let secondCursor = fixture.daemon.storeEvents.startCursor(wikiID: fixture.wiki)
        let secondResult = try await fixture.result(.sessionBootstrap)
        let second = try GRPCStoreMapping.storeSessionBootstrapReply(
            secondResult, daemonEpoch: daemonEpoch,
            eventCursorEpoch: secondCursor.epoch, eventCursorSequence: secondCursor.sequence)
        #expect(reply.registeredExtractionInputs == second.registeredExtractionInputs)
        #expect(reply.registeredExtractionInputs == reply.registeredExtractionInputs.sorted())
        struct Claim: Decodable, Equatable {
            let kind: String
            let mimeTypes: [String]
            let filenameExtensions: [String]
            let wantsAgentCleanup: Bool
        }
        let claims = try reply.registeredExtractionInputs.map { try JSONDecoder().decode(Claim.self, from: Data($0.utf8)) }
        #expect(claims == [
            Claim(kind: ExtractorKind.docx.rawValue, mimeTypes: ["application/vnd.openxmlformats-officedocument.wordprocessingml.document"],
                filenameExtensions: ["docx"], wantsAgentCleanup: true),
            Claim(kind: ExtractorKind.html.rawValue, mimeTypes: ["application/xhtml+xml", "text/html"],
                filenameExtensions: ["htm", "html"], wantsAgentCleanup: false),
        ])
        let references = catalog.claims.map { RemoteWikiStore.canonicalRendererReference($0.reference) }.sorted()
        #expect(reply.registeredRendererSourceTypes == references)
        #expect(reply.hasChangeToken && !reply.changeToken.isEmpty)
        #expect(reply.changeToken == (await fixture.daemon.changeToken(wikiID: fixture.wiki)))
        #expect(reply.hasStrategyState)
        let strategy = try #require(JSONSerialization.jsonObject(with: Data(reply.strategyState.utf8)) as? [String: Any])
        #expect(strategy["name"] as? String == "Recovery strategy")
        #expect(strategy["instructions"] as? String == "Keep pages short.")
        #expect(strategy["revision"] as? Int64 == revision.rawValue)
        #expect(reply.daemonEpoch == daemonEpoch)
        #expect(reply.eventCursorEpoch == cursor.epoch)
        #expect(reply.eventCursorSequence == cursor.sequence)
        let wire = try #require(JSONSerialization.jsonObject(with: reply.jsonUTF8Data()) as? [String: Any])
        // The reply carries the bootstrap snapshot, the daemon epoch, and the
        // event position. Nothing else belongs on this reply.
        let replyFields = ["registeredExtractionInputs", "registeredRendererSourceTypes", "changeToken", "strategyState",
                           "daemonEpoch", "eventCursorEpoch", "eventCursorSequence"]
        #expect(Set(wire.keys).subtracting(replyFields).isEmpty)
    }

    @Test func coordinatorDispatchesProductionStagingHandler() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = DaemonSessionStore()
        let provider = DaemonGRPCAdmissionCoordinator.makeProvider(
            store: store, hub: DaemonRegistryEventHub(),
            listWikisHandler: { AppDaemonListWikisReply() },
            registryMutations: makeGRPCStoreHandlers(daemon: fixture.daemon))
        let credential = String(repeating: "a", count: 64)
        store.seedBootstrapForFixtures(
            bootstrapHex: String(repeating: "b", count: 64), sessionHex: credential,
            connectionID: fixture.owner)
        let request = AppDaemonBeginPayloadUploadRequest.with {
            $0.wikiID = fixture.wireWiki
            $0.sha256 = Data(SHA256.hash(data: Data()))
        }
        let response = try await provider.beginPayloadUpload(
            request: .init(metadata: ["authorization": "Bearer \(credential)"], message: request),
            context: .init(descriptor: .init(fullyQualifiedService: "appdaemon.AppDaemon", method: "BeginPayloadUpload"),
                           remotePeer: "fixture", localPeer: "fixture", cancellation: .init()))
        #expect(try !response.message.uploadID.isEmpty)
    }

    @Test func productionStagingResultMustUnwrapDaemonEnvelope() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let request = AppDaemonBeginPayloadUploadRequest.with {
            $0.wikiID = fixture.wireWiki
            $0.sha256 = Data(SHA256.hash(data: Data()))
        }
        let session = DaemonSessionStore.SessionContext(credentialHex: "", connectionID: fixture.owner)
        let upload = try await grpcBeginPayloadUpload(fixture.daemon, session: session, request: request)
        #expect(!upload.uploadID.isEmpty)

        let requestID = ULID.generate()
        let mutation = AppDaemonStoreMutationRequest.with {
            $0.wikiID = fixture.wireWiki
            $0.stamp = .with {
                $0.requestID = Data(requestID.utf8)
                $0.expectedEpoch = fixture.daemon.daemonEpoch
            }
            $0.operation = .addBytelessSource(.with {
                $0.filename = "production-decode.pdf"
                $0.role = .primary
                $0.provenance = .with {
                    $0.agentName = "test"
                    $0.agentKind = "software"
                    $0.agentVersion = "1"
                    $0.activityKind = "fetch"
                    $0.plan = "https://example.test/production-decode"
                    $0.externalRef = "https://example.test/production-decode"
                    $0.externalIdentity = "production-decode"
                }
            })
        }
        let reply = try await grpcStoreMutation(fixture.daemon, session: session, request: mutation)
        guard case .addBytelessSource(let added) = reply.operation else {
            Issue.record("Expected addBytelessSource reply")
            return
        }
        #expect(added.source.filename == "production-decode.pdf")
        #expect(added.outcome.status == .committed)
    }
}
#endif
