#if os(macOS)
import Foundation
import GRPCCore
import SwiftProtobuf
import Testing
import WikiCtlCore
import WikiDaemonContract
import WikiDaemonGRPC
import WikiDaemonGRPCContract
@testable import WikiFSCore
import WikiFSEngine
@testable import wikid

@Suite(.serialized, .timeLimit(.minutes(3)))
struct GRPCChatStoreTests {
    private struct LegacyReplyTimeout: Error {}

    private struct Fixture {
        let directory: URL
        let daemon: WikiDaemon
        let exporter: WikiDaemonExporter
        let handlers: AppDaemonServiceProvider.Handlers
        let wiki: WikiID
        let session = DaemonSessionStore.SessionContext(
            credentialHex: String(repeating: "a", count: 64), connectionID: "chat-test-session")
        var wireWiki: AppDaemonWikiId { .with { $0.value = wiki.rawValue } }

        init() async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            directory = root
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let started: WikiDaemon
            do {
                try Self.installProvider(in: root)
                started = try await WikiDaemon.profileBackedForTesting(containerDirectory: root)
            }
            catch { Self.remove(root); throw error }
            daemon = started
            exporter = WikiDaemonExporter(daemon: started)
            handlers = makeGRPCStoreHandlers(daemon: started)
            do {
                let data = try #require(await started.createWiki(name: "Chat fixture"))
                wiki = try JSONDecoder().decode(WikiDescriptor.self, from: data).id
            } catch {
                await started.shutdown()
                Self.remove(root)
                throw error
            }
        }

        static let providerID = ProviderID(rawValue: "grpc-chat-fixture")
        static let modelID = ModelID(rawValue: "fixture-model")

        private static func installProvider(in directory: URL) throws {
            // A prompt stays active until StopChat closes the session. The script
            // can still acknowledge configuration changes while it is active.
            let script = #"""
            import json
            import sys

            for line in sys.stdin:
                request = json.loads(line)
                if "id" not in request or request.get("method") == "session/prompt":
                    continue
                method = request.get("method")
                result = {}
                if method == "initialize":
                    result = {"protocolVersion": 1, "agentCapabilities": {}, "authMethods": []}
                elif method == "session/new":
                    result = {"sessionId": "fixture-session"}
                elif method == "session/set_config_option":
                    params = request["params"]
                    result = {"configOptions": [{"id": params["configId"], "name": "Thinking",
                        "category": "thought_level", "kind": {"type": "select", "currentValue": params["value"],
                        "options": [{"value": "high", "name": "High"}]}}]}
                print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
            """#
            let url = directory.appendingPathComponent("chat-fixture.py")
            try script.write(to: url, atomically: true, encoding: .utf8)
            try AgentProvidersConfig(providers: [
                AgentProvider(id: providerID, label: "Chat fixture",
                    command: ["/usr/bin/python3", url.path], enabled: true, isDefault: true)
            ], selectedModelIds: [providerID.rawValue: modelID]).save(to: directory)
        }

        func cleanup() async {
            await daemon.shutdown()
            Self.remove(directory)
        }

        private static func remove(_ directory: URL) {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Chat fixture cleanup failed: \(error)") }
        }

        func stateRequest(_ id: ChatID) -> AppDaemonGetChatSessionStateRequest {
            .with { $0.wikiID = wireWiki; $0.chatID.value = id.rawValue }
        }

        func legacy(_ invoke: (@escaping (Data) -> Void) -> Void) async throws -> Data {
            let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(1))
            invoke { data in
                continuation.yield(data)
                continuation.finish()
            }
            return try await withThrowingTaskGroup(of: Data.self) { group in
                group.addTask {
                    for await data in stream { return data }
                    throw CancellationError()
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(5))
                    throw LegacyReplyTimeout()
                }
                defer { group.cancelAll() }
                return try #require(try await group.next())
            }
        }
    }

    private func withFixture(_ run: (Fixture) async throws -> Void) async throws {
        let fixture = try await Fixture()
        do { try await run(fixture) }
        catch {
            await fixture.cleanup()
            throw error
        }
        await fixture.cleanup()
    }

    private func capabilityMismatch(_ message: String, _ run: () async throws -> Void) async throws {
        do {
            try await run()
            Issue.record("Expected capabilityMismatch: \(message)")
        } catch let failure as AppDaemonFailure {
            #expect(failure.code == .capabilityMismatch)
            #expect(failure.message == message)
        }
    }

    @Test func unsupportedRequestShapesReturnTypedFailures() async throws {
        try await withFixture { f in
            let h = f.handlers
            let s = f.session
            let store = try await f.daemon.domainCommandStore(wikiID: f.wiki)
            let chat = try await store.createChat(kind: .edit, title: "Existing chat")
            do {
                _ = try await h.submitChatTurn(s, .with {
                    $0.wikiID = f.wireWiki; $0.existing.value = chat.id.rawValue
                })
                Issue.record("Expected missing submission to be rejected")
            } catch let failure as AppDaemonFailure {
                #expect(failure.code == .invalidRequest)
                #expect(failure.message == "SubmitChatTurn requires a submission")
            }
            // GetChatDiagnostics requires the exporter semantics version.
            do {
                _ = try await h.getChatDiagnostics(s, .with { $0.chatID.value = chat.id.rawValue })
                Issue.record("Expected the missing version to be rejected")
            } catch let failure as AppDaemonFailure {
                #expect(failure.code == .invalidRequest)
                #expect(failure.message == "GetChatDiagnostics requires a version")
            }
            // An unsupported version rides as DATA, exactly like the legacy
            // boundary: the version-failure snapshot carries no export
            // binding, so there is nothing to acknowledge.
            let staleVersionReply = try await h.getChatDiagnostics(s, .with {
                $0.chatID.value = chat.id.rawValue
                $0.version = UInt32(ChatDiagnosticTypes.currentVersion) + 1
            })
            #expect(staleVersionReply.exportReference.isEmpty)
            let staleEnvelope = try JSONDecoder().decode(
                ChatDiagnosticSnapshotEnvelope.self,
                from: Data(staleVersionReply.snapshotEnvelope))
            #expect(staleEnvelope.events.map(\.outcome) == [.versionFailure])

            // ResetChatDiagnostics acknowledges a bound export; without an
            // outstanding export it is a typed mismatch, never a drain.
            do {
                _ = try await h.resetChatDiagnostics(s, .with {
                    $0.processIdentity = "fixture-process"; $0.exportReference = "fixture-export"
                    $0.version = UInt32(ChatDiagnosticTypes.currentVersion)
                })
                Issue.record("Expected the unbound acknowledgement to be rejected")
            } catch let failure as AppDaemonFailure {
                #expect(failure.code == .capabilityMismatch)
                #expect(failure.message == "ResetChatDiagnostics has no outstanding export to acknowledge")
            }

            // ResolveChatPermission binds the decision to the pending
            // request; without a live session the forward surfaces as an
            // operation failure naming the session.
            do {
                _ = try await h.resolveChatPermission(s, .with {
                    $0.wikiID = f.wireWiki; $0.chatID.value = chat.id.rawValue
                    $0.requestID = "fixture-request"; $0.approve.optionID = "allow"
                })
                Issue.record("Expected the resolution without a live session to fail")
            } catch let failure as AppDaemonFailure {
                #expect(failure.code == .operationFailed)
                #expect(failure.message.contains("No live chat session"))
            }
        }
    }

    @Test func startRejectsThinkingOptionsWithoutCreatingChat() async throws {
        try await withFixture { f in
            let store = try await f.daemon.domainCommandStore(wikiID: f.wiki)
            try await capabilityMismatch("StartChat cannot map provider thinking options to the legacy single override") {
                _ = try await f.handlers.startChat(f.session, .with {
                    $0.wikiID = f.wireWiki; $0.firstMessage = "Rejected turn"
                    $0.thinkingOptions = ["thought_level": "high"]
                })
            }
            #expect(try await store.listAllChatsOrderedByID().isEmpty)
        }
    }

    @Test func lifecycleAndDurableFollowUpsMatchLegacyExporter() async throws {
        try await withFixture { f in
            let store = try await f.daemon.domainCommandStore(wikiID: f.wiki)
            let h = f.handlers
            let s = f.session
            let first = "First turn"
            let followUp = "Follow-up turn"
            let continuation = "Continue this chat"
            let option = "thought_level"
            let value = "high"
            let started = try await h.startChat(s, .with {
                $0.wikiID = f.wireWiki; $0.firstMessage = first
                $0.providerID = Fixture.providerID.rawValue; $0.modelID = Fixture.modelID.rawValue
            })
            let grpcID = ChatID(rawValue: started.chatID.value)
            let startData = try JSONEncoder().encode(ChatStartRequest(wikiID: f.wiki, firstMessage: first,
                providerId: Fixture.providerID, modelId: Fixture.modelID))
            let legacyStart = try JSONDecoder().decode(ChatStartReply.self, from: await f.legacy {
                f.exporter.startChat(request: startData, reply: $0)
            })
            #expect(legacyStart.error == nil)
            let legacyID = try #require(legacyStart.chatID)
            #expect(grpcID != legacyID)

            let grpc = try await h.getChatSessionState(s, f.stateRequest(grpcID))
            let legacy = try await legacyState(f, legacyID)
            #expect(grpc.turnState == .generating)
            #expect(legacy.activeTurn?.state == .responding)
            #expect(grpc.providerID == legacy.providerState.providerID?.rawValue)
            #expect(grpc.modelID == legacy.providerState.modelID?.rawValue)
            #expect(grpc.transcript.map(\.body) == (try legacy.transcriptOverlay.map(GRPCStoreMapping.chatTranscriptRow)).map(\.body))
            #expect(!grpc.hasRunMetadata)

            _ = try await h.setChatConfigOption(s, .with {
                $0.wikiID = f.wireWiki; $0.chatID = started.chatID
                $0.optionID = option; $0.valueID = value
            })
            let config = try JSONEncoder().encode(ChatConfigOptionRequest(wikiID: f.wiki, chatID: legacyID,
                option: option, value: value))
            try await legacySuccess(f) { f.exporter.setChatConfigOption(request: config, reply: $0) }
            // The gRPC snapshot has no field for the selected config value.
            // Verify the provider-confirmed selection in both persisted chats.
            for id in [grpcID, legacyID] {
                let chat = try await store.getChat(id: id)
                #expect(chat.effectiveThinkingOptionID?.rawValue == value)
            }
            let configured = try await h.getChatSessionState(s, f.stateRequest(grpcID))
            #expect(!configured.hasRunMetadata)

            _ = try await h.stopChat(s, .with { $0.wikiID = f.wireWiki; $0.chatID = started.chatID })
            let stop = try JSONEncoder().encode(ChatStopRequest(wikiID: f.wiki, chatID: legacyID))
            _ = try await f.legacy { receive in f.exporter.stopChat(request: stop) { receive(Data()) } }
            let stopped = try await h.getChatSessionState(s, f.stateRequest(grpcID))
            #expect(stopped.lifecycle == .closed)
            #expect((try await legacyState(f, legacyID)).lifecycle == .closed)

            _ = try await h.continueChat(s, .with {
                $0.wikiID = f.wireWiki; $0.chatID = started.chatID; $0.userText = continuation
            })
            let resume = try JSONEncoder().encode(ChatContinueRequest(wikiID: f.wiki, chatID: legacyID, message: continuation))
            try await legacySuccess(f) { f.exporter.continueChat(request: resume, reply: $0) }

            _ = try await h.sendChatMessage(s, .with {
                $0.wikiID = f.wireWiki; $0.chatID = started.chatID; $0.userText = followUp
            })
            let send = try JSONEncoder().encode(ChatMessageRequest(wikiID: f.wiki, chatID: legacyID, message: followUp))
            try await legacySuccess(f) { f.exporter.sendChatMessage(request: send, reply: $0) }

            for id in [grpcID, legacyID] {
                let page = try await store.readChatTranscriptPage(chatID: id, after: nil, limit: 20)
                let messages = page.items.compactMap { row -> String? in
                    guard case .message(let message) = row.item, message.role == .user else { return nil }
                    return message.text
                }
                #expect(messages == [first, continuation, followUp])
                let chat = try await store.getChat(id: id)
                #expect(chat.modelProviderId == Fixture.providerID)
                #expect(chat.modelId == Fixture.modelID)
                #expect(chat.configuredThinkingOptionID?.rawValue == value)
            }
        }
    }

    @Test func structuredDraftSubmissionPersistsAndRehydrates() async throws {
        try await withFixture { f in
            let submission = ChatTurnSubmission(
                commandID: .init(rawValue: ULID.generate()), turnID: .init(rawValue: ULID.generate()),
                userText: "Compare these references", contextReferences: [
                    .source(.init(rawValue: ULID.generate())), .page(.init(rawValue: ULID.generate()))
                ], submittedAt: Date(timeIntervalSince1970: 1_750_000_000))
            let reply = try await f.handlers.submitChatTurn(f.session, .with {
                $0.wikiID = f.wireWiki
                $0.submission = GRPCChatSubmission.encode(submission)
                $0.draft.providerID = Fixture.providerID.rawValue
                $0.draft.modelID = Fixture.modelID.rawValue
                $0.draft.thinkingOptions[GRPCChatSubmission.thinkingSelectionKey] = "high"
            })
            let id = ChatID(rawValue: reply.chatID.value)
            let store = try await f.daemon.domainCommandStore(wikiID: f.wiki)
            let turns = try await store.listPersistedChatTurns(chatID: id)
            #expect(turns.map(\.submission) == [submission])
            let chat = try await store.getChat(id: id)
            #expect(chat.modelProviderId == Fixture.providerID)
            #expect(chat.modelId == Fixture.modelID)
            #expect(chat.configuredThinkingOptionID?.rawValue == "high")
            let state = try await f.handlers.getChatSessionState(f.session, f.stateRequest(id))
            let projection = try ChatSyncSnapshotEnvelope.decodeData(state.syncSnapshotEnvelope).projection
            #expect(projection == (try await legacyState(f, id)))
            #expect(state.generation == projection.generation.rawValue)
            #expect(state.lastIncludedSequence == projection.lastIncludedSequence.rawValue)
            #expect(state.committedCursor.rawValue == projection.committedCursor.rawValue)
        }
    }

    private func legacyState(_ f: Fixture, _ id: ChatID) async throws -> ChatSyncProjection {
        let request = try JSONEncoder().encode(ChatSessionStateRequest(wikiID: f.wiki, chatID: id))
        return try ChatSyncSnapshotEnvelope.decodeData(await f.legacy {
            f.exporter.chatSessionState(request: request, reply: $0)
        }).projection
    }

    private func legacySuccess(_ f: Fixture, _ invoke: (@escaping (Data) -> Void) -> Void) async throws {
        let reply = try JSONDecoder().decode(ChatErrorReply.self, from: await f.legacy(invoke))
        try #require(reply.error == nil)
    }

    @Test func coordinatorDispatchesAuthenticatedGetChatSessionState() async throws {
        try await withFixture { f in
            let store = try await f.daemon.domainCommandStore(wikiID: f.wiki)
            let chat = try await store.createChat(kind: .edit, title: "Persisted chat")
            let sessions = DaemonSessionStore()
            let provider = DaemonGRPCAdmissionCoordinator.makeProvider(store: sessions, hub: DaemonRegistryEventHub(),
                listWikisHandler: { AppDaemonListWikisReply() }, registryMutations: f.handlers)
            sessions.seedBootstrapForFixtures(bootstrapHex: String(repeating: "b", count: 64),
                sessionHex: f.session.credentialHex, connectionID: f.session.connectionID)
            let request = f.stateRequest(chat.id)
            let reply = try await provider.getChatSessionState(request: .init(
                metadata: ["authorization": "Bearer \(f.session.credentialHex)"], message: request),
                context: .init(descriptor: .init(fullyQualifiedService: "wikid.appdaemon.v1.AppDaemon", method: "GetChatSessionState"),
                               remotePeer: "fixture", localPeer: "fixture", cancellation: .init()))
            let message = try reply.message
            #expect(message.lifecycle == .closed)
            #expect(message.turnState == .idle)
            #expect(!message.hasRunMetadata)
        }
    }
}
#endif
