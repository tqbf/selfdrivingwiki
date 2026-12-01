#if os(macOS)
import Foundation
import SwiftProtobuf
import Testing
import WikiDaemonGRPC
import WikiDaemonGRPCContract

@Suite("App Daemon mutation reply mapping")
struct AppDaemonMutationReplyMappingTests {
    private static let outcomeJSON = #"{"stamp":{"requestID":"01JMUTSTAMP0000000000000AB","expectedEpoch":7},"status":"committed"}"#

    @Test("source reply events preserve typed targets and emission order")
    func sourceEventsPreserveTargetsAndOrder() throws {
        let resultJSON = Data(#"""
        {
          "source": {
            "id": "01JSOURCE000000000000000AB",
            "filename": "paper.pdf",
            "ext": "pdf",
            "byteSize": 1024,
            "createdAt": 1800000000,
            "updatedAt": 1800000001,
            "version": 1,
            "role": "primary"
          },
          "outcome": \#(Self.outcomeJSON),
          "events": [
            {"kind":"source","id":"01JSOURCE000000000000000AB","change":"created","seq":41},
            {"kind":"chat","id":"01JCHAT00000000000000000A","change":"updated","seq":42},
            {"kind":"log","id":"01JLOG00000000000000000A","change":"created","seq":43}
          ]
        }
        """#.utf8)

        let reply = try GRPCStoreMapping.mutationReply(
            operation: "addBytelessSource", resultJSON: resultJSON)
        guard case .addBytelessSource(let value) = reply else {
            Issue.record("Expected the typed addBytelessSource reply arm")
            return
        }

        #expect(value.source.id.value == "01JSOURCE000000000000000AB")
        #expect(value.source.hasMimeType == false)
        #expect(value.source.hasDisplayName == false)
        #expect(value.events.map(\.seq) == [41, 42, 43])
        #expect(value.events.map(\.kind) == [.created, .updated, .created])

        guard case .some(.source(let source)) = value.events[0].target else {
            Issue.record("First event should target a source")
            return
        }
        #expect(source.id.value == "01JSOURCE000000000000000AB")
        guard case .some(.chat(let chat)) = value.events[1].target else {
            Issue.record("Second event should target a chat")
            return
        }
        #expect(chat.id.value == "01JCHAT00000000000000000A")
        guard case .log(let log) = value.events[2].target else {
            Issue.record("Third event should target a log")
            return
        }
        #expect(log.id.value == "01JLOG00000000000000000A")
    }

    @Test("chat success fields omitted by an older executor decode as absent")
    func omittedChatSuccessOptionalsDecode() throws {
        let resultJSON = Data(#"""
        {
          "chat": {
            "id": "01JCHAT00000000000000000A",
            "kind": "edit",
            "title": "Research",
            "createdAt": 1800000000,
            "updatedAt": 1800000001,
            "messageCount": 0
          },
          "outcome": \#(Self.outcomeJSON),
          "events": []
        }
        """#.utf8)

        let reply = try GRPCStoreMapping.mutationReply(
            operation: "createChat", resultJSON: resultJSON)
        guard case .createChat(let value) = reply else {
            Issue.record("Expected the typed createChat reply arm")
            return
        }

        #expect(value.chat.id.value == "01JCHAT00000000000000000A")
        #expect(value.chat.hasModelProviderID == false)
        #expect(value.chat.hasModelID == false)
        #expect(value.chat.hasAcpSessionID == false)
        #expect(value.events.isEmpty)
    }

    @Test("Persisted chat turn replies preserve submission, state, and usage", arguments: TurnReply.allCases)
    func persistedChatTurnFieldsArePreserved(_ arm: TurnReply) throws {
        let resultJSON = Data(#"""
        {
          "turn": {
            "chatID": "chat-1",
            "ordinal": 2,
            "submission": {
              "commandID": "command-1",
              "turnID": "turn-2",
              "userText": "Compare these references",
              "contextReferences": [
                {"page":{"id":"page-1"}},
                {"source":{"id":"source-1"}},
                {"chat":{"id":"chat-2"}}
              ],
              "submittedAt": 821692800.5
            },
            "state": "\#(arm.stateJSON)",
            "usage": {
              "inputTokens": 12,
              "outputTokens": 0,
              "cacheReadTokens": 3,
              "cacheWriteTokens": 4,
              "cost": 0.012345678901234567890123,
              "currency": "USD"
            }
          },
          "outcome": \#(Self.outcomeJSON),
          "events": []
        }
        """#.utf8)
        let reply = try GRPCStoreMapping.mutationReply(operation: arm.rawValue, resultJSON: resultJSON)
        let mapped: AppDaemonPersistedChatTurn
        switch (arm, reply) {
        case (.cancel, .cancelUnclaimedPersistedChatTurn(let value)):
            try #require(value.hasTurn)
            mapped = value.turn
        case (.submitted, .markPersistedChatTurnProviderSubmitted(let value)):
            try #require(value.hasTurn)
            mapped = value.turn
        case (.usage, .updatePersistedChatTurnUsage(let value)):
            try #require(value.hasTurn)
            mapped = value.turn
        default:
            Issue.record("Expected the reply arm for \(arm.rawValue)")
            return
        }

        let turn = try AppDaemonPersistedChatTurn(serializedBytes: mapped.serializedData())
        #expect(turn.chatID.value == "chat-1")
        #expect(turn.ordinal == 2)
        #expect(turn.state == arm.state)
        try #require(turn.hasSubmission)
        #expect(turn.submission.commandID.value == "command-1")
        #expect(turn.submission.turnID.value == "turn-2")
        #expect(turn.submission.userText == "Compare these references")
        #expect(turn.submission.submittedAt.seconds == 1_800_000_000)
        #expect(turn.submission.submittedAt.nanos == 500_000_000)
        #expect(turn.submission.contextReferences == [
            .with { $0.page.value = "page-1" },
            .with { $0.source.value = "source-1" },
            .with { $0.chat.value = "chat-2" },
        ])
        try #require(turn.hasUsage)
        #expect(turn.usage.inputTokens == 12)
        #expect(turn.usage.hasOutputTokens)
        #expect(turn.usage.outputTokens == 0)
        #expect(!turn.usage.hasThoughtTokens)
        #expect(turn.usage.cacheReadTokens == 3)
        #expect(turn.usage.cacheWriteTokens == 4)
        #expect(turn.usage.costDecimal == "0.012345678901234567890123")
        #expect(turn.usage.hasCost)
        #expect(turn.usage.currency == "USD")
    }

    enum TurnReply: String, CaseIterable {
        case cancel = "cancelUnclaimedPersistedChatTurn"
        case submitted = "markPersistedChatTurnProviderSubmitted"
        case usage = "updatePersistedChatTurnUsage"

        var stateJSON: String { self == .cancel ? "cancelled" : "providerSubmitted" }
        var state: AppDaemonChatTurnPersistenceState { self == .cancel ? .cancelled : .providerSubmitted }
    }

    @Test("Cancellation without a turn preserves absent turn")
    func cancellationWithoutTurn() throws {
        let json = Data(#"{"outcome":\#(Self.outcomeJSON),"events":[]}"#.utf8)
        let reply = try GRPCStoreMapping.mutationReply(
            operation: TurnReply.cancel.rawValue, resultJSON: json)
        guard case .cancelUnclaimedPersistedChatTurn(let value) = reply else {
            Issue.record("Expected the cancellation reply arm")
            return
        }
        #expect(!value.hasTurn)
    }

    @Test("markFetchComplete preserves explicit false and omitted didAdvance")
    func didAdvancePresenceIsPreserved() throws {
        let explicitFalse = Data(#"""
        {
          "didAdvance": false,
          "outcome": \#(Self.outcomeJSON),
          "events": []
        }
        """#.utf8)
        let omitted = Data(#"""
        {
          "outcome": \#(Self.outcomeJSON),
          "events": []
        }
        """#.utf8)

        let falseReply = try GRPCStoreMapping.mutationReply(
            operation: "markFetchComplete", resultJSON: explicitFalse)
        guard case .markFetchComplete(let falseValue) = falseReply else {
            Issue.record("Expected the typed markFetchComplete reply arm")
            return
        }
        #expect(falseValue.didAdvance == false)

        let omittedReply = try GRPCStoreMapping.mutationReply(
            operation: "markFetchComplete", resultJSON: omitted)
        guard case .markFetchComplete(let omittedValue) = omittedReply else {
            Issue.record("Expected the typed markFetchComplete reply arm")
            return
        }
        #expect(omittedValue.hasDidAdvance == false)
    }
}
#endif
