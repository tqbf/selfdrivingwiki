#if os(macOS)
import Foundation
import SwiftProtobuf
import WikiDaemonContract
import WikiDaemonGRPCContract

extension GRPCStoreMapping {
    public static func beginPayloadUploadReply(_ result: Data) throws -> AppDaemonBeginPayloadUploadReply {
        let reply = try JSONDecoder().decode(DaemonPayloadBeginReply.self, from: result)
        return .with { $0.uploadID = Data(reply.uploadID.utf8) }
    }

    public static func commitPayloadUploadReply(_ result: Data) throws -> AppDaemonCommitPayloadUploadReply {
        let reply = try JSONDecoder().decode(DaemonPayloadCommitReply.self, from: result)
        let hex = Array(reply.handle.sha256Hex.utf8)
        guard let size = UInt64(exactly: reply.handle.declaredByteCount), hex.count == 64 else {
            throw AppDaemonFailure(code: .storeUnexpected, message: "Invalid committed payload metadata")
        }
        var sha256 = Data()
        for index in stride(from: 0, to: hex.count, by: 2) {
            guard let byte = UInt8(String(decoding: hex[index...index + 1], as: UTF8.self), radix: 16) else {
                throw AppDaemonFailure(code: .storeUnexpected, message: "Invalid committed payload digest")
            }
            sha256.append(byte)
        }
        return .with {
            $0.handle = .with { $0.id = Data(reply.handle.id.utf8) }
            $0.size = size
            $0.sha256 = sha256
            $0.expiresAt = Google_Protobuf_Timestamp(date: reply.expiresAt)
        }
    }

    public static func readPayloadChunkReply(_ result: Data) throws -> AppDaemonReadPayloadChunkReply {
        let reply = try JSONDecoder().decode(DaemonPayloadReadReply.self, from: result)
        guard let size = UInt64(exactly: reply.totalByteCount),
              let count = UInt64(exactly: reply.chunkCount) else {
            throw AppDaemonFailure(code: .storeUnexpected, message: "Invalid payload read metadata")
        }
        return .with {
            $0.chunk = reply.bytes
            $0.totalSize = size
            $0.chunkCount = count
            $0.isFinal = reply.isFinal
        }
    }

    public static func resolveStoreOutcomeReply(_ result: Data) throws -> AppDaemonResolveStoreOutcomeReply {
        let reply = try JSONDecoder().decode(DaemonResolveOutcomeReply.self, from: result)
        switch reply.status {
        case .committed, .joined:
            guard let payload = reply.result else {
                throw AppDaemonFailure(code: .storeUnexpected, message: "Known store outcome has no reply payload")
            }
            return .with { $0.outcome = .known(.with { $0.originalReplyPayload = payload }) }
        case .outcomeUnknown:
            return .with { $0.outcome = .unknown(.init()) }
        }
    }

    /// Builds the wire bootstrap reply. The caller captures the event position
    /// before it reads the snapshot. A subscription that resumes from that
    /// position then receives every event after the snapshot.
    public static func storeSessionBootstrapReply(
        _ result: Data, daemonEpoch: UInt64,
        eventCursorEpoch: UInt64, eventCursorSequence: UInt64
    ) throws -> AppDaemonGetStoreSessionBootstrapReply {
        let reply = try JSONDecoder().decode(DaemonStoreSessionBootstrap.self, from: result)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // The legacy extraction claims are a Set. Sort their encoded forms
        // for stability; renderer claims already arrive in descriptor order.
        let extractionInputs = try reply.registeredExtractionInputs.claims.map { claim in
            String(decoding: try encoder.encode(ExtractionClaim(claim)), as: UTF8.self)
        }.sorted()
        let strategy = try reply.strategySnapshot.map {
            String(decoding: try encoder.encode($0), as: UTF8.self)
        }
        return .with {
            $0.registeredExtractionInputs = extractionInputs
            $0.registeredRendererSourceTypes = reply.registeredRendererSourceTypes.map(\.descriptorReference)
            $0.changeToken = reply.changeToken
            $0.daemonEpoch = daemonEpoch
            $0.eventCursorEpoch = eventCursorEpoch
            $0.eventCursorSequence = eventCursorSequence
            if let strategy { $0.strategyState = strategy }
        }
    }

    public static func storeSessionBootstrap(
        from reply: AppDaemonGetStoreSessionBootstrapReply
    ) throws -> DaemonStoreSessionBootstrap {
        let decoder = JSONDecoder()
        let claims = try reply.registeredExtractionInputs.map { encoded in
            let claim = try decoder.decode(ExtractionClaim.self, from: Data(encoded.utf8))
            return DaemonRegisteredExtractionInputs.Claim(
                kind: claim.kind, mimeTypes: Set(claim.mimeTypes),
                filenameExtensions: Set(claim.filenameExtensions), wantsAgentCleanup: claim.wantsAgentCleanup)
        }
        let strategy = reply.hasStrategyState
            ? try decoder.decode(DaemonStrategySnapshot.self, from: Data(reply.strategyState.utf8))
            : nil
        // The wire carries references only, not renderer presentation or routing metadata.
        let renderers = reply.registeredRendererSourceTypes.sorted().map { reference in
            DaemonRendererSourceClaim(descriptorReference: reference, displayName: "",
                                      canonicalMIMEType: "", mimeAliases: [], filenameExtensions: [])
        }
        // The legacy DTO requires a token; the empty string represents a missing wire token.
        return .init(registeredExtractionInputs: .init(claims: Set(claims)),
                     registeredRendererSourceTypes: renderers,
                     changeToken: reply.hasChangeToken ? reply.changeToken : "", strategySnapshot: strategy)
    }

    private struct ExtractionClaim: Codable {
        let kind: String
        let mimeTypes: [String]
        let filenameExtensions: [String]
        let wantsAgentCleanup: Bool

        init(_ claim: DaemonRegisteredExtractionInputs.Claim) {
            kind = claim.kind
            mimeTypes = claim.mimeTypes.sorted()
            filenameExtensions = claim.filenameExtensions.sorted()
            wantsAgentCleanup = claim.wantsAgentCleanup
        }
    }
}
#endif
