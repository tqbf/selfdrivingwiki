#if os(macOS)
import Foundation
import SwiftProtobuf
import WikiDaemonContract
import WikiDaemonGRPCContract
import WikiFSTypes

extension GRPCStoreMapping {
    public static func queueOwnership(epoch: QueueOwnershipEpoch, state: QueueDaemonHostState) -> AppDaemonQueueOwnership {
        .with {
            $0.epoch.value = epoch.rawValue
            $0.hostState = switch state {
            case .serving: .serving
            case .relinquishing: .relinquishing
            case .relinquished: .relinquished
            case .shutdownBlocked: .shutdownBlocked
            }
        }
    }

    public static func queueCount(_ value: Int, operation: String) throws -> UInt64 {
        guard let count = UInt64(exactly: value) else {
            throw AppDaemonFailure(code: .storeUnexpected, message: "Invalid \(operation) count")
        }
        return count
    }

    public static func queueTimestamp(milliseconds: Int64, operation: String) throws -> Google_Protobuf_Timestamp {
        var (seconds, remainder) = milliseconds.quotientAndRemainder(dividingBy: 1_000)
        if remainder < 0 {
            seconds -= 1
            remainder += 1_000
        }
        guard (-62_135_596_800...253_402_300_799).contains(seconds),
              let nanos = Int32(exactly: remainder * 1_000_000) else {
            throw AppDaemonFailure(code: .storeUnexpected, message: "Invalid \(operation) timestamp")
        }
        return .with { $0.seconds = seconds; $0.nanos = nanos }
    }

    public static func queueTranscriptRow(_ item: ChatTranscriptItem) throws -> AppDaemonQueueTranscriptRow {
        var row = AppDaemonQueueTranscriptRow()
        let date: Date
        switch item {
        case .message(let message):
            // The proto Role has no REASONING value, so reasoning maps to assistant.
            row.role = message.role == .user ? .user : .assistant
            row.body = message.text
            date = message.createdAt
        case .toolCall(let tool):
            row.role = .tool
            row.toolName = tool.toolName
            row.body = [tool.detail, tool.output].compactMap { $0 }.joined(separator: "\n")
            date = tool.updatedAt
        case .systemNotice(let notice):
            row.role = .system
            // The proto row has no title field, so only the notice message is preserved.
            row.body = notice.message
            date = notice.createdAt
        case .turnFailure(let failure):
            row.role = .system
            row.body = failure.message
            date = failure.createdAt
        }
        guard let milliseconds = Int64(exactly: (date.timeIntervalSince1970 * 1_000).rounded()) else {
            throw AppDaemonFailure(code: .storeUnexpected, message: "Invalid LoadQueueTranscript timestamp")
        }
        row.createdAt = try queueTimestamp(milliseconds: milliseconds, operation: "LoadQueueTranscript")
        return row
    }

    public static func queueFailure(_ error: any Error, operation: String) -> AppDaemonFailure {
        guard let error = error as? QueueRPCError else {
            DebugLog.store("\(operation) failed: \(error)")
            return AppDaemonFailure(code: .operationFailed, message: "\(operation) failed: \(error.localizedDescription)")
        }
        let code: AppDaemonFailure.Code = switch error.code {
        case .ownershipTransition: .queueOwnershipTransition
        case .invalidRequest, .unsupportedVersion: .invalidRequest
        case .invalidEnvelope: .invalidEnvelope
        case .unavailable: .unavailable
        case .operationFailed: .operationFailed
        }
        let blockerDetails: String
        if let activeItemIDs = error.ownership?.activeItemIDs, !activeItemIDs.isEmpty {
            blockerDetails = "; active item IDs: \(activeItemIDs.joined(separator: ", "))"
        } else {
            blockerDetails = ""
        }
        return AppDaemonFailure(code: code, message: "\(operation) failed: \(error.message)\(blockerDetails)")
    }
}
#endif
