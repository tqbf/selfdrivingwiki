#if os(macOS)
import Foundation
import Testing
import WikiDaemonContract
import WikiDaemonGRPC
import WikiDaemonGRPCContract

struct AppDaemonLegacyRequestEncodingTests {
    @Test func requestMappingsUseCanonicalBytes() throws {
        func check<Request: Encodable>(_ dto: Request, mapped: () throws -> Data?) throws {
            let first = try #require(try mapped())
            #expect(try #require(try mapped()) == first)
            #expect(try GRPCStoreMapping.encodeLegacyRequest(dto) == first)
        }

        let metadata = DaemonSetMetadataRequest(key: "fixture", value: "value")
        try check(metadata) {
            var request = AppDaemonSetMetadataRequest()
            request.key = metadata.key
            request.value = "value"
            return try GRPCStoreMapping.smallRequest(from: .setMetadata(request)).payload
        }

        let limit = 12
        try check(DaemonRecentLogEntriesRequest(limit: limit)) {
            var request = AppDaemonRecentLogEntriesRequest()
            request.limit = Int64(limit)
            return try GRPCStoreMapping.listRequest(from: .recentLogEntries(request)).payload
        }

        let title = "Fixture page"
        let stamp = DaemonMutationStamp(requestID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", expectedEpoch: 42)
        try check(DaemonCreatePageRequest(title: title, body: nil, createdBy: nil, provenance: [])) {
            var request = AppDaemonCreatePageRequest()
            request.title = title
            request.stamp.requestID = Data(stamp.requestID.utf8)
            request.stamp.expectedEpoch = stamp.expectedEpoch
            return try GRPCStoreMapping.blobRequest(from: .createPage(request)).payload
        }

        let log = DaemonAppendLogRequest(kind: .lint, title: "Fixture log", note: "Determinism")
        try check(log) {
            var request = AppDaemonStoreMutationRequest()
            request.stamp.requestID = Data(stamp.requestID.utf8)
            request.stamp.expectedEpoch = stamp.expectedEpoch
            request.operation = .appendLog(.with {
                $0.kind = .lint
                $0.title = log.title
                $0.note = "Determinism"
            })
            return try GRPCStoreMapping.mutationRequest(from: request).payload
        }
        let first = try GRPCStoreMapping.encodeLegacyRequest(log)
        let repetitionCount = 200
        for _ in 0..<repetitionCount {
            #expect(try GRPCStoreMapping.encodeLegacyRequest(log) == first)
        }
    }
}
#endif
