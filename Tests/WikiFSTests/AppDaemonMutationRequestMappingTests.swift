#if os(macOS)
import Foundation
import Testing
import WikiDaemonContract
import WikiDaemonGRPC
import WikiDaemonGRPCContract

@Suite("App Daemon mutation request mapping")
struct AppDaemonMutationRequestMappingTests {
    private static let validRequestID = "01J00000000000000000000000"

    private func request(requestID: [UInt8]) -> AppDaemonStoreMutationRequest {
        var request = AppDaemonStoreMutationRequest()
        request.stamp = AppDaemonMutationStamp.with {
            $0.requestID = Data(requestID)
            $0.expectedEpoch = 17
        }
        request.operation = .repairMime(AppDaemonRepairMIMERequest())
        return request
    }

    @Test("canonical request ID bytes survive mapping unchanged")
    func canonicalRequestIDIsPreserved() throws {
        let bytes = Array(Self.validRequestID.utf8)
        let mapped = try GRPCStoreMapping.mutationRequest(from: request(requestID: bytes))

        #expect(mapped.stamp.requestID == Self.validRequestID)
        #expect(Array(mapped.stamp.requestID.utf8) == bytes)
    }

    @Test("malformed UTF-8 and noncanonical ULIDs are rejected")
    func invalidRequestIDsAreRejected() {
        let invalidIDs: [[UInt8]] = [
            [0xFF],
            Array("01j00000000000000000000000".utf8),
            Array("01I00000000000000000000000".utf8),
            Array("01J0000000000000000000000".utf8),
            Array("01J000000000000000000000000".utf8),
            Array(("8" + String(repeating: "0", count: 25)).utf8),
        ]

        for requestID in invalidIDs {
            #expect(throws: AppDaemonFailure.self) {
                try GRPCStoreMapping.mutationRequest(from: request(requestID: requestID))
            }
        }
    }

    @Test("required message presence is rejected instead of mapping protobuf defaults")
    func missingRequiredMessagesAreRejected() {
        let missingPresenceRequests: [AppDaemonStoreMutationRequest] = [
            requestWith(.addBytelessSource(AppDaemonAddBytelessSourceRequest.with {
                $0.role = .primary
            })),
            requestWith(.ensureFetchActivity(AppDaemonEnsureFetchActivityRequest())),
            requestWith(.markPersistedChatTurnProviderSubmitted(AppDaemonMarkPersistedChatTurnProviderSubmittedRequest())),
            requestWith(.correctPageOkfVerification(AppDaemonCorrectPageOKFVerificationRequest())),
            requestWith(.correctSourceMarkdownOkfVerification(AppDaemonCorrectSourceMarkdownOKFVerificationRequest())),
            requestWith(.recordPageOkfVerification(AppDaemonRecordPageOKFVerificationRequest())),
            requestWith(.recordSourceMarkdownOkfVerification(AppDaemonRecordSourceMarkdownOKFVerificationRequest())),
            requestWith(.updateMessageSummary(AppDaemonUpdateMessageSummaryRequest.with { $0.kind = .default })),
            requestWith(.reapStaleWorkspaces(AppDaemonReapStaleWorkspacesRequest())),
        ]

        for request in missingPresenceRequests {
            #expect(throws: AppDaemonFailure.self) {
                try GRPCStoreMapping.mutationRequest(from: request)
            }
        }
    }

    private func requestWith(
        _ operation: AppDaemonStoreMutationRequest.OneOf_Operation
    ) -> AppDaemonStoreMutationRequest {
        var request = request(requestID: Array(Self.validRequestID.utf8))
        request.operation = operation
        return request
    }

    @Test("usage mapping prefers exact decimal and falls back only when exact cost is absent")
    func usageCostDecimalMapping() throws {
        let exactRequest = usageRequest {
            $0.costDecimal = "0.012345678901234567890123"
            $0.cost = 9.5
        }
        let exact = try mappedUsage(from: exactRequest)
        #expect(exact.cost == Decimal(string: "0.012345678901234567890123"))

        let legacyRequest = usageRequest { $0.cost = 0.75 }
        let legacy = try mappedUsage(from: legacyRequest)
        #expect(legacy.cost == Decimal(0.75))
    }

    @Test("usage mapping rejects malformed or out-of-range exact decimals")
    func invalidUsageCostDecimalsAreRejected() {
        for value in [
            "not-a-number",
            "1.2.3",
            "1e999",
            "1e-999",
            "0.123456789012345678901234567890123456789"
        ] {
            let request = usageRequest { $0.costDecimal = value }
            #expect(throws: AppDaemonFailure.self, "Accepted invalid exact decimal: \\(value)") {
                try GRPCStoreMapping.mutationRequest(from: request)
            }
        }
    }

    private func usageRequest(
        _ configure: (inout AppDaemonChatTurnUsageValues) -> Void
    ) -> AppDaemonStoreMutationRequest {
        var usage = AppDaemonChatTurnUsageValues()
        configure(&usage)
        return requestWith(.updatePersistedChatTurnUsage(AppDaemonUpdatePersistedChatTurnUsageRequest.with {
            $0.usage = usage
        }))
    }

    private func mappedUsage(from request: AppDaemonStoreMutationRequest) throws -> DaemonChatTurnUsageValues {
        let mapped = try GRPCStoreMapping.mutationRequest(from: request)
        let payload = try #require(mapped.payload)
        return try JSONDecoder().decode(DaemonUpdatePersistedChatTurnUsageRequest.self, from: payload).usage
    }

    @Test("stale workspace TTL accepts valid protobuf bounds and rejects malformed durations")
    func staleWorkspaceTTLValidation() throws {
        var valid = request(requestID: Array(Self.validRequestID.utf8))
        valid.operation = .reapStaleWorkspaces(AppDaemonReapStaleWorkspacesRequest.with {
            $0.ttl.seconds = 1
            $0.ttl.nanos = 500_000_000
        })
        let mapped = try GRPCStoreMapping.mutationRequest(from: valid)
        #expect(mapped.operation == "reapStaleWorkspaces")
        #expect(mapped.payload != nil)

        var invalid = request(requestID: Array(Self.validRequestID.utf8))
        invalid.operation = .reapStaleWorkspaces(AppDaemonReapStaleWorkspacesRequest.with {
            $0.ttl.seconds = 1
            $0.ttl.nanos = -1
        })
        #expect(throws: AppDaemonFailure.self) {
            try GRPCStoreMapping.mutationRequest(from: invalid)
        }

        var outOfRange = request(requestID: Array(Self.validRequestID.utf8))
        outOfRange.operation = .reapStaleWorkspaces(AppDaemonReapStaleWorkspacesRequest.with {
            $0.ttl.seconds = 315_576_000_001
        })
        #expect(throws: AppDaemonFailure.self) {
            try GRPCStoreMapping.mutationRequest(from: outOfRange)
        }
    }
}
#endif
