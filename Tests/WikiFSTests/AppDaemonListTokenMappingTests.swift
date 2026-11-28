#if os(macOS)
import Foundation
import Testing
import WikiDaemonContract
import WikiDaemonGRPC
import WikiDaemonGRPCContract

/// The StoreList wire carries the continuation token at the envelope level;
/// the executor probes each list payload for a flat `pageToken` key. This
/// pins the bridge: a token on the envelope MUST reach the executor payload,
/// and an absent token MUST leave the payload untouched (re-review finding:
/// the production wiring dropped every continuation token).
@Suite("App Daemon list continuation mapping")
struct AppDaemonListTokenMappingTests {

    @Test("envelope page token merges into the executor payload")
    func tokenMergesIntoPayload() throws {
        let request = AppDaemonStoreListRequest.with {
            $0.wikiID = .with { $0.value = "wiki-1" }
            $0.operation = .chatMessages(.with {
                $0.chatID = .with { $0.value = "chat-1" }
            })
            $0.pageToken = "tok-abc"
        }
        let (operation, payload) = try GRPCStoreMapping.listRequest(from: request)
        #expect(operation == DaemonStoreOperation.chatMessages.rawValue)
        guard let payload else {
            Issue.record("payload required")
            return
        }
        let object = try JSONSerialization.jsonObject(with: payload)
        let fields = try #require(object as? [String: Any])
        #expect(fields["pageToken"] as? String == "tok-abc")
        #expect(fields["chatID"] != nil, "DTO fields stay on the same flat object")
    }

    @Test("absent page token leaves the payload untouched")
    func absentTokenLeavesPayload() throws {
        let request = AppDaemonStoreListRequest.with {
            $0.wikiID = .with { $0.value = "wiki-1" }
            $0.operation = .listChats(AppDaemonListChatsRequest())
        }
        let (operation, payload) = try GRPCStoreMapping.listRequest(from: request)
        #expect(operation == DaemonStoreOperation.listChats.rawValue)
        guard let payload else {
            Issue.record("payload required")
            return
        }
        let object = try JSONSerialization.jsonObject(with: payload)
        let fields = try #require(object as? [String: Any])
        #expect(fields["pageToken"] == nil, "no continuation key on a first page")
    }

    @Test("a request without an operation is a typed rejection")
    func missingOperationIsTyped() {
        let request = AppDaemonStoreListRequest.with {
            $0.wikiID = .with { $0.value = "wiki-1" }
        }
        #expect(throws: AppDaemonFailure.self) {
            _ = try GRPCStoreMapping.listRequest(from: request)
        }
    }
}
#endif
