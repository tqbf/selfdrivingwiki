#if os(macOS)
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiFSTypes

public enum GRPCChatSubmission {
    public static let thinkingSelectionKey = "configured_thinking_option_id"

    public static func encode(_ submission: ChatTurnSubmission) -> AppDaemonChatTurnSubmission {
        .with {
            $0.commandID = submission.commandID.rawValue
            $0.turnID = submission.turnID.rawValue
            $0.userText = submission.userText
            $0.submittedAt = .init(date: submission.submittedAt)
            $0.references = submission.contextReferences.map { reference in
                .with {
                    switch reference {
                    case .page(let id): $0.page.value = id.rawValue
                    case .source(let id): $0.source.value = id.rawValue
                    case .chat(let id): $0.chat.value = id.rawValue
                    }
                }
            }
        }
    }

    public static func decode(_ wire: AppDaemonChatTurnSubmission) throws -> ChatTurnSubmission {
        let invalid = AppDaemonFailure(code: .invalidRequest, message: "Invalid chat turn submission")
        guard !wire.commandID.isEmpty, !wire.turnID.isEmpty, wire.hasSubmittedAt else { throw invalid }
        let references: [ChatContextReference] = try wire.references.map {
            switch $0.reference {
            case .page(let id): return .page(try GRPCStoreMapping.queueLintPageID(id))
            case .source(let id): return .source(try GRPCStoreMapping.queueSourceID(id))
            case .chat(let id): return .chat(try GRPCStoreMapping.chatID(id, operation: "SubmitChatTurn"))
            case nil: throw invalid
            }
        }
        return .init(commandID: .init(rawValue: wire.commandID), turnID: .init(rawValue: wire.turnID), userText: wire.userText, contextReferences: references, submittedAt: wire.submittedAt.date)
    }
}
#endif
