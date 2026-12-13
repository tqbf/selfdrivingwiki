#if os(macOS)
import Foundation
import Testing
import WikiDaemonContract
import WikiDaemonGRPC
import WikiDaemonGRPCContract

struct AppDaemonSmallStampMappingTests {
    @Test func smallMutationStampRoundTripsAndReadsRejectIt() throws {
        let stamp = DaemonMutationStamp(requestID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", expectedEpoch: 42)
        var request = AppDaemonStoreSmallRequest()
        request.setMetadata.key = "fixture-key"
        request.setMetadata.value = "fixture-value"

        #expect(try GRPCStoreMapping.smallRequest(from: request).stamp == nil)
        request.stamp.requestID = Data(stamp.requestID.utf8)
        request.stamp.expectedEpoch = stamp.expectedEpoch
        let mapped = try GRPCStoreMapping.smallRequest(from: request)
        #expect(mapped.operation == DaemonStoreOperation.setMetadata.rawValue)
        #expect(mapped.stamp == stamp)

        request.getMetadata.key = "fixture-key"
        do {
            _ = try GRPCStoreMapping.smallRequest(from: request)
            Issue.record("StoreSmall accepted a stamped read")
        } catch let failure as AppDaemonFailure {
            #expect(failure.code == .invalidRequest)
        }
    }
}
#endif
