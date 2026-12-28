#if os(macOS)
import Foundation
import Testing
@testable import WikiCtlCore
import WikiDaemonContract
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiFSCore
@testable import wikid

@Suite(.serialized, .timeLimit(.minutes(3)))
struct StoreMutationTransportParityTests {
    private func makeContainer(_ name: String) throws -> URL {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("store-mutation-parity-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: container, withIntermediateDirectories: true)
        return container
    }

    private func makeWiki(_ daemon: WikiDaemon, name: String) throws -> WikiID {
        let data = try #require(daemon.testFixtureCreateWiki(name: name))
        return try JSONDecoder().decode(WikiDescriptor.self, from: data).id
    }

    private func request(
        wikiID: WikiID, requestID: String, expectedEpoch: UInt64
    ) throws -> DaemonDomainRequest {
        let payload = try JSONEncoder().encode(DaemonAddBytelessSourceRequest(
            filename: "transport-parity.pdf",
            mimeType: "application/pdf",
            provenance: DaemonSourceProvenance(
                agentName: "parity-test", agentKind: "software",
                agentVersion: "1", activityKind: "fetch",
                plan: "https://example.test/paper",
                externalRef: "https://example.test/paper",
                externalIdentity: "transport-parity-paper"),
            role: .primary))
        let storeRequest = DaemonStoreRequest(
            wikiID: wikiID.rawValue, operation: DaemonStoreOperation.addBytelessSource.rawValue,
            stamp: DaemonMutationStamp(requestID: requestID, expectedEpoch: expectedEpoch),
            payload: payload)
        return DaemonDomainRequest(
            requestID: requestID, family: .store, operation: "store",
            payload: try DaemonStoreWire.encode(storeRequest))
    }

    private func sourceResult(
        from reply: DaemonDomainReply
    ) throws -> DaemonAddBytelessSourceReply {
        let storeReply = try DaemonStoreWire.decodeReply(
            #require(reply.payload))
        #expect(storeReply.error == nil)
        return try JSONDecoder().decode(
            DaemonAddBytelessSourceReply.self, from: #require(storeReply.result))
    }

    @Test("legacy XPC and gRPC mutation routes persist equivalent source changes")
    func xpcAndGRPCMutationRoutesMatch() async throws {
        let xpcDaemon = WikiDaemon(containerDirectory: try makeContainer("xpc"))
        let grpcDaemon = WikiDaemon(containerDirectory: try makeContainer("grpc"))
        let xpcWikiID = try makeWiki(xpcDaemon, name: "XPC parity")
        let grpcWikiID = try makeWiki(grpcDaemon, name: "gRPC parity")

        // XPC transport uses its in-process invoker seam, but invokes the real
        // exporter selector and then the daemon's production store executor.
        let exporter = FixtureStoreExporter(daemon: xpcDaemon)
        let xpcTransport = InProcessStoreTransport(invoker: { wikiID, data, reply in
            exporter.storeOperation(wikiID, request: data, reply: reply)
        })
        let xpcReply = try await xpcTransport.send(
            request(
                wikiID: xpcWikiID, requestID: ULID.generate(),
                expectedEpoch: xpcDaemon.daemonEpoch))
        let xpcResult = try sourceResult(from: xpcReply)

        // The gRPC route uses its production typed request mapper and reply
        // mapper around the same production daemon store-operation boundary.
        var addSource = AppDaemonAddBytelessSourceRequest()
        addSource.filename = "transport-parity.pdf"
        addSource.mimeType = "application/pdf"
        addSource.role = .primary
        addSource.provenance.agentName = "parity-test"
        addSource.provenance.agentKind = "software"
        addSource.provenance.agentVersion = "1"
        addSource.provenance.activityKind = "fetch"
        addSource.provenance.plan = "https://example.test/paper"
        addSource.provenance.externalRef = "https://example.test/paper"
        addSource.provenance.externalIdentity = "transport-parity-paper"
        let grpcRequestID = ULID.generate()
        var mutation = AppDaemonStoreMutationRequest()
        mutation.wikiID = .with { $0.value = grpcWikiID.rawValue }
        mutation.stamp = .with {
            $0.requestID = Data(grpcRequestID.utf8)
            $0.expectedEpoch = grpcDaemon.daemonEpoch
        }
        mutation.operation = .addBytelessSource(addSource)
        let (operation, stamp, payload) = try GRPCStoreMapping.mutationRequest(from: mutation)
        let grpcRequest = try GRPCStoreMapping.storeEnvelope(
            wikiID: grpcWikiID.rawValue, operation: operation,
            stamp: stamp, payload: payload)
        let grpcBytes = await grpcDaemon.storeOperationData(
            wikiID: grpcWikiID.rawValue, request: grpcRequest)
        let grpcDomainReply = try JSONDecoder().decode(DaemonDomainReply.self, from: grpcBytes)
        let grpcStoreReply = try DaemonStoreWire.decodeReply(
            #require(grpcDomainReply.payload))
        #expect(grpcStoreReply.error == nil)
        let grpcResultJSON = try #require(grpcStoreReply.result)
        let grpcResult = try GRPCStoreMapping.mutationReply(
            operation: operation, resultJSON: grpcResultJSON)
        guard case .addBytelessSource(let grpcMutationResult) = grpcResult else {
            Issue.record("Expected the typed addBytelessSource gRPC reply")
            return
        }

        let xpcStore = try await xpcDaemon.domainCommandStore(wikiID: xpcWikiID)
        let grpcStore = try await grpcDaemon.domainCommandStore(wikiID: grpcWikiID)
        let xpcSources = try await xpcStore.listSources()
        let grpcSources = try await grpcStore.listSources()
        #expect(xpcSources.count == 1)
        #expect(grpcSources.count == 1)
        let xpcSource = try #require(xpcSources.first)
        let grpcSource = try #require(grpcSources.first)
        #expect(xpcSource.filename == grpcSource.filename)
        #expect(xpcSource.mimeType == grpcSource.mimeType)
        #expect(xpcSource.role == grpcSource.role)
        #expect(xpcSource.filename == "transport-parity.pdf")

        #expect(xpcResult.source.filename == grpcMutationResult.source.filename)
        #expect(xpcResult.source.mimeType == grpcMutationResult.source.mimeType)
        #expect(xpcResult.source.role == "primary")
        #expect(grpcMutationResult.source.role == .primary)
        #expect(xpcResult.events.map(\.kind) == ["source"])
        #expect(xpcResult.events.map(\.change) == ["created"])
        #expect(grpcMutationResult.events.map { $0.kind } == [.created])
        #expect(xpcResult.outcome.status == .committed)
        #expect(grpcMutationResult.outcome.stamp.expectedEpoch == grpcDaemon.daemonEpoch)
        #expect(String(decoding: grpcMutationResult.outcome.stamp.requestID, as: UTF8.self)
            == grpcRequestID)
    }
}
#endif
