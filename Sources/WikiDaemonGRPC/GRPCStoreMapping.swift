#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiDaemonGRPCContract

/// The store envelope codec for the gRPC workload route.
///
/// The wire is typed Protobuf (the four `Store*` envelope RPCs, one typed
/// message per operation). The daemon's store executor
/// (`DaemonStoreCommandExecutor`, reached through
/// `WikiDaemon.storeOperationData`) is the shared application seam both
/// transports use; its envelope is the existing JSON `DaemonStoreRequest`
/// contract with per-operation Codable DTO payloads. This codec is the
/// narrow typed bridge between the two: the per-arm proto↔DTO mappings
/// live in the family extension files
/// (`GRPCStoreMapping+SmallRequests.swift`, `GRPCStoreMapping+SmallReplies.swift`, …),
/// one explicit field-by-field function per operation — never a generic
/// reflection pass and never opaque bytes on the wire.
public enum GRPCStoreMapping {
    /// The admission fingerprint is `SHA256(operationName ++ canonicalJSON)`.
    /// To resolve an outcome, compute the digest with the same encoding.
    public static func encodeLegacyRequest<Request: Encodable>(_ request: Request) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(request)
    }

    /// Build the executor-seam envelope (`DaemonStoreRequest` JSON) from
    /// typed parts. `stamp` is non-nil only for the stamped mutation family.
    public static func storeEnvelope(
        wikiID: String,
        operation: String,
        stamp: DaemonMutationStamp?,
        payload: Data?
    ) throws -> Data {
        let envelope = DaemonStoreRequest(
            wikiID: wikiID,
            operation: operation,
            stamp: stamp,
            payload: payload)
        return try JSONEncoder().encode(envelope)
    }

    /// Decode the executor's reply (`DaemonStoreReply` JSON). Returns the
    /// result JSON for the caller's proto reply mapping; a typed error
    /// envelope throws the mapped ``AppDaemonFailure`` so the stable numeric
    /// code rides in `ErrorDetails` on the gRPC status.
    public static func decodedResult(from replyData: Data) throws -> Data {
        let reply = try JSONDecoder().decode(DaemonStoreReply.self, from: replyData)
        if let error = reply.error {
            throw AppDaemonFailure(storeError: error)
        }
        guard let result = reply.result else {
            throw AppDaemonFailure(
                code: .storeUnexpected,
                message: "store reply carried neither result nor error")
        }
        return result
    }
}
#endif
