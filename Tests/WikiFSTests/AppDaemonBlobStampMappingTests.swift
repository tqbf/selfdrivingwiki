#if os(macOS)
import Foundation
import Testing
import WikiDaemonContract
import WikiDaemonGRPC
import WikiDaemonGRPCContract

struct AppDaemonBlobStampMappingTests {
    @Test func writeStampIsOptionalAndReadsHaveNoStamp() throws {
        let stamp = DaemonMutationStamp(requestID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", expectedEpoch: 42)
        var request = AppDaemonUpdateWikiIndexRequest()
        request.body.id = Data("fixture-handle".utf8)
        func map(_ request: AppDaemonUpdateWikiIndexRequest) throws -> DaemonMutationStamp? {
            try GRPCStoreMapping.blobRequest(from: .updateWikiIndex(request)) { id in
                .init(id: String(decoding: id, as: UTF8.self), declaredByteCount: 0, sha256Hex: "")
            }.stamp
        }
        #expect(try map(request) == nil)
        request.stamp.requestID = Data(stamp.requestID.utf8)
        request.stamp.expectedEpoch = stamp.expectedEpoch
        #expect(try map(request) == stamp)
        #expect(try GRPCStoreMapping.blobRequest(from: .getWikiIndex(.init())).stamp == nil)
        request.stamp.requestID = Data("not-a-ulid".utf8)
        do {
            _ = try map(request)
            Issue.record("Malformed mutation stamp was accepted")
        } catch let failure as AppDaemonFailure {
            #expect(failure.code == .invalidRequest)
        }
    }
}
#endif
