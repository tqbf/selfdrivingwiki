#if os(macOS)
import Foundation
import SwiftProtobuf
import WikiDaemonGRPCContract
import WikiFSTypes

extension GRPCStoreMapping {
    public static func chatCount<T: FixedWidthInteger>(_ value: Int, operation: String) throws -> T {
        guard let count = T(exactly: value) else {
            throw AppDaemonFailure(code: .storeUnexpected, message: "Invalid \(operation) count")
        }
        return count
    }

    /// Map a legacy diagnostics snapshot to the typed reply. The bytes
    /// envelope carries the FULL legacy snapshot — event envelopes,
    /// generated-at, dropped record AND byte counts, summary map — while the
    /// typed fields summarize it for non-legacy consumers. `exportReference`
    /// is present only when the daemon actually served an export; the reset
    /// acknowledgement echoes it.
    public static func chatDiagnosticsReply(
        snapshot: ChatDiagnosticSnapshotEnvelope,
        exportReference: String?
    ) throws -> AppDaemonGetChatDiagnosticsReply {
        let envelopeData: Data
        do {
            envelopeData = try JSONEncoder().encode(snapshot)
        } catch {
            DebugLog.store("GetChatDiagnostics snapshot encoding failed: \(error)")
            throw AppDaemonFailure(code: .storeUnexpected, message: "GetChatDiagnostics snapshot encoding failed")
        }
        let version: UInt32 = try chatCount(snapshot.version, operation: "GetChatDiagnostics version")
        let droppedCount: UInt64 = try chatCount(snapshot.droppedRecordCount, operation: "GetChatDiagnostics dropped count")
        return .with {
            $0.version = version
            $0.processIdentity = snapshot.process.instanceID.uuidString
            $0.entries = snapshot.events.map { event in
                .with {
                    $0.at = .init(date: event.timestamp)
                    $0.stage = event.stage.rawValue
                    $0.outcome = event.outcome.rawValue
                    if let fingerprint = event.payload.correlation.content {
                        $0.fingerprintReference = fingerprint.digest
                    }
                }
            }
            $0.droppedCount = droppedCount
            if let exportReference { $0.exportReference = exportReference }
            $0.snapshotEnvelope = envelopeData
        }
    }

    public static func chatUsage(input: Int, output: Int, total: Int) throws -> AppDaemonChatUsage {
        let operation = "GetChatSessionState token"
        var usage = AppDaemonChatUsage()
        usage.inputTokens = try chatCount(input, operation: operation)
        usage.outputTokens = try chatCount(output, operation: operation)
        usage.totalTokens = try chatCount(total, operation: operation)
        return usage
    }

    public static func chatTranscriptRow(_ item: ChatTranscriptItem) throws -> AppDaemonChatTranscriptRow {
        let row: AppDaemonQueueTranscriptRow
        do {
            row = try queueTranscriptRow(item)
        } catch {
            throw AppDaemonFailure(code: .storeUnexpected, message: "Invalid GetChatSessionState transcript timestamp")
        }
        return .with {
            $0.turnID = item.turnID?.rawValue ?? ""
            $0.role = switch row.role {
            case .user: .user
            case .assistant: .assistant
            case .tool: .tool
            case .system: .system
            default: .unspecified
            }
            $0.body = row.body
            $0.createdAt = row.createdAt
            if row.hasToolName { $0.toolName = row.toolName }
        }
    }

    public static func chatFailure(_ error: any Error, operation: String) -> AppDaemonFailure {
        if let failure = error as? AppDaemonFailure { return failure }
        DebugLog.store("\(operation) failed: \(error)")
        // Keep the typed reason visible: chat errors carry safe generic
        // descriptions (midGeneration, noSession, emptyMessage, …).
        return AppDaemonFailure(code: .operationFailed, message: "\(operation) failed: \(error.localizedDescription)")
    }

    public static func decodeChatReply<Reply: Decodable>(
        _ type: Reply.Type, from data: Data, operation: String
    ) throws -> Reply {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            DebugLog.store("\(operation) reply decode failed: \(error)")
            throw AppDaemonFailure(code: .invalidEnvelope, message: "Invalid \(operation) daemon reply")
        }
    }

    public static func checkChatReply(error: String?, operation: String) throws {
        if let error {
            DebugLog.store("\(operation) daemon rejected the request: \(error)")
            throw AppDaemonFailure(code: .operationFailed, message: "\(operation) failed in the daemon")
        }
    }
}
#endif
