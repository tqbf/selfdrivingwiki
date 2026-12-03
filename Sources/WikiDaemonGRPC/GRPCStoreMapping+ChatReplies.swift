#if os(macOS)
import Foundation
import WikiDaemonGRPCContract
import WikiFSTypes

extension GRPCStoreMapping {
    public static func chatCount<T: FixedWidthInteger>(_ value: Int, operation: String) throws -> T {
        guard let count = T(exactly: value) else {
            throw AppDaemonFailure(code: .storeUnexpected, message: "Invalid \(operation) count")
        }
        return count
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
