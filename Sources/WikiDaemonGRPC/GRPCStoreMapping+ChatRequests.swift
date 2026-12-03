#if os(macOS)
import WikiDaemonGRPCContract
import WikiFSTypes

extension GRPCStoreMapping {
    public static func chatWikiID(_ id: AppDaemonWikiId?, operation: String) throws -> WikiID {
        guard let id, !id.value.isEmpty else {
            throw AppDaemonFailure(code: .invalidRequest, message: "\(operation) requires a wiki ID")
        }
        return WikiID(rawValue: id.value)
    }

    public static func chatID(_ id: AppDaemonChatId?, operation: String) throws -> ChatID {
        guard let id, !id.value.isEmpty else {
            throw AppDaemonFailure(code: .invalidRequest, message: "\(operation) requires a chat ID")
        }
        return ChatID(rawValue: id.value)
    }

    public static func chatRequired(_ value: String, field: String, operation: String) throws -> String {
        guard !value.isEmpty else {
            throw AppDaemonFailure(code: .invalidRequest, message: "\(operation) requires \(field)")
        }
        return value
    }
}
#endif
