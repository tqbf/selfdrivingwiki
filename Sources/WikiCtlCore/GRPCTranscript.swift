#if os(macOS)
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiFSTypes

public enum GRPCTranscript {
    private static let roles: [(ChatTranscriptMessageRole, AppDaemonChatTranscriptMessageRole)] = [(.user, .user), (.assistant, .assistant), (.reasoning, .reasoning)]
    private static let statuses: [(ChatToolCallStatus, AppDaemonChatToolCallStatus)] = [(.pending, .pending), (.running, .running), (.completed, .completed), (.failed, .failed), (.cancelled, .cancelled)]
    private static let kinds: [(ChatSystemNoticeKind, AppDaemonChatSystemNoticeKind)] = [(.session, .session), (.recovery, .recovery), (.queue, .queue), (.diagnostics, .diagnostics)]
    private static let categories: [(ChatTurnFailureCategory, AppDaemonChatTurnFailureCategory)] = [(.cancelled, .cancelled), (.interrupted, .interrupted), (.runtimeError, .runtimeError), (.permissionDenied, .permissionDenied), (.transportError, .transportError)]

    private static var invalid: AppDaemonFailure {
        AppDaemonFailure(code: .unavailable, message: "Invalid typed transcript item")
    }

    public static func encode(_ item: ChatTranscriptItem) throws -> AppDaemonChatTranscriptItem {
        var wire = AppDaemonChatTranscriptItem()
        switch item {
        case .message(let value):
            guard let role = roles.first(where: { $0.0 == value.role })?.1 else { throw invalid }
            wire.message = .with {
                $0.messageID = value.messageID.rawValue
                $0.turnID.value = value.turnID.rawValue
                $0.role = role
                $0.text = value.text
                $0.createdAt = .init(date: value.createdAt)
            }
        case .toolCall(let value):
            guard let status = statuses.first(where: { $0.0 == value.status })?.1 else { throw invalid }
            wire.toolCall = .with {
                $0.toolCallID = value.toolCallID.rawValue
                $0.turnID.value = value.turnID.rawValue
                $0.toolName = value.toolName
                $0.status = status
                if let detail = value.detail { $0.detail = detail }
                if let output = value.output { $0.output = output }
                if let id = value.permissionRequestID { $0.permissionRequestID = id.rawValue }
                $0.updatedAt = .init(date: value.updatedAt)
            }
        case .systemNotice(let value):
            guard let kind = kinds.first(where: { $0.0 == value.kind })?.1 else { throw invalid }
            wire.systemNotice = .with {
                $0.noticeID = value.noticeID.rawValue
                if let id = value.turnID { $0.turnID.value = id.rawValue }
                $0.kind = kind
                $0.title = value.title
                $0.message = value.message
                $0.createdAt = .init(date: value.createdAt)
            }
        case .turnFailure(let value):
            guard let category = categories.first(where: { $0.0 == value.category })?.1 else { throw invalid }
            wire.turnFailure = .with {
                $0.failureID = value.failureID.rawValue
                $0.turnID.value = value.turnID.rawValue
                $0.category = category
                $0.message = value.message
                $0.createdAt = .init(date: value.createdAt)
            }
        }
        return wire
    }

    public static func decode(_ wire: AppDaemonChatTranscriptItem) throws -> ChatTranscriptItem {
        switch wire.item {
        case .message(let value):
            guard value.hasTurnID, value.hasCreatedAt, let role = roles.first(where: { $0.1 == value.role })?.0 else { throw invalid }
            return .message(.init(messageID: .init(rawValue: value.messageID), turnID: .init(rawValue: value.turnID.value), role: role, text: value.text, createdAt: value.createdAt.date))
        case .toolCall(let value):
            guard value.hasTurnID, value.hasUpdatedAt, let status = statuses.first(where: { $0.1 == value.status })?.0 else { throw invalid }
            return .toolCall(.init(toolCallID: .init(rawValue: value.toolCallID), turnID: .init(rawValue: value.turnID.value), toolName: value.toolName, status: status, detail: value.hasDetail ? value.detail : nil, output: value.hasOutput ? value.output : nil, permissionRequestID: value.hasPermissionRequestID ? .init(rawValue: value.permissionRequestID) : nil, updatedAt: value.updatedAt.date))
        case .systemNotice(let value):
            guard value.hasCreatedAt, let kind = kinds.first(where: { $0.1 == value.kind })?.0 else { throw invalid }
            return .systemNotice(.init(noticeID: .init(rawValue: value.noticeID), turnID: value.hasTurnID ? .init(rawValue: value.turnID.value) : nil, kind: kind, title: value.title, message: value.message, createdAt: value.createdAt.date))
        case .turnFailure(let value):
            guard value.hasTurnID, value.hasCreatedAt, let category = categories.first(where: { $0.1 == value.category })?.0 else { throw invalid }
            return .turnFailure(.init(failureID: .init(rawValue: value.failureID), turnID: .init(rawValue: value.turnID.value), category: category, message: value.message, createdAt: value.createdAt.date))
        case nil: throw invalid
        }
    }
}
#endif
