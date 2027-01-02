#if os(macOS)
import CryptoKit
import Dispatch
import Foundation
import Synchronization
import Testing
@testable import WikiCtlCore
import WikiDaemonContract
@testable import WikiDaemonGRPC
import WikiDaemonGRPCContract
@testable import WikiFS
@testable import WikiFSCore
import WikiFSEngine
@testable import wikid

/// The wiki.api.v1 read seams wired to the same store handlers the
/// app–daemon fixture serves: the adopted GetPage/ListPages reads answer
/// through the same daemon the fixture drives, and the pinned body read
/// resolves versions from the daemon's per-wiki store. Shared by the gRPC
/// transport fixtures that mount a listener (D4 adoption fixtures).
func fixtureWikiApiReads(
    handlers: AppDaemonServiceProvider.Handlers, daemon: WikiDaemon
) -> WikiApiServiceProvider.Reads {
    .init(
        listWikis: { _ in AppDaemonListWikisReply() },
        // The production GetPage wiring: ONE dispatch (``getPageRead``)
        // serves the reply and the head version id it publishes.
        getPage: { caller, request in
            let (reply, headVersionID) = try await getPageRead(
                daemon, session: caller.daemonScopeContext, request: request)
            return WikiApiServiceProvider.PageRead(
                reply: reply, headVersionID: headVersionID)
        },
        listPages: { caller, request in try await handlers.listPages(caller.daemonScopeContext, request) },
        readContent: { _, wikiID, target in
            guard case .pageBody(let pageID, let versionID) = target else { return nil }
            let store = try await daemon.domainCommandStore(wikiID: WikiID(rawValue: wikiID))
            let text: String?
            if let versionID {
                text = try await store.pageVersionBody(
                    versionID: PageVersionID(rawValue: versionID))
            } else {
                text = try await store.getPage(
                    id: PageID(rawValue: pageID)).bodyMarkdown
            }
            guard let text else { return nil }
            let bytes = Data(text.utf8)
            return WikiApiServiceProvider.ContentBytes(
                data: bytes, totalSize: UInt64(bytes.count))
        })
    }

@Suite(.serialized, .timeLimit(.minutes(3)))
struct GRPCStoreDispatchTests {
    private static let noRequestDTO: Set<DaemonStoreOperation> = [
        .getWikiIndex, .getWikiStrategy, .missingChatEmbeddingWork,
        .missingPageEmbeddingWork, .missingSourceEmbeddingWork,
    ]

    private struct Timeout: Error {}

    @Test func transcriptPageMapsAllItemKindsAndWrapperFields() throws {
        let date = Date(timeIntervalSince1970: 1_735_689_600)
        let cursor = DaemonChatTranscriptCursor(rawValue: 41)
        let items: [DaemonPersistedChatTranscriptItem] = [
            .init(cursor: cursor, item: .message(.init(messageID: "message-user", turnID: "turn-1", role: .user, text: "Question", createdAt: date)), projectedEventJSON: "{\\\"kind\\\":\\\"user\\\"}", projectedPlainText: "Question", createdAt: date, summary: "User message"),
            .init(cursor: .init(rawValue: 42), item: .message(.init(messageID: "message-assistant", turnID: "turn-1", role: .assistant, text: "Answer", createdAt: date)), projectedEventJSON: nil, projectedPlainText: "Answer", createdAt: date, summary: nil),
            .init(cursor: .init(rawValue: 43), item: .message(.init(messageID: "message-reasoning", turnID: "turn-1", role: .reasoning, text: "Thinking", createdAt: date)), projectedEventJSON: nil, projectedPlainText: "Thinking", createdAt: date, summary: nil),
            .init(cursor: .init(rawValue: 44), item: .toolCall(.init(toolCallID: "tool-pending", turnID: "turn-1", toolName: "search", status: .pending, detail: nil, output: nil, permissionRequestID: nil, updatedAt: date)), projectedEventJSON: nil, projectedPlainText: "Pending", createdAt: date, summary: nil),
            .init(cursor: .init(rawValue: 45), item: .toolCall(.init(toolCallID: "tool-running", turnID: "turn-1", toolName: "search", status: .running, detail: "Working", output: nil, permissionRequestID: "permission-1", updatedAt: date)), projectedEventJSON: nil, projectedPlainText: "Running", createdAt: date, summary: nil),
            .init(cursor: .init(rawValue: 46), item: .toolCall(.init(toolCallID: "tool-completed", turnID: "turn-1", toolName: "search", status: .completed, detail: nil, output: "Found it", permissionRequestID: nil, updatedAt: date)), projectedEventJSON: nil, projectedPlainText: "Done", createdAt: date, summary: nil),
            .init(cursor: .init(rawValue: 47), item: .toolCall(.init(toolCallID: "tool-failed", turnID: "turn-1", toolName: "search", status: .failed, detail: "Failed", output: nil, permissionRequestID: nil, updatedAt: date)), projectedEventJSON: nil, projectedPlainText: "Failed", createdAt: date, summary: nil),
            .init(cursor: .init(rawValue: 48), item: .toolCall(.init(toolCallID: "tool-cancelled", turnID: "turn-1", toolName: "search", status: .cancelled, detail: nil, output: nil, permissionRequestID: nil, updatedAt: date)), projectedEventJSON: nil, projectedPlainText: "Cancelled", createdAt: date, summary: nil),
            .init(cursor: .init(rawValue: 49), item: .systemNotice(.init(noticeID: "notice-session", turnID: "turn-1", kind: .session, title: "Session", message: "Started", createdAt: date)), projectedEventJSON: nil, projectedPlainText: "Session", createdAt: date, summary: nil),
            .init(cursor: .init(rawValue: 50), item: .systemNotice(.init(noticeID: "notice-recovery", turnID: nil, kind: .recovery, title: "Recovery", message: "Recovered", createdAt: date)), projectedEventJSON: nil, projectedPlainText: "Recovery", createdAt: date, summary: nil),
            .init(cursor: .init(rawValue: 51), item: .systemNotice(.init(noticeID: "notice-queue", turnID: nil, kind: .queue, title: "Queue", message: "Queued", createdAt: date)), projectedEventJSON: nil, projectedPlainText: "Queue", createdAt: date, summary: nil),
            .init(cursor: .init(rawValue: 52), item: .systemNotice(.init(noticeID: "notice-diagnostics", turnID: nil, kind: .diagnostics, title: "Diagnostics", message: "Info", createdAt: date)), projectedEventJSON: nil, projectedPlainText: "Diagnostics", createdAt: date, summary: nil),
            .init(cursor: .init(rawValue: 53), item: .turnFailure(.init(failureID: "failure-cancelled", turnID: "turn-1", category: .cancelled, message: "Cancelled", createdAt: date)), projectedEventJSON: nil, projectedPlainText: "Cancelled", createdAt: date, summary: nil),
            .init(cursor: .init(rawValue: 54), item: .turnFailure(.init(failureID: "failure-interrupted", turnID: "turn-1", category: .interrupted, message: "Interrupted", createdAt: date)), projectedEventJSON: nil, projectedPlainText: "Interrupted", createdAt: date, summary: nil),
            .init(cursor: .init(rawValue: 55), item: .turnFailure(.init(failureID: "failure-runtime", turnID: "turn-1", category: .runtimeError, message: "Runtime", createdAt: date)), projectedEventJSON: nil, projectedPlainText: "Runtime", createdAt: date, summary: nil),
            .init(cursor: .init(rawValue: 56), item: .turnFailure(.init(failureID: "failure-permission", turnID: "turn-1", category: .permissionDenied, message: "Denied", createdAt: date)), projectedEventJSON: nil, projectedPlainText: "Denied", createdAt: date, summary: nil),
            .init(cursor: .init(rawValue: 57), item: .turnFailure(.init(failureID: "failure-transport", turnID: "turn-1", category: .transportError, message: "Transport", createdAt: date)), projectedEventJSON: nil, projectedPlainText: "Transport", createdAt: date, summary: nil),
        ]
        let reply = try GRPCStoreMapping.listProto(DaemonReadChatTranscriptPageReply(
            page: .init(items: items, checkpoint: .init(rawValue: 60), nextCursor: .init(rawValue: 58)),
            cursor: .init(pageToken: "transcript-next", nextAvailable: true, accumulatedEncodedByteCount: 17)))

        #expect(reply.page.items.count == items.count)
        #expect(reply.page.items[0].cursor.rawValue == 41)
        #expect(reply.page.items[0].projectedEventJson == "{\\\"kind\\\":\\\"user\\\"}")
        #expect(reply.page.items[0].projectedPlainText == "Question")
        #expect(reply.page.items[0].summary == "User message")
        #expect(reply.page.items[1].hasProjectedEventJson == false)
        #expect(reply.page.items[1].hasSummary == false)
        #expect(reply.page.checkpoint.rawValue == 60)
        #expect(reply.page.nextCursor.rawValue == 58)
        #expect(reply.nextPageToken == "transcript-next")
        #expect(reply.page.items[0].item.message.role == .user)
        #expect(reply.page.items[1].item.message.role == .assistant)
        #expect(reply.page.items[2].item.message.role == .reasoning)
        #expect(reply.page.items[3].item.toolCall.status == .pending)
        #expect(reply.page.items[4].item.toolCall.permissionRequestID == "permission-1")
        #expect(reply.page.items[5].item.toolCall.status == .completed)
        #expect(reply.page.items[6].item.toolCall.status == .failed)
        #expect(reply.page.items[7].item.toolCall.status == .cancelled)
        #expect(reply.page.items[8].item.systemNotice.kind == .session)
        #expect(reply.page.items[9].item.systemNotice.hasTurnID == false)
        #expect(reply.page.items[10].item.systemNotice.kind == .queue)
        #expect(reply.page.items[11].item.systemNotice.kind == .diagnostics)
        #expect(reply.page.items[12].item.turnFailure.category == .cancelled)
        #expect(reply.page.items[13].item.turnFailure.category == .interrupted)
        #expect(reply.page.items[14].item.turnFailure.category == .runtimeError)
        #expect(reply.page.items[15].item.turnFailure.category == .permissionDenied)
        #expect(reply.page.items[16].item.turnFailure.category == .transportError)
    }

    @Test func clientBridgeMapsAllTranscriptEnumsAndOptionalFields() throws {
        let date = Date(timeIntervalSince1970: 1_735_689_600)
        let wire: [AppDaemonChatTranscriptItem] = [
            .with { $0.message = .with { $0.messageID = "m-user"; $0.turnID.value = "t"; $0.role = .user; $0.text = "User"; $0.createdAt = .init(date: date) } },
            .with { $0.message = .with { $0.messageID = "m-assistant"; $0.turnID.value = "t"; $0.role = .assistant; $0.text = "Assistant"; $0.createdAt = .init(date: date) } },
            .with { $0.message = .with { $0.messageID = "m-reasoning"; $0.turnID.value = "t"; $0.role = .reasoning; $0.text = "Reasoning"; $0.createdAt = .init(date: date) } },
            .with { $0.toolCall = .with { $0.toolCallID = "tc-pending"; $0.turnID.value = "t"; $0.toolName = "search"; $0.status = .pending; $0.updatedAt = .init(date: date) } },
            .with { $0.toolCall = .with { $0.toolCallID = "tc-running"; $0.turnID.value = "t"; $0.toolName = "search"; $0.status = .running; $0.detail = "Working"; $0.permissionRequestID = "p"; $0.updatedAt = .init(date: date) } },
            .with { $0.toolCall = .with { $0.toolCallID = "tc-completed"; $0.turnID.value = "t"; $0.toolName = "search"; $0.status = .completed; $0.output = "Found"; $0.updatedAt = .init(date: date) } },
            .with { $0.toolCall = .with { $0.toolCallID = "tc-failed"; $0.turnID.value = "t"; $0.toolName = "search"; $0.status = .failed; $0.updatedAt = .init(date: date) } },
            .with { $0.toolCall = .with { $0.toolCallID = "tc-cancelled"; $0.turnID.value = "t"; $0.toolName = "search"; $0.status = .cancelled; $0.updatedAt = .init(date: date) } },
            .with { $0.systemNotice = .with { $0.noticeID = "n-session"; $0.turnID.value = "t"; $0.kind = .session; $0.title = "Session"; $0.message = "Started"; $0.createdAt = .init(date: date) } },
            .with { $0.systemNotice = .with { $0.noticeID = "n-recovery"; $0.kind = .recovery; $0.title = "Recovery"; $0.message = "Recovered"; $0.createdAt = .init(date: date) } },
            .with { $0.systemNotice = .with { $0.noticeID = "n-queue"; $0.kind = .queue; $0.title = "Queue"; $0.message = "Queued"; $0.createdAt = .init(date: date) } },
            .with { $0.systemNotice = .with { $0.noticeID = "n-diagnostics"; $0.kind = .diagnostics; $0.title = "Diagnostics"; $0.message = "Info"; $0.createdAt = .init(date: date) } },
            .with { $0.turnFailure = .with { $0.failureID = "f-cancelled"; $0.turnID.value = "t"; $0.category = .cancelled; $0.message = "Cancelled"; $0.createdAt = .init(date: date) } },
            .with { $0.turnFailure = .with { $0.failureID = "f-interrupted"; $0.turnID.value = "t"; $0.category = .interrupted; $0.message = "Interrupted"; $0.createdAt = .init(date: date) } },
            .with { $0.turnFailure = .with { $0.failureID = "f-runtime"; $0.turnID.value = "t"; $0.category = .runtimeError; $0.message = "Runtime"; $0.createdAt = .init(date: date) } },
            .with { $0.turnFailure = .with { $0.failureID = "f-permission"; $0.turnID.value = "t"; $0.category = .permissionDenied; $0.message = "Denied"; $0.createdAt = .init(date: date) } },
            .with { $0.turnFailure = .with { $0.failureID = "f-transport"; $0.turnID.value = "t"; $0.category = .transportError; $0.message = "Transport"; $0.createdAt = .init(date: date) } },
        ]
        let mapped = try wire.enumerated().map { index, item in
            try GRPCStoreTransport.storePersistedTranscriptItem(.with {
                $0.cursor.rawValue = Int64(index + 1)
                $0.item = item
                $0.projectedPlainText = "projected"
                $0.createdAt = .init(date: date)
            })
        }
        #expect(mapped.count == 17)
        #expect(mapped[0].cursor.rawValue == 1)
        #expect(mapped[0].projectedPlainText == "projected")
        #expect(mapped[0].item == .message(.init(messageID: "m-user", turnID: "t", role: .user, text: "User", createdAt: date)))
        #expect(mapped[1].item == .message(.init(messageID: "m-assistant", turnID: "t", role: .assistant, text: "Assistant", createdAt: date)))
        #expect(mapped[2].item == .message(.init(messageID: "m-reasoning", turnID: "t", role: .reasoning, text: "Reasoning", createdAt: date)))
        #expect(mapped[3].item == .toolCall(.init(toolCallID: "tc-pending", turnID: "t", toolName: "search", status: .pending, detail: nil, output: nil, permissionRequestID: nil, updatedAt: date)))
        #expect(mapped[4].item == .toolCall(.init(toolCallID: "tc-running", turnID: "t", toolName: "search", status: .running, detail: "Working", output: nil, permissionRequestID: "p", updatedAt: date)))
        #expect(mapped[5].item == .toolCall(.init(toolCallID: "tc-completed", turnID: "t", toolName: "search", status: .completed, detail: nil, output: "Found", permissionRequestID: nil, updatedAt: date)))
        #expect(mapped[6].item == .toolCall(.init(toolCallID: "tc-failed", turnID: "t", toolName: "search", status: .failed, detail: nil, output: nil, permissionRequestID: nil, updatedAt: date)))
        #expect(mapped[7].item == .toolCall(.init(toolCallID: "tc-cancelled", turnID: "t", toolName: "search", status: .cancelled, detail: nil, output: nil, permissionRequestID: nil, updatedAt: date)))
        #expect(mapped[8].item == .systemNotice(.init(noticeID: "n-session", turnID: "t", kind: .session, title: "Session", message: "Started", createdAt: date)))
        #expect(mapped[9].item == .systemNotice(.init(noticeID: "n-recovery", turnID: nil, kind: .recovery, title: "Recovery", message: "Recovered", createdAt: date)))
        #expect(mapped[10].item == .systemNotice(.init(noticeID: "n-queue", turnID: nil, kind: .queue, title: "Queue", message: "Queued", createdAt: date)))
        #expect(mapped[11].item == .systemNotice(.init(noticeID: "n-diagnostics", turnID: nil, kind: .diagnostics, title: "Diagnostics", message: "Info", createdAt: date)))
        #expect(mapped[12].item == .turnFailure(.init(failureID: "f-cancelled", turnID: "t", category: .cancelled, message: "Cancelled", createdAt: date)))
        #expect(mapped[13].item == .turnFailure(.init(failureID: "f-interrupted", turnID: "t", category: .interrupted, message: "Interrupted", createdAt: date)))
        #expect(mapped[14].item == .turnFailure(.init(failureID: "f-runtime", turnID: "t", category: .runtimeError, message: "Runtime", createdAt: date)))
        #expect(mapped[15].item == .turnFailure(.init(failureID: "f-permission", turnID: "t", category: .permissionDenied, message: "Denied", createdAt: date)))
        #expect(mapped[16].item == .turnFailure(.init(failureID: "f-transport", turnID: "t", category: .transportError, message: "Transport", createdAt: date)))
    }

    @Test func recentLogEntriesMapAllKindsAndWrapperFields() throws {
        let date = Date(timeIntervalSince1970: 1_735_689_600)
        let entries: [DaemonLogEntry] = [
            .init(id: "log-ingest", timestamp: date, kind: .ingest, title: "Ingested", note: "Added source"),
            .init(id: "log-query", timestamp: date, kind: .query, title: "Queried", note: nil),
            .init(id: "log-lint", timestamp: date, kind: .lint, title: "Linted", note: "No issues"),
        ]
        let reply = try GRPCStoreMapping.listProto(DaemonRecentLogEntriesReply(
            entries: entries,
            cursor: .init(pageToken: "log-next", nextAvailable: true, accumulatedEncodedByteCount: 12)))

        #expect(reply.entries.count == 3)
        #expect(reply.entries[0].id.value == "log-ingest")
        #expect(reply.entries[0].timestamp.date == date)
        #expect(reply.entries[0].kind == .ingest)
        #expect(reply.entries[0].title == "Ingested")
        #expect(reply.entries[0].note == "Added source")
        #expect(reply.entries[1].kind == .query)
        #expect(reply.entries[1].hasNote == false)
        #expect(reply.entries[2].kind == .lint)
        #expect(reply.entries[2].note == "No issues")
        #expect(reply.nextPageToken == "log-next")
    }

    @Test func clientBridgeMapsAllLogEntryEnumsAndOptionalFields() throws {
        let date = Date(timeIntervalSince1970: 1_735_689_600)
        let wire: [AppDaemonLogEntry] = [
            .with { $0.id.value = "log-ingest"; $0.timestamp = .init(date: date); $0.kind = .ingest; $0.title = "Ingested"; $0.note = "Added source" },
            .with { $0.id.value = "log-query"; $0.timestamp = .init(date: date); $0.kind = .query; $0.title = "Queried" },
            .with { $0.id.value = "log-lint"; $0.timestamp = .init(date: date); $0.kind = .lint; $0.title = "Linted"; $0.note = "No issues" },
        ]

        let mapped = try wire.map(GRPCStoreTransport.storeLogEntry)
        #expect(mapped == [
            .init(id: "log-ingest", timestamp: date, kind: .ingest, title: "Ingested", note: "Added source"),
            .init(id: "log-query", timestamp: date, kind: .query, title: "Queried", note: nil),
            .init(id: "log-lint", timestamp: date, kind: .lint, title: "Linted", note: "No issues"),
        ])

        let unspecified = AppDaemonLogEntry.with {
            $0.id.value = "log-unspecified"
            $0.timestamp = .init(date: date)
            $0.title = "Unspecified"
        }
        #expect(throws: (any Error).self) { try GRPCStoreTransport.storeLogEntry(unspecified) }

        var unknown = AppDaemonLogEntry.with {
            $0.id.value = "log-unknown"
            $0.timestamp = .init(date: date)
            $0.title = "Unknown"
        }
        unknown.kind = .UNRECOGNIZED(99)
        #expect(throws: (any Error).self) { try GRPCStoreTransport.storeLogEntry(unknown) }
    }

    @Test func dedupReplyMapsEveryField() {
        let stamp = DaemonMutationStamp(requestID: "01JGFJJ4ZJ5C3KM2K7JQWD4Z3A", expectedEpoch: 9)
        let reply = GRPCStoreMapping.blobMap(DaemonDedupProcessedMarkdownReply(
            beforeVersionCount: 5, afterVersionCount: 3, collapsedCount: 2,
            keptHeadVersionID: "head", runs: [.init(keptVersionID: "first", droppedVersionIDs: ["second", "third"])],
            outcome: DaemonMutationOutcome(stamp: stamp, status: .committed)))
        #expect(reply.beforeVersionCount == 5)
        #expect(reply.afterVersionCount == 3)
        #expect(reply.collapsedCount == 2)
        #expect(reply.keptHeadVersionID == "head")
        #expect(reply.runs.count == 1)
        #expect(reply.runs.first?.keptVersionID == "first")
        #expect(reply.runs.first?.droppedVersionIds == ["second", "third"])
        #expect(String(decoding: reply.outcome.stamp.requestID, as: UTF8.self) == stamp.requestID)
        #expect(reply.outcome.stamp.expectedEpoch == stamp.expectedEpoch)
        #expect(reply.outcome.status == .committed)
    }

    // Regression guard: hung and ballooned memory when `GRPCStoreTransport.send`
    // resolved `sendWithPageBody` to the protocol default (send ↔ default recursion).
    @Test func dedupProcessedMarkdownRequiresAdmissionStamp() async throws {
        let directory = try makeDirectory()
        defer { remove(directory) }
        let daemon = WikiDaemon(containerDirectory: directory)
        let wiki = try createWiki(daemon)
        let store = try await daemon.domainCommandStore(wikiID: wiki)
        let source = try await store.addSource(filename: "seed.md", data: Data("seed".utf8))
        _ = try await store.appendProcessedMarkdown(
            sourceID: source.id, content: "seed", origin: .source, note: nil, technique: nil)
        let payload = try JSONEncoder().encode(DaemonDedupProcessedMarkdownRequest(
            sourceID: source.id.rawValue, dryRun: true,
            stamp: DaemonMutationStamp(requestID: ULID.generate(), expectedEpoch: daemon.daemonEpoch)))

        try await withSession(in: directory, handlers: makeGRPCStoreHandlers(daemon: daemon), daemon: daemon) { transport in
            let unstamped = try await send(.dedupProcessedMarkdown, payload: payload, wiki: wiki, transport: transport)
            // gRPC rejects the missing envelope stamp before store dispatch.
            expectUnexpected(unstamped, containing: "mutation stamp")

            let stamp = DaemonMutationStamp(requestID: ULID.generate(), expectedEpoch: daemon.daemonEpoch)
            let stamped = try await send(.dedupProcessedMarkdown, payload: payload, wiki: wiki,
                                         transport: transport, stamp: stamp)
            let reply = try JSONDecoder().decode(
                DaemonDedupProcessedMarkdownReply.self, from: #require(stamped.result))
            #expect(reply.outcome.stamp == stamp)
            #expect(reply.outcome.status == .committed)
            #expect(stamped.error == nil)
        }
    }

    @Test(arguments: [DaemonSourceMarkdownOrigin.extraction, .transcript, .source, .user, .revert])
    func appendProcessedMarkdownAcknowledgesChangedInputWhileSchedulerOwnsInference(
        origin: DaemonSourceMarkdownOrigin
    ) async throws {
        let directory = try makeDirectory()
        defer { remove(directory) }
        let body = "# Changed input awaiting inference"
        let started = AsyncStream.makeStream(of: Void.self)
        let release = DispatchSemaphore(value: 0)
        let calls = Mutex(0)
        let gateExpired = Mutex(false)
        let model = SourceEmbeddingModel(identifier: "grpc-scheduler-fixture") { input in
            if input.contains(body) {
                let firstCall = calls.withLock { count in
                    count += 1
                    return count == 1
                }
                if firstCall {
                    started.continuation.yield(())
                    let expired = release.wait(timeout: .now() + .seconds(10)) == .timedOut
                    gateExpired.withLock { $0 = expired }
                }
            }
            return Data([0, 0, 128, 63])
        }
        let daemon = WikiDaemon(
            containerDirectory: directory,
            testFixtureMakeStore: { url, policy in
                try GRDBWikiStore(databaseURL: url, sourceEmbeddingPolicy: policy)
            },
            testEmbeddingModel: { model })
        defer {
            release.signal()
            started.continuation.finish()
            daemon.searchUpgradeRunner.shutdown()
        }
        let wiki = try createWiki(daemon)
        _ = try await daemon.domainCommandStore(wikiID: wiki)
        let store = try daemon.resolvePreparedStore(wikiID: wiki)
        let inlineLookups = Mutex(0)
        store.sourceEmbeddingModelProvider = {
            inlineLookups.withLock { $0 += 1 }
            return SourceEmbeddingModel(identifier: model.identifier) { _ in Data([0, 0, 128, 63]) }
        }
        let source = try store.addSource(filename: "reembed.txt", data: Data("source bytes".utf8))
        let original = try store.appendProcessedMarkdown(
            sourceID: source.id, content: "# Original input", origin: .source, note: nil)
        let page = try await store.createPage(title: "Unrelated page")
        let bus = try #require(store.eventBus)
        let events = AsyncStream.makeStream(of: ResourceChangeEvent.self)
        let subscription = bus.subscribe(nil) { event in events.continuation.yield(event) }
        defer {
            bus.unsubscribe(subscription)
            events.continuation.finish()
        }

        try await withSession(in: directory, handlers: makeGRPCStoreHandlers(daemon: daemon), daemon: daemon) { transport in
            let remote = RemoteWikiStore(transport: transport, wikiID: wiki)
            let bytes = try await stage(Data(body.utf8)) { operation, payload, stamp in
                let reply = try await send(operation, payload: payload, wiki: wiki, transport: transport, stamp: stamp)
                return try #require(reply.result)
            }
            let stamp = DaemonMutationStamp(requestID: ULID.generate(), expectedEpoch: daemon.daemonEpoch)
            let payload = try JSONEncoder().encode(DaemonAppendProcessedMarkdownRequest(
                sourceID: source.id.rawValue, content: bytes, origin: origin, note: nil, technique: nil))
            async let append = send(.appendProcessedMarkdown, payload: payload, wiki: wiki,
                                    transport: transport, stamp: stamp)
            _ = try await awaitFixtureValue(started.stream)
            let wireReply = try await append
            let appended = try JSONDecoder().decode(
                DaemonAppendProcessedMarkdownReply.self, from: #require(wireReply.result))
            #expect(appended.outcome.stamp == stamp)
            #expect(appended.outcome.status == .committed)
            #expect(appended.version.origin == origin)
            #expect(appended.version.id != original.id.rawValue)
            #expect(appended.version.parentID == original.id.rawValue)
            #expect(appended.event?.id == source.id.rawValue)
            #expect(appended.event?.kind == ResourceKind.source.rawValue)
            #expect(appended.event?.change == ChangeKind.updated.rawValue)

            let head = try await remote.processedMarkdownHead(sourceID: source.id)
            #expect(head?.id.rawValue == appended.version.id)
            #expect(head?.content == body)
            #expect(try await remote.getPage(id: page.id).id == page.id)
            #expect(calls.withLock { $0 } == 1)
            #expect(inlineLookups.withLock { $0 } == 0)

            release.signal()
            try await drain(daemon.searchUpgradeRunner.sourceScheduler)
            #expect(gateExpired.withLock { $0 } == false)
            #expect(try store.sourceEmbeddingWork(model: model, kind: .readiness, limit: 10).isEmpty)
            bus.emit(ResourceChangeEvent(wikiID: wiki, kind: .page, id: page.id.rawValue, change: .updated))
            let first = try await awaitFixtureValue(events.stream)
            let second = try await awaitFixtureValue(events.stream)
            let observed = [first, second].sorted { $0.seq < $1.seq }
            let sourceEvent = try #require(observed.first)
            let marker = try #require(observed.last)
            #expect(sourceEvent.id == source.id.rawValue)
            #expect(sourceEvent.kind == .source)
            #expect(sourceEvent.change == .updated)
            #expect(sourceEvent.seq == appended.event?.seq)
            #expect(marker.id == page.id.rawValue)
            #expect(marker.seq == sourceEvent.seq + 1)
        }
    }

    @Test func legacyChunkWriteRemainsEligibleForSchedulerRecovery() async throws {
        let directory = try makeDirectory()
        defer { remove(directory) }
        let daemon = WikiDaemon(containerDirectory: directory)
        defer { daemon.searchUpgradeRunner.shutdown() }
        let wiki = try createWiki(daemon)
        _ = try await daemon.domainCommandStore(wikiID: wiki)
        let store = try daemon.resolvePreparedStore(wikiID: wiki)
        let source = try store.addSource(filename: "legacy.txt", data: Data("source bytes".utf8))
        _ = try store.appendProcessedMarkdown(
            sourceID: source.id, content: "Certified body", origin: .source, note: nil)
        let certifiedVector = Data([0, 0, 128, 63])
        let model = SourceEmbeddingModel(identifier: "grpc-legacy-fixture") { _ in certifiedVector }
        try store.reconcileEmbeddingModel(model.identifier)
        let snapshot = try #require(try store.sourceEmbeddingSnapshot(sourceID: source.id, model: model))
        #expect(try store.publishSourceEmbedding(snapshot, chunks: [certifiedVector]) == .published)

        try await withSession(in: directory, handlers: makeGRPCStoreHandlers(daemon: daemon), daemon: daemon) { transport in
            let remote = RemoteWikiStore(transport: transport, wikiID: wiki)
            try await remote.storeSourceChunks(id: source.id, chunks: [Data([0, 0, 0, 0])])
            #expect(try store.sourceEmbeddingWork(model: model, kind: .upgrade, limit: 10).isEmpty)
            #expect(try store.sourceEmbeddingWork(model: model, kind: .recovery, limit: 10) == [source.id])
        }
    }

    private func drain(_ scheduler: SourceEmbeddingScheduler) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await scheduler.waitUntilIdle() }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                throw Timeout()
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    private func awaitFixtureValue<Value: Sendable>(_ stream: AsyncStream<Value>) async throws -> Value {
        try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask {
                for await value in stream { return value }
                throw CancellationError()
            }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                throw Timeout()
            }
            defer { group.cancelAll() }
            return try #require(try await group.next())
        }
    }

    @Test func markdownHeaderOriginsMapThroughHeadAndHistoryReplies() throws {
        let origins: [DaemonSourceMarkdownOrigin] = [
            .extraction, .user, .revert, .source, .transcript,
        ]
        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        let cursor = DaemonReplyCursor(
            pageToken: nil, nextAvailable: false, accumulatedEncodedByteCount: 0)
        let contents = DaemonPayloadHandle(id: "payload", declaredByteCount: 0,
                                           sha256Hex: String(repeating: "0", count: 64))

        for origin in origins {
            let header = DaemonSourceMarkdownVersionHeader(
                id: "markdown-version", sourceID: "source", parentID: nil,
                origin: origin, note: nil, createdAt: createdAt, activityID: nil,
                sourceVersionID: nil, blobHash: nil, mimeType: "text/markdown",
                technique: nil)
            let expected: AppDaemonSourceMarkdownOrigin = switch origin {
            case .extraction: .extraction
            case .user: .user
            case .revert: .revert
            case .source: .source
            case .transcript: .transcript
            }
            let head = GRPCStoreMapping.blobMap(DaemonProcessedMarkdownHeadReply(
                version: header, content: nil, contentByteCount: 0))
            let history = try GRPCStoreMapping.listProto(DaemonProcessedMarkdownHistoryReply(
                versions: [header], contents: contents, contentByteCount: 0, cursor: cursor))

            #expect(head.version.origin == expected)
            #expect(history.versions.first?.origin == expected)
        }
    }

    @Test func appFactoryDeliversAcrossWikiHandshakesAndRecovers() async throws {
        let directory = try makeDirectory()
        defer { remove(directory) }
        let daemon = WikiDaemon(containerDirectory: directory)
        let first = try createWiki(daemon)
        let second = try createWiki(daemon, name: "Second wiki")
        _ = try await daemon.domainCommandStore(wikiID: first)
        _ = try await daemon.domainCommandStore(wikiID: second)
        defer {
            daemon.storeEvents.closeWikiDelivery(first)
            daemon.storeEvents.closeWikiDelivery(second)
        }
        // The registry client is main-actor isolated in production (built in
        // WikiFSApp.init); construct it the same way, then leave the main
        // actor so the session closure stays nonisolated.
        let registry = await MainActor.run {
            WikiRegistryClient(containerDirectory: directory, accessMode: .remote, daemonInvoker: nil)
        }
        let router = DaemonStoreEventRouter(registryClient: registry)
        let client = Mutex<AppDaemonSessionClient?>(nil)
        let bootstrapCount = Mutex(0)
        let grpc = LazyGRPCStoreTransport(bootstrap: {
            bootstrapCount.withLock { $0 += 1 }
            return try #require(client.withLock { $0 })
        }, deliverEvent: { router.deliverEvent($0) }, streamFailed: {
            router.storeStreamFailed(wikiID: $0, error: $1)
        })
        let factory = try #require(router.makeStoreFactories(grpc: grpc).makeStore)
        let a = try #require(try factory(.init(databaseURL: directory, wikiID: first.rawValue)) as? RemoteWikiStore)
        let b = try #require(try factory(.init(databaseURL: directory, wikiID: second.rawValue)) as? RemoteWikiStore)
        let bus = WikiEventBus(wikiID: first)
        let events = Mutex<[String]>([])
        bus.subscribe(.page) { event in events.withLock { $0.append(event.id) } }
        a.eventBus = bus
        try await withSession(in: directory, handlers: makeGRPCStoreHandlers(daemon: daemon), daemon: daemon,
                              sessionReady: { value in client.withLock { $0 = value } }) { _ in
            try await a.warmSession()
            try await b.warmSession()
            #expect(bootstrapCount.withLock { $0 } == 1)
            let page = try await a.createPage(title: "After second handshake")
            let deadline = ContinuousClock.now + .seconds(5)
            while !events.withLock({ $0.contains(page.id.rawValue) }) {
                guard ContinuousClock.now < deadline else { throw Timeout() }
                try await Task.sleep(for: .milliseconds(10))
            }
            let before = events.withLock { $0 }
            router.storeStreamFailed(wikiID: first, error: Timeout())
            #expect(a.sessionEpoch() == nil)
            #expect(b.sessionEpoch() != nil)
            try await a.warmSession()
            #expect(a.sessionEpoch() == daemon.daemonEpoch)
            #expect(events.withLock { $0 } == before)
            await grpc.close()
        }
    }

    @Test func cachedQueueAndStoreReadmitAfterSessionLoss() async throws {
        let original = try makeDirectory()
        defer { remove(original) }
        let replacement = try makeDirectory()
        defer { remove(replacement) }
        let daemon = WikiDaemon(containerDirectory: original)
        let wiki = try createWiki(daemon)
        var handlers = makeGRPCStoreHandlers(daemon: daemon)
        handlers.getQueueSnapshot = { _, _ in .init() }
        let oldClient = Mutex<AppDaemonSessionClient?>(nil)
        let oldStore = Mutex<DaemonSessionStore?>(nil)
        handlers.stopChat = { _, _ in .init() }
        let nextClient = Mutex<AppDaemonSessionClient?>(nil)
        let storeClient = Mutex<AppDaemonSessionClient?>(nil)
        try await withSession(in: original, handlers: handlers, daemon: daemon,
                              sessionReady: { value in oldClient.withLock { $0 = value } },
                              sessionStoreReady: { value in oldStore.withLock { $0 = value } },
                              extraClientReady: { value in storeClient.withLock { $0 = value } }) { raw in
            let old = try #require(oldClient.withLock { $0 })
            let queueAdmissions = Mutex(0)
            let commands = GRPCQueueSession(client: old) {
                queueAdmissions.withLock { $0 += 1 }
                return try #require(nextClient.withLock { $0 })
            }
            let queue = GRPCQueueCommandClient(session: commands)
            let chat = GRPCChatCommands(session: commands)
            let chatID = ChatID(rawValue: ULID.generate())
            let storeAdmissions = Mutex(0)
            let grpc = LazyGRPCStoreTransport(bootstrap: {
                storeAdmissions.withLock { $0 += 1 }
                return try #require(storeClient.withLock { $0 })
            }, deliverEvent: { _ in }, streamFailed: { _, _ in })
            let payload = try JSONEncoder().encode(DaemonSinkHandshakeRequest())
            _ = try await queue.snapshot()
            let before = try await send(.sinkHandshake, payload: payload, wiki: wiki, transport: grpc)
            #expect(before.error == nil)
            try await withSession(in: replacement, handlers: handlers, daemon: daemon,
                                  sessionReady: { value in nextClient.withLock { $0 = value } },
                                  extraClientReady: { value in storeClient.withLock { $0 = value } }) { _ in
                try #require(oldStore.withLock { $0 }).revokeAll()
                do {
                    _ = try await old.queueSnapshot()
                    Issue.record("Old bearer was accepted")
                } catch let failure as AppDaemonFailure {
                    #expect(failure.code == .unauthenticated)
                    #expect(failure.isDaemonSessionRejection)
                    #expect(!failure.isTransportFailure)
                }
                let rejected = try await send(.sinkHandshake, payload: payload, wiki: wiki, transport: raw)
                #expect(rejected.result == nil)
                if case .daemonUnavailable(let message) = rejected.error {
                    #expect(message.contains("session credential"))
                } else {
                    Issue.record("Expected a typed store availability error")
                }
                async let first = queue.snapshot()
                async let second = queue.snapshot()
                async let stop: Void = chat.stopChat(wikiID: wiki, chatID: chatID)
                _ = try await (first, second, stop)
                #expect(queueAdmissions.withLock { $0 } == 1)
                let recovered = try await send(.sinkHandshake, payload: payload, wiki: wiki, transport: grpc)
                #expect(recovered.error == nil)
                #expect(storeAdmissions.withLock { $0 } == 2)
                await grpc.close()
            }
        }
    }

    @Test func appFactoryUsesGRPCTransport() async throws {
        let directory = try makeDirectory()
        defer { remove(directory) }
        let registry = await MainActor.run {
            WikiRegistryClient(containerDirectory: directory, accessMode: .remote, daemonInvoker: nil)
        }
        let router = DaemonStoreEventRouter(registryClient: registry)
        struct AdmissionFailed: Error {}
        let attempts = Mutex(0)
        let grpc = LazyGRPCStoreTransport(bootstrap: {
            attempts.withLock { $0 += 1 }
            throw AdmissionFailed()
        }, deliverEvent: { _ in }, streamFailed: { _, _ in })
        let factory = try #require(router.makeStoreFactories(grpc: grpc).makeStore)
        let context = StorePlugin.StoreOpenContext(databaseURL: directory, wikiID: ULID.generate())
        let store = try #require(try factory(context) as? RemoteWikiStore)
        #expect(attempts.withLock { $0 } == 0)
        await #expect(throws: (any Error).self) { try await store.warmSession() }
        #expect(attempts.withLock { $0 } == 1)
        await grpc.close()
    }

    /// The lazy transport must forward the WHOLE `sendWithPageBody` result —
    /// the reply AND the inline page body. Taking only `.reply` drops the
    /// body, and the store then reads the reply's handle, whose id names the
    /// pinned version: a payload handle that was never staged.
    @Test func lazyTransportForwardsTheInlinePageBody() async throws {
        let directory = try makeDirectory()
        defer { remove(directory) }
        let daemon = WikiDaemon(containerDirectory: directory)
        let wiki = try createWiki(daemon)
        let store = try await daemon.domainCommandStore(wikiID: wiki)
        let body = "pinned body bytes"
        let page = try await store.createPage(
            title: "Lazy inline body", body: body, createdBy: nil, provenance: [])
        let client = Mutex<AppDaemonSessionClient?>(nil)
        let grpc = LazyGRPCStoreTransport(bootstrap: {
            try #require(client.withLock { $0 })
        }, deliverEvent: { _ in }, streamFailed: { _, error in
            Issue.record("Unexpected stream failure: \(error)")
        })
        try await withSession(in: directory, handlers: makeGRPCStoreHandlers(daemon: daemon), daemon: daemon,
                              sessionReady: { value in client.withLock { $0 = value } }) { _ in
            let envelope = try GRPCStoreMapping.storeEnvelope(
                wikiID: wiki.rawValue, operation: DaemonStoreOperation.getPage.rawValue,
                stamp: nil, payload: try JSONEncoder().encode(DaemonGetPageRequest(id: page.id.rawValue)))
            let request = DaemonDomainRequest(requestID: UUID().uuidString, family: .store,
                                              operation: DaemonStoreOperation.getPage.rawValue, payload: envelope)
            let (reply, pageBody) = try await grpc.sendWithPageBody(request)
            let inline = try #require(pageBody)
            #expect(inline == Data(body.utf8))
            let storeReply = try DaemonStoreWire.decodeReply(#require(reply.payload))
            let decoded = try JSONDecoder().decode(
                DaemonGetPageReply.self, from: #require(storeReply.result))
            #expect(decoded.page.id == page.id.rawValue)
            #expect(decoded.bodyByteCount == Data(body.utf8).count)
        }
        await grpc.close()
    }

    @Test func liveWriteDeliversIdenticalStoreEvents() async throws {
        let directory = try makeDirectory()
        defer {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Fixture cleanup failed: \(error)") }
        }
        let daemon = WikiDaemon(containerDirectory: directory)
        let wiki = try createWiki(daemon)
        let store = try await daemon.domainCommandStore(wikiID: wiki)
        defer { daemon.storeEvents.closeWikiDelivery(wiki) }
        let seedDeadline = ContinuousClock.now + .seconds(5)
        while daemon.storeEvents.startCursor(wikiID: wiki).sequence == 0 {
            guard ContinuousClock.now < seedDeadline else { throw Timeout() }
            try await Task.sleep(for: .milliseconds(10))
        }
        let grpc = Mutex<[Data]>([])
        var handlers = makeGRPCStoreHandlers(daemon: daemon)
        let produce = try #require(handlers.storeEvents)
        handlers.storeEvents = { request, write in
            let cursor = request.resumeCursor
            for sequence in [cursor.sequence - 1, cursor.sequence] {
                try await write(.with {
                    $0.epoch = cursor.epoch
                    $0.sequence = sequence
                    $0.store.wikiID = request.wikiID
                })
            }
            try await produce(request, write)
        }
        try await withSession(in: directory, handlers: handlers, daemon: daemon,
                              deliverEvent: { data in grpc.withLock { $0.append(data) } }) { transport in
            let request = try JSONEncoder().encode(DaemonSinkHandshakeRequest())
            let reply = try await send(.sinkHandshake, payload: request, wiki: wiki, transport: transport)
            let handshake = try JSONDecoder().decode(DaemonSinkHandshakeReply.self, from: #require(reply.result))
            let watermark = try #require(handshake.perWiki.first)
            let page = try await store.createPage(title: "Shared delivery")
            let deadline = ContinuousClock.now + .seconds(5)
            while grpc.withLock({ $0.isEmpty }) {
                guard ContinuousClock.now < deadline else { throw Timeout() }
                try await Task.sleep(for: .milliseconds(10))
            }
            let decoder = JSONDecoder()
            let delivered = try decoder.decode(DaemonStoreEventEnvelope.self,
                                               from: #require(grpc.withLock { $0.first }))
            // The stream serializes the coordinator's stamp, not a separate
            // counter: compare against the ring entry of the same sequence.
            var ringCursor = daemon.storeEvents.startCursor(wikiID: wiki)
            ringCursor.sequence = 0
            var stampedEvent: DaemonStoreEvent?
            while let event = try daemon.storeEvents.nextEvent(
                wikiID: wiki, cursor: &ringCursor) {
                if event.sequence == delivered.event.sequence { stampedEvent = event }
            }
            #expect(delivered.event == stampedEvent)
            #expect(delivered.event.epoch == handshake.daemonEpoch)
            #expect(delivered.event.wikiID == wiki.rawValue)
            #expect(delivered.event.sequence == watermark.lastSequence + 1)
            let current = try #require(daemon.grpcSinkHandshake().perWiki.first)
            #expect(delivered.event.changeToken == current.changeToken)
            let change = try #require(delivered.event.batch.first)
            #expect(delivered.event.batch.count == 1)
            #expect(change.kind == "page")
            #expect(change.id == page.id.rawValue)
            #expect(change.change == "created")
        }
    }

    @Test func staleEpochEndsStreamAndHandshakeRecovers() async throws {
        let directory = try makeDirectory()
        defer {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Fixture cleanup failed: \(error)") }
        }
        let daemon = WikiDaemon(containerDirectory: directory)
        let wiki = try createWiki(daemon)
        let store = try await daemon.domainCommandStore(wikiID: wiki)
        defer { daemon.storeEvents.closeWikiDelivery(wiki) }
        let attempts = Mutex(0)
        let events = Mutex<[Data]>([])
        let failures = Mutex<[AppDaemonFailure]>([])
        var handlers = makeGRPCStoreHandlers(daemon: daemon)
        let handshake = handlers.getStoreSinkHandshake
        handlers.getStoreSinkHandshake = { session in
            var reply = try await handshake(session)
            let first = attempts.withLock { value in
                value += 1
                return value == 1
            }
            if first { reply.daemonEpoch ^= 1 }
            return reply
        }
        var session: AppDaemonSessionClient?
        try await withSession(in: directory, handlers: handlers, daemon: daemon,
                              deliverEvent: { data in events.withLock { $0.append(data) } },
                              streamFailed: { _, error in
            guard let failure = error as? AppDaemonFailure else {
                Issue.record("Expected typed failure, got \(error)")
                return
            }
            failures.withLock { $0.append(failure) }
        }, sessionReady: { session = $0 }) { transport in
            let client = try #require(session)
            let request = try JSONEncoder().encode(DaemonSinkHandshakeRequest())
            _ = try await send(.sinkHandshake, payload: request, wiki: wiki, transport: transport)
            try await waitUntil { failures.withLock { !$0.isEmpty } && client.activeSubscriptionCount == 0 }
            #expect(failures.withLock { $0.map(\.code) } == [.resyncRequired])
            #expect(events.withLock { $0.isEmpty })
            let reply = try await send(.sinkHandshake, payload: request, wiki: wiki, transport: transport)
            #expect(reply.error == nil)
            let page = try await store.createPage(title: "After resync")
            try await waitUntil {
                try events.withLock { payloads in
                    try payloads.contains {
                        try JSONDecoder().decode(DaemonStoreEventEnvelope.self, from: $0)
                            .event.batch.contains { $0.id == page.id.rawValue }
                    }
                }
            }
            #expect(client.activeSubscriptionCount == 1)
        }
    }

    @Test func sessionClientReplaysFromOlderCursor() async throws {
        let directory = try makeDirectory()
        defer {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Fixture cleanup failed: \(error)") }
        }
        let daemon = WikiDaemon(containerDirectory: directory)
        let wiki = try createWiki(daemon)
        let store = try await daemon.domainCommandStore(wikiID: wiki)
        defer { daemon.storeEvents.closeWikiDelivery(wiki) }
        try await waitUntil { daemon.storeEvents.startCursor(wikiID: wiki).sequence > 0 }
        let baseline = daemon.storeEvents.startCursor(wikiID: wiki)
        var pageIDs: [PageID] = []
        for title in ["First replay", "Second replay", "Third replay"] {
            pageIDs.append(try await store.createPage(title: title).id)
        }
        let endSequence = baseline.sequence + UInt64(pageIDs.count)
        try await waitUntil { daemon.storeEvents.startCursor(wikiID: wiki).sequence == endSequence }
        var session: AppDaemonSessionClient?
        try await withSession(in: directory, handlers: makeGRPCStoreHandlers(daemon: daemon), daemon: daemon,
                              sessionReady: { session = $0 }) { _ in
            let client = try #require(session)
            let events = Mutex<[AppDaemonDaemonEvent]>([])
            let task = client.subscribeStoreEvents(wikiID: wiki, cursor: .with {
                $0.epoch = baseline.epoch
                $0.sequence = baseline.sequence
            }) { event in
                events.withLock { $0.append(event) }
            } ended: { error in
                Issue.record("Unexpected replay failure: \(error)")
            }
            defer { task.cancel() }
            try await waitUntil { events.withLock { $0.count >= pageIDs.count } }
            let replay = events.withLock { $0 }
            #expect(replay.map(\.sequence) == Array((baseline.sequence + 1)...endSequence))
            #expect(replay.map { $0.store.batch.first?.page.id.value } == pageIDs.map { Optional($0.rawValue) })
        }
    }

    private func waitUntil(_ ready: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while try !ready() {
            guard ContinuousClock.now < deadline else { throw Timeout() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func handshakeMatchesLegacyMetadataAndUsesGRPCLogTail() async throws {
        let directory = try makeDirectory()
        defer {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Fixture cleanup failed: \(error)") }
        }
        let daemon = WikiDaemon(containerDirectory: directory)
        let first = try createWiki(daemon, name: "First handshake wiki")
        let second = try createWiki(daemon, name: "Second handshake wiki")
        _ = try await daemon.domainCommandStore(wikiID: first)
        _ = try await daemon.domainCommandStore(wikiID: second)
        defer {
            daemon.storeEvents.closeWikiDelivery(first)
            daemon.storeEvents.closeWikiDelivery(second)
        }
        let payload = try JSONEncoder().encode(DaemonSinkHandshakeRequest())
        let legacy = try await legacyReply(.sinkHandshake, payload: payload, wiki: first,
                                           exporter: FixtureStoreExporter(daemon: daemon))
        try await withSession(in: directory, handlers: makeGRPCStoreHandlers(daemon: daemon), daemon: daemon) { transport in
            let reply = try await send(.sinkHandshake, payload: payload, wiki: first, transport: transport)
            #expect(reply.error == nil)
            let decoded = try JSONDecoder().decode(DaemonSinkHandshakeReply.self, from: #require(reply.result))
            let expected = try JSONDecoder().decode(DaemonSinkHandshakeReply.self, from: #require(legacy.result))
            #expect(decoded.daemonEpoch == expected.daemonEpoch)
            #expect(decoded.perWiki.map(\.wikiID) == [first.rawValue, second.rawValue].sorted())
            #expect(decoded.perWiki.map(\.changeToken) == expected.perWiki.map(\.changeToken))
            // gRPC starts at the coordinator log tail, not the legacy XPC delivery
            // watermark. Bootstrap and change-token reconciliation cover earlier writes.
            #expect(decoded.perWiki.allSatisfy { $0.lastSequence == daemon.storeEvents.startCursor(
                wikiID: WikiID(rawValue: $0.wikiID)).sequence })
        }
    }

    private func withSession(
        in directory: URL, handlers: AppDaemonServiceProvider.Handlers,
        daemon: WikiDaemon? = nil,
        deliverEvent: (@Sendable (Data) -> Void)? = nil,
        streamFailed: @escaping @Sendable (WikiID, any Error) -> Void = { _, error in Issue.record("Unexpected stream failure: \(error)") },
        sessionReady: (AppDaemonSessionClient) -> Void = { _ in },
        sessionStoreReady: (DaemonSessionStore) -> Void = { _ in },
        extraClientReady: ((AppDaemonSessionClient) -> Void)? = nil,
        run: (GRPCStoreTransport) async throws -> Void
    ) async throws {
        let sessions = DaemonSessionStore()
        let hub = DaemonRegistryEventHub()
        let provider = AppDaemonServiceProvider(store: sessions, hub: hub, handlers: handlers)
        let listener = try DaemonGRPCListener(
            containerDirectory: directory,
            provider: provider,
            wikiAPIProvider: WikiApiServiceProvider(
                authorizer: WikiApiAuthorizer(store: sessions),
                principal: { _ in WikiApiServiceProvider.Principal(login: NSUserName()) },
                reads: daemon.map { fixtureWikiApiReads(handlers: handlers, daemon: $0) } ?? .init())) {
            sessions.revokeAll()
            hub.closeAll()
        }
        try listener.start()
        // Stop the listener on every exit path, before the test removes its
        // fixture directory.
        do {
            try await listener.waitUntilServing(timeout: .seconds(10))
            let offer = try #require(sessions.admissionOffer(
                socketPath: listener.socketPath, connectionID: UUID().uuidString))
            let client = try AppDaemonSessionClient(admission: AppDaemonAdmission(
                socketPath: offer.socketPath, bootstrapCredentialHex: offer.bootstrapCredentialHex,
                daemonInstanceID: offer.daemonInstanceID, expiresAt: offer.expiresAt))
            defer { client.close() }
            try await client.bootstrap()
            sessionReady(client)
            sessionStoreReady(sessions)
            let extra: AppDaemonSessionClient?
            if let extraClientReady {
                let offer = try #require(sessions.admissionOffer(socketPath: listener.socketPath, connectionID: UUID().uuidString))
                let client = try AppDaemonSessionClient(admission: .init(
                    socketPath: offer.socketPath, bootstrapCredentialHex: offer.bootstrapCredentialHex,
                    daemonInstanceID: offer.daemonInstanceID, expiresAt: offer.expiresAt))
                extra = client
                try await client.bootstrap()
                extraClientReady(client)
            } else {
                extra = nil
            }
            defer { extra?.close() }
            try await run(GRPCStoreTransport(session: client, deliverEvent: deliverEvent, streamFailed: streamFailed))
        } catch {
            await listener.stop()
            throw error
        }
        await listener.stop()
    }

    private func makeDirectory() throws -> URL {
        // Keep the Unix socket path below the POSIX limit.
        let directory = URL(fileURLWithPath: "tmp", isDirectory: true)
            .appendingPathComponent("gd-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func remove(_ directory: URL) {
        do { try FileManager.default.removeItem(at: directory) }
        catch { Issue.record("Fixture cleanup failed: \(error)") }
    }

    private func send(_ operation: DaemonStoreOperation, payload: Data?, wiki: WikiID,
                      transport: any RemoteWikiStoreTransport, stamp: DaemonMutationStamp? = nil) async throws -> DaemonStoreReply {
        let envelope = try GRPCStoreMapping.storeEnvelope(
            wikiID: wiki.rawValue, operation: operation.rawValue, stamp: stamp, payload: payload)
        let request = DaemonDomainRequest(requestID: UUID().uuidString, family: .store,
                                          operation: operation.rawValue, payload: envelope)
        let outer = try await transport.send(request)
        return try DaemonStoreWire.decodeReply(#require(outer.payload))
    }

    private func expectUnexpected(_ reply: DaemonStoreReply, containing text: String = "") {
        #expect(reply.result == nil)
        guard case .unexpected(let message) = reply.error else {
            Issue.record("Expected unexpected store error, got \(String(describing: reply.error))")
            return
        }
        #expect(text.isEmpty || message.contains(text))
    }

    @Test func malformedPayloadsReachEveryFamilyMapping() async throws {
        let directory = try makeDirectory()
        defer { remove(directory) }
        let daemon = WikiDaemon(containerDirectory: directory)
        let wiki = try createWiki(daemon)
        // The default handlers reject RPCs. Payload-free mappings must reach
        // those handlers even though the legacy payload is malformed.
        try await withSession(in: directory, handlers: .init(listWikis: { .init() })) { transport in
            let malformed = Data("not JSON".utf8)
            let mutations = DaemonStoreOperation.allCases.filter { GRPCStoreTransport.route(for: $0) == .mutation }
            let mutationOperationCount = 50
            #expect(mutations.count == mutationOperationCount)
            for operation in DaemonStoreOperation.allCases {
                let route = GRPCStoreTransport.route(for: operation)
                let stamp: DaemonMutationStamp?
                switch route {
                case .mutation:
                    stamp = DaemonMutationStamp(requestID: ULID.generate(), expectedEpoch: daemon.daemonEpoch)
                case .small, .list, .blob:
                    stamp = nil
                case .dedicated: continue
                }
                do {
                    let reply = try await send(operation, payload: malformed, wiki: wiki, transport: transport, stamp: stamp)
                    #expect(reply.result == nil)
                    if Self.noRequestDTO.contains(operation) {
                        guard case .daemonUnavailable = reply.error else {
                            Issue.record("Expected unavailable for \(operation)")
                            continue
                        }
                    } else {
                        guard case .unexpected = reply.error else {
                            Issue.record("Expected rejection for \(operation)")
                            continue
                        }
                    }
                } catch let failure as AppDaemonFailure {
                    let expected: AppDaemonFailure.Code = Self.noRequestDTO.contains(operation)
                        ? .unavailable : .invalidRequest
                    #expect(failure.code == expected, "\(operation): \(failure)")
                } catch {
                    #expect(route != .mutation && !Self.noRequestDTO.contains(operation) && error is DecodingError,
                            "\(operation): \(error)")
                }
            }
        }
    }

    @Test func stampedMutationsMatchLegacyExporter() async throws {
        let directory = try makeDirectory()
        defer { remove(directory) }
        let daemon = WikiDaemon(containerDirectory: directory)
        let wiki = try createWiki(daemon)
        let legacyWiki = try createWiki(daemon, name: "Legacy mutation fixture")
        let exporter = FixtureStoreExporter(daemon: daemon)
        try await withSession(in: directory, handlers: makeGRPCStoreHandlers(daemon: daemon), daemon: daemon) { transport in
            func compare<Input: Encodable, Reply: Decodable>(
                _ operation: DaemonStoreOperation, _ input: Input, legacyInput: Input? = nil,
                as type: Reply.Type, outcome: KeyPath<Reply, DaemonMutationOutcome>,
                events: KeyPath<Reply, [DaemonResourceChangeEvent]>
            ) async throws -> (Reply, Reply) {
                let stamp = DaemonMutationStamp(requestID: ULID.generate(), expectedEpoch: daemon.daemonEpoch)
                let legacyStamp = DaemonMutationStamp(requestID: ULID.generate(), expectedEpoch: daemon.daemonEpoch)
                let reply = try await send(operation, payload: JSONEncoder().encode(input),
                                           wiki: wiki, transport: transport, stamp: stamp)
                let legacy = try await legacyReply(operation, payload: JSONEncoder().encode(legacyInput ?? input),
                                                   wiki: legacyWiki, exporter: exporter, stamp: legacyStamp)
                let actual = try JSONDecoder().decode(type, from: #require(reply.result))
                let expected = try JSONDecoder().decode(type, from: #require(legacy.result))
                #expect(reply.error == legacy.error)
                #expect(actual[keyPath: outcome].stamp == stamp)
                #expect(expected[keyPath: outcome].stamp == legacyStamp)
                #expect(actual[keyPath: outcome].status == .committed)
                #expect(expected[keyPath: outcome].status == .committed)
                #expect(actual[keyPath: events].map(\.kind) == expected[keyPath: events].map(\.kind))
                #expect(actual[keyPath: events].map(\.change) == expected[keyPath: events].map(\.change))
                return (actual, expected)
            }

            let (log, legacyLog) = try await compare(.appendLog,
                DaemonAppendLogRequest(kind: .lint, title: "Fixture log", note: "Parity"),
                as: DaemonAppendLogReply.self, outcome: \.outcome, events: \.events)
            #expect(log.entry.kind == legacyLog.entry.kind)
            #expect(log.entry.title == legacyLog.entry.title)
            #expect(log.entry.note == legacyLog.entry.note)

            let rootPosition = 0
            let (folder, legacyFolder) = try await compare(.createBookmarkNode,
                DaemonCreateBookmarkNodeRequest(parentID: nil, position: rootPosition, content: .folder(label: "Fixture")),
                as: DaemonCreateBookmarkNodeReply.self, outcome: \.outcome, events: \.events)
            #expect(folder.node.content == legacyFolder.node.content)
            #expect(folder.node.position == legacyFolder.node.position)
            #expect(folder.node.parentID == legacyFolder.node.parentID)

            _ = try await compare(.renameBookmarkFolder,
                DaemonRenameBookmarkFolderRequest(id: folder.node.id, to: "Renamed"),
                legacyInput: DaemonRenameBookmarkFolderRequest(id: legacyFolder.node.id, to: "Renamed"),
                as: DaemonRenameBookmarkFolderReply.self, outcome: \.outcome, events: \.events)
            _ = try await compare(.deleteBookmarkNode,
                DaemonDeleteBookmarkNodeRequest(id: folder.node.id),
                legacyInput: DaemonDeleteBookmarkNodeRequest(id: legacyFolder.node.id),
                as: DaemonDeleteBookmarkNodeReply.self, outcome: \.outcome, events: \.events)
        }
    }

    @Test func mutationRetryAndRecovery() async throws {
        let directory = try makeDirectory()
        defer { remove(directory) }
        let daemon = WikiDaemon(containerDirectory: directory)
        let wiki = try createWiki(daemon)
        let operation = DaemonStoreOperation.appendLog
        let stamp = DaemonMutationStamp(requestID: ULID.generate(), expectedEpoch: daemon.daemonEpoch)
        let input = DaemonAppendLogRequest(kind: .lint, title: "Fixture", note: "Retry")
        let payload = try GRPCStoreMapping.encodeLegacyRequest(input)
        try await withSession(in: directory, handlers: makeGRPCStoreHandlers(daemon: daemon), daemon: daemon) { transport in
            let first = try await send(operation, payload: payload, wiki: wiki, transport: transport, stamp: stamp)
            let replay = try await send(operation, payload: payload, wiki: wiki, transport: transport, stamp: stamp)
            #expect(first.error == replay.error)
            let firstBytes = try #require(first.result)
            #expect(try #require(replay.result) == firstBytes)
            let decoder = JSONDecoder()
            let original = try decoder.decode(DaemonAppendLogReply.self, from: firstBytes)
            #expect(original.outcome.status == .committed)

            let changed = DaemonAppendLogRequest(kind: input.kind, title: "Changed", note: input.note)
            let rejected = try await send(operation, payload: GRPCStoreMapping.encodeLegacyRequest(changed),
                                          wiki: wiki, transport: transport, stamp: stamp)
            expectUnexpected(rejected, containing: "fingerprint")

            var hash = SHA256()
            hash.update(data: Data(operation.rawValue.utf8))
            hash.update(data: payload)
            let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
            let recovery = DaemonResolveOutcomeRequest(wikiID: wiki.rawValue, stamp: stamp,
                operation: operation.rawValue, payloadFingerprintSHA256Hex: digest)
            let reply = try await send(.resolveOutcome, payload: GRPCStoreMapping.encodeLegacyRequest(recovery),
                                       wiki: wiki, transport: transport)
            let resolved = try decoder.decode(DaemonResolveOutcomeReply.self, from: #require(reply.result))
            #expect(resolved.status == .committed)
            let recovered = try decoder.decode(DaemonAppendLogReply.self, from: #require(resolved.result))
            #expect(recovered == original)
        }
    }

    @Test func smallMutationsMatchLegacyAndEnforceStampPolicy() async throws {
        let directory = try makeDirectory()
        defer { remove(directory) }
        let daemon = WikiDaemon(containerDirectory: directory)
        let wiki = try createWiki(daemon)
        let exporter = FixtureStoreExporter(daemon: daemon)
        func stamp() -> DaemonMutationStamp {
            .init(requestID: ULID.generate(), expectedEpoch: daemon.daemonEpoch)
        }
        try await withSession(in: directory, handlers: makeGRPCStoreHandlers(daemon: daemon), daemon: daemon) { transport in
            let encoder = JSONEncoder()
            let decoder = JSONDecoder()
            let key = "stamp-parity"
            let metadata = try encoder.encode(DaemonSetMetadataRequest(key: key, value: "fixture"))
            expectUnexpected(try await send(.setMetadata, payload: metadata, wiki: wiki, transport: transport))
            let read = try encoder.encode(DaemonGetWikiStrategyStateRequest())
            expectUnexpected(try await send(.getWikiStrategyState, payload: read,
                                            wiki: wiki, transport: transport, stamp: stamp()))
            let grpcMetadata = try await send(.setMetadata, payload: metadata, wiki: wiki,
                                              transport: transport, stamp: stamp())
            let legacyMetadata = try await legacyReply(.setMetadata, payload: metadata, wiki: wiki,
                                                       exporter: exporter, stamp: stamp())
            #expect(grpcMetadata.error == legacyMetadata.error)
            let actualMetadata = try decoder.decode(DaemonSetMetadataReply.self, from: #require(grpcMetadata.result))
            let expectedMetadata = try decoder.decode(DaemonSetMetadataReply.self, from: #require(legacyMetadata.result))
            #expect(actualMetadata.outcome.status == expectedMetadata.outcome.status)
            #expect(actualMetadata.outcome.stamp != expectedMetadata.outcome.stamp)

            let vacuum = try encoder.encode(DaemonVacuumActivitiesRequest(dryRun: true))
            let grpcVacuum = try await send(.vacuumActivities, payload: vacuum, wiki: wiki,
                                            transport: transport, stamp: stamp())
            let legacyVacuum = try await legacyReply(.vacuumActivities, payload: vacuum, wiki: wiki,
                                                     exporter: exporter, stamp: stamp())
            #expect(grpcVacuum.error == legacyVacuum.error)
            let actualVacuum = try decoder.decode(DaemonVacuumActivitiesReply.self, from: #require(grpcVacuum.result))
            let expectedVacuum = try decoder.decode(DaemonVacuumActivitiesReply.self, from: #require(legacyVacuum.result))
            #expect(actualVacuum.report == expectedVacuum.report)
            #expect(actualVacuum.outcome.status == expectedVacuum.outcome.status)
            #expect(actualVacuum.outcome.stamp != expectedVacuum.outcome.stamp)
        }
    }

    @Test(arguments: [false, true])
    func bootstrapMatchesLegacy(withStrategy: Bool) async throws {
        let directory = try makeDirectory()
        defer { remove(directory) }
        let daemon = WikiDaemon(containerDirectory: directory)
        let wiki = try createWiki(daemon)
        let exporter = FixtureStoreExporter(daemon: daemon)
        try await withSession(in: directory, handlers: makeGRPCStoreHandlers(daemon: daemon), daemon: daemon) { transport in
            if withStrategy {
                let instructions = try await stage(Data("Keep references current.".utf8)) { operation, payload, stamp in
                    let reply = try await send(operation, payload: payload, wiki: wiki,
                                               transport: transport, stamp: stamp)
                    return try #require(reply.result)
                }
                let input = DaemonSaveWikiStrategyRequest(
                    name: "Fixture", instructions: instructions, expectedRevision: nil)
                let stamp = DaemonMutationStamp(requestID: ULID.generate(), expectedEpoch: daemon.daemonEpoch)
                let reply = try await send(.saveWikiStrategy, payload: JSONEncoder().encode(input), wiki: wiki,
                                           transport: transport, stamp: stamp)
                _ = try #require(reply.result)
            }
            let reply = try await send(.sessionBootstrap, payload: nil, wiki: wiki, transport: transport)
            let legacy = try await legacyReply(.sessionBootstrap, payload: nil, wiki: wiki, exporter: exporter)
            let decoder = JSONDecoder()
            let actual = try decoder.decode(DaemonStoreSessionBootstrap.self, from: #require(reply.result))
            #expect(reply.error == legacy.error)
            let expected = try decoder.decode(DaemonStoreSessionBootstrap.self, from: #require(legacy.result))
            #expect(actual == expected)
            #expect((actual.strategySnapshot != nil) == withStrategy)
        }
    }

    @Test func remoteStoreDecodesSuccessAndTypedFailures() async throws {
        let directory = try makeDirectory()
        defer { remove(directory) }
        let daemon = WikiDaemon(containerDirectory: directory)
        let wiki = try createWiki(daemon)
        let exporter = FixtureStoreExporter(daemon: daemon)
        try await withSession(in: directory, handlers: makeGRPCStoreHandlers(daemon: daemon), daemon: daemon) { transport in
            let remote = RemoteWikiStore(transport: transport, wikiID: wiki)
            let encoder = JSONEncoder()
            func stamp() -> DaemonMutationStamp {
                .init(requestID: ULID.generate(), expectedEpoch: daemon.daemonEpoch)
            }
            let key = "reply-contract"
            let value = "stored value"
            _ = try await remote.sendStore(.setMetadata,
                payload: encoder.encode(DaemonSetMetadataRequest(key: key, value: value)), stamp: stamp())
            let read = try encoder.encode(DaemonGetMetadataRequest(key: key))
            let result = try await remote.sendStore(.getMetadata, payload: read)
            #expect(try JSONDecoder().decode(DaemonGetMetadataReply.self, from: result).value == value)
            let success = try await send(.getMetadata, payload: read, wiki: wiki, transport: transport)
            #expect(success.error == nil)
            #expect(success.result == result)

            func compareFailure(_ operation: DaemonStoreOperation, payload: Data,
                                legacyPayload: Data? = nil, stamp: DaemonMutationStamp? = nil,
                                expected: DaemonStoreError) async throws {
                let grpc = try await send(operation, payload: payload, wiki: wiki, transport: transport, stamp: stamp)
                let legacy = try await legacyReply(operation, payload: legacyPayload ?? payload,
                    wiki: wiki, exporter: exporter, stamp: stamp)
                #expect(grpc.result == nil)
                #expect(legacy.result == nil)
                #expect(grpc.error == legacy.error)
                #expect(grpc.error == expected)
            }

            let missingChat = ChatID(rawValue: ULID.generate())
            let chat = try encoder.encode(DaemonGetChatRequest(id: missingChat.rawValue))
            do {
                _ = try await remote.sendStore(.getChat, payload: chat)
                Issue.record("Missing chat read succeeded")
            } catch WikiStoreError.chatNotFound(let id) {
                #expect(id == missingChat)
            } catch {
                Issue.record("Missing chat returned \(error)")
            }
            try await compareFailure(.getChat, payload: chat, expected: .chatNotFound(missingChat.rawValue))

            let instructions = try await stage(Data("Keep references current.".utf8)) { operation, payload, uploadStamp in
                try await remote.sendStore(operation, payload: payload, stamp: uploadStamp)
            }
            let wrongRevision = WikiStrategyRevision(rawValue: 1)
            let save = try encoder.encode(DaemonSaveWikiStrategyRequest(
                name: "Fixture", instructions: instructions, expectedRevision: wrongRevision.rawValue))
            do {
                _ = try await remote.sendStore(.saveWikiStrategy, payload: save, stamp: stamp())
                Issue.record("Stale strategy write succeeded")
            } catch let conflict as WikiStrategyConflictError {
                #expect(conflict.expectedRevision == wrongRevision)
                #expect(conflict.currentRevision == nil)
                #expect(conflict.currentStrategy == nil)
            }
            let legacyInstructions = try await stage(Data("Keep references current.".utf8)) { operation, payload, uploadStamp in
                let reply = try await legacyReply(operation, payload: payload, wiki: wiki, exporter: exporter, stamp: uploadStamp)
                return try #require(reply.result)
            }
            let legacySave = try encoder.encode(DaemonSaveWikiStrategyRequest(
                name: "Fixture", instructions: legacyInstructions, expectedRevision: wrongRevision.rawValue))
            let directInstructions = try await stage(Data("Keep references current.".utf8)) { operation, payload, uploadStamp in
                let reply = try await send(operation, payload: payload, wiki: wiki, transport: transport, stamp: uploadStamp)
                return try #require(reply.result)
            }
            let directSave = try encoder.encode(DaemonSaveWikiStrategyRequest(
                name: "Fixture", instructions: directInstructions, expectedRevision: wrongRevision.rawValue))
            try await compareFailure(.saveWikiStrategy, payload: directSave, legacyPayload: legacySave, stamp: stamp(), expected:
                .strategyRevisionConflict(.init(expectedRevision: wrongRevision.rawValue,
                                                currentRevision: nil, currentStrategy: nil)))
        }
    }

    @Test func pageReadsMatchLegacyExporter() async throws {
        let directory = try makeDirectory()
        defer { remove(directory) }
        let daemon = WikiDaemon(containerDirectory: directory)
        let wiki = try createWiki(daemon)
        let exporter = FixtureStoreExporter(daemon: daemon)
        try await withSession(in: directory, handlers: makeGRPCStoreHandlers(daemon: daemon), daemon: daemon) { transport in
            let encoder = JSONEncoder()
            let decoder = JSONDecoder()
            let remote = RemoteWikiStore(transport: transport, wikiID: wiki)
            let missingPageID = ULID.generate()
            let missingRead = try encoder.encode(DaemonGetPageRequest(id: missingPageID))
            let missing = try await send(.getPage, payload: missingRead, wiki: wiki, transport: transport)
            let legacyMissing = try await legacyReply(.getPage, payload: missingRead, wiki: wiki, exporter: exporter)
            #expect(missing.error == legacyMissing.error)
            #expect(missing.error == .notFound(missingPageID))
            #expect(missing.result == nil)
            do {
                _ = try await remote.sendStore(.getPage, payload: missingRead)
                Issue.record("Missing page read succeeded")
            } catch WikiStoreError.notFound(let missingID) {
                #expect(missingID == PageID(rawValue: missingPageID))
            }

            func compareList() async throws -> [DaemonPageSummary] {
                let list = try encoder.encode(DaemonListPagesRequest(sortBy: .newestFirst))
                let grpc = try await send(.listPages, payload: list, wiki: wiki, transport: transport)
                let legacy = try await legacyReply(.listPages, payload: list, wiki: wiki, exporter: exporter)
                #expect(grpc.error == legacy.error)
                let grpcList = try decoder.decode(DaemonListPagesReply.self, from: #require(grpc.result))
                let legacyList = try decoder.decode(DaemonListPagesReply.self, from: #require(legacy.result))
                #expect(grpcList.pages == legacyList.pages)
                #expect(grpcList.cursor.pageToken == legacyList.cursor.pageToken)
                #expect(grpcList.cursor.nextAvailable == legacyList.cursor.nextAvailable)
                return grpcList.pages
            }
            let initialPages = try await compareList()
            let body = Data("A body with café and 日本語.".utf8)
            let handle = try await stage(body) { operation, payload, stamp in
                try await remote.sendStore(operation, payload: payload, stamp: stamp)
            }
            let write = try encoder.encode(DaemonUpsertPageRequest(
                pageID: nil, title: "Page fixture", rawBody: handle,
                expectation: .expectedAbsence, author: "Fixture author", provenance: []))
            let stamp = DaemonMutationStamp(requestID: ULID.generate(), expectedEpoch: daemon.daemonEpoch)
            let created = try await remote.sendStore(.upsertPage, payload: write, stamp: stamp)
            let outcome = try decoder.decode(DaemonUpsertPageReply.self, from: created)
            let pageID = outcome.result.id
            #expect(outcome.result.didCreate)
            #expect(outcome.outcome.stamp.requestID == stamp.requestID)
            let listedPages = try await compareList()
            #expect(Set(listedPages.map(\.id)) == Set(initialPages.map(\.id)).union([pageID]))
            let read = try encoder.encode(DaemonGetPageRequest(id: pageID))

            let grpc = try await send(.getPage, payload: read, wiki: wiki, transport: transport)
            let legacy = try await legacyReply(.getPage, payload: read, wiki: wiki, exporter: exporter)
            #expect(grpc.error == legacy.error)
            let grpcPage = try decoder.decode(DaemonGetPageReply.self, from: #require(grpc.result))
            let legacyPage = try decoder.decode(DaemonGetPageReply.self, from: #require(legacy.result))
            #expect(grpcPage.page == legacyPage.page)
            #expect(grpcPage.bodyByteCount == legacyPage.bodyByteCount)
            #expect(grpcPage.body.declaredByteCount == legacyPage.body.declaredByteCount)
            #expect(grpcPage.body.sha256Hex == legacyPage.body.sha256Hex)
            let appResult = try await remote.sendStore(.getPage, payload: read)
            #expect(try decoder.decode(DaemonGetPageReply.self, from: appResult).page == legacyPage.page)

            // The adopted GetPage answers the body INLINE through ReadContent
            // (verified above by the digest and byte-count parity), so its
            // handle names the pinned version rather than a staged payload
            // handle. The legacy chunk read-back applies to the legacy reply
            // alone.
            let legacyRead = try encoder.encode(DaemonPayloadReadRequest(handleID: legacyPage.body.id, chunkIndex: 0))
            let legacyChunk = try await legacyReply(.payloadRead, payload: legacyRead, wiki: wiki, exporter: exporter)
            let legacyBytes = try decoder.decode(DaemonPayloadReadReply.self, from: #require(legacyChunk.result)).bytes
            #expect(legacyBytes == body)

            let indexHandle = try await stage(body) { operation, payload, stamp in
                try await remote.sendStore(operation, payload: payload, stamp: stamp)
            }
            let indexWrite = try encoder.encode(DaemonUpdateWikiIndexRequest(body: indexHandle))
            let indexStamp = DaemonMutationStamp(requestID: ULID.generate(), expectedEpoch: daemon.daemonEpoch)
            let index = try await send(.updateWikiIndex, payload: indexWrite, wiki: wiki, transport: transport, stamp: indexStamp)
            let indexReplay = try await send(.updateWikiIndex, payload: indexWrite, wiki: wiki, transport: transport, stamp: indexStamp)
            #expect(indexReplay.error == nil)
            let indexResult = try #require(index.result)
            #expect(indexReplay.result == indexResult)

            let headRequest = try encoder.encode(DaemonPageHeadVersionIDRequest(pageID: pageID))
            func head() async throws -> String {
                let reply = try await send(.pageHeadVersionID, payload: headRequest, wiki: wiki, transport: transport)
                let result = try #require(reply.result)
                let decoded = try decoder.decode(DaemonPageHeadVersionIDReply.self, from: result)
                return try #require(decoded.versionID)
            }
            let originalHead = try await head()
            let updatedBody = try await stage(Data("Updated body".utf8)) { operation, payload, stamp in
                try await remote.sendStore(operation, payload: payload, stamp: stamp)
            }
            let sourceRequest = DaemonAddBytelessSourceRequest(
                filename: "reference.md", mimeType: "text/markdown",
                provenance: .init(agentName: "test", agentKind: "software", agentVersion: "1",
                    activityKind: "fetch", plan: "https://example.test/reference",
                    externalRef: "https://example.test/reference", externalIdentity: "reference"), role: .primary)
            let sourceStamp = DaemonMutationStamp(requestID: ULID.generate(), expectedEpoch: daemon.daemonEpoch)
            let source = try await legacyReply(.addBytelessSource, payload: encoder.encode(sourceRequest),
                wiki: wiki, exporter: exporter, stamp: sourceStamp)
            let sourceID = try decoder.decode(DaemonAddBytelessSourceReply.self, from: #require(source.result)).source.id
            let provenance = DaemonPageVersionSourceInput(sourceID: sourceID, role: .supporting)
            let update = try encoder.encode(DaemonUpsertPageRequest(
                pageID: pageID, title: "Page fixture", rawBody: updatedBody,
                expectation: .expectedHead(versionID: originalHead), author: "Fixture editor", provenance: [provenance]))
            let unstamped = try await send(.upsertPage, payload: update, wiki: wiki, transport: transport)
            #expect(unstamped.error == AppDaemonFailure(code: .invalidRequest, message: "UpsertPage requires a mutation stamp").storeError)
            let updateStamp = DaemonMutationStamp(requestID: ULID.generate(), expectedEpoch: daemon.daemonEpoch)
            let updated = try await send(.upsertPage, payload: update, wiki: wiki, transport: transport, stamp: updateStamp)
            let updateResult = try #require(updated.result)
            let updateDTO = try decoder.decode(DaemonUpsertPageReply.self, from: updateResult)
            #expect(updateDTO.result == .init(id: pageID, didCreate: false))
            #expect(updateDTO.outcome.stamp.requestID == updateStamp.requestID)
            let replay = try await send(.upsertPage, payload: update, wiki: wiki, transport: transport, stamp: updateStamp)
            #expect(replay.error == updated.error)
            #expect(replay.result == updateResult)
            let provenanceRead = try encoder.encode(DaemonPageHeadSourcesRequest(pageID: pageID))
            let grpcSources = try await send(.pageHeadSources, payload: provenanceRead, wiki: wiki, transport: transport)
            let legacySources = try await legacyReply(.pageHeadSources, payload: provenanceRead, wiki: wiki, exporter: exporter)
            #expect(grpcSources.error == legacySources.error)
            let grpcProvenance = try decoder.decode(DaemonPageHeadSourcesReply.self, from: #require(grpcSources.result))
            let legacyProvenance = try decoder.decode(DaemonPageHeadSourcesReply.self, from: #require(legacySources.result))
            #expect(grpcProvenance == legacyProvenance)
            let storedSource = try #require(grpcProvenance.sources.first)
            #expect(grpcProvenance.sources.count == 1)
            #expect(storedSource.sourceID == sourceID)
            #expect(storedSource.role == .supporting)
            let currentHead = try await head()
            let staleWrite = try encoder.encode(DaemonUpsertPageRequest(
                pageID: pageID, title: "Page fixture", rawBody: nil,
                expectation: .expectedHead(versionID: originalHead), author: nil, provenance: []))
            let staleStamp = DaemonMutationStamp(requestID: ULID.generate(), expectedEpoch: daemon.daemonEpoch)
            let staleGRPC = try await send(.upsertPage, payload: staleWrite, wiki: wiki, transport: transport, stamp: staleStamp)
            let staleLegacy = try await legacyReply(.upsertPage, payload: staleWrite, wiki: wiki, exporter: exporter, stamp: staleStamp)
            #expect(staleGRPC.error == staleLegacy.error)
            #expect(staleGRPC.error == .pageConflict(.init(
                pageID: pageID, expectedVersionID: originalHead, actualVersionID: currentHead)))
        }
    }

    private func stage(
        _ bytes: Data, using call: (DaemonStoreOperation, Data, DaemonMutationStamp?) async throws -> Data
    ) async throws -> DaemonPayloadHandle {
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let begin = try await call(.payloadBegin, encoder.encode(DaemonPayloadBeginRequest(
            declaredByteCount: bytes.count, sha256Hex: digest)), nil)
        let upload = try decoder.decode(DaemonPayloadBeginReply.self, from: begin)
        _ = try await call(.payloadChunk, encoder.encode(DaemonPayloadChunkRequest(
            uploadID: upload.uploadID, orderIndex: 0, bytes: bytes, runningSHA256Hex: digest)), nil)
        let commit = try await call(.payloadCommit, encoder.encode(DaemonPayloadCommitRequest(uploadID: upload.uploadID)), nil)
        return try decoder.decode(DaemonPayloadCommitReply.self, from: commit).handle
    }

    private func createWiki(_ daemon: WikiDaemon, name: String = "gRPC dispatch fixture") throws -> WikiID {
        let data = try #require(daemon.testFixtureCreateWiki(name: name))
        return try JSONDecoder().decode(WikiDescriptor.self, from: data).id
    }

    private func legacyReply(_ operation: DaemonStoreOperation, payload: Data?, wiki: WikiID,
                             exporter: FixtureStoreExporter, stamp: DaemonMutationStamp? = nil) async throws -> DaemonStoreReply {
        let envelope = try GRPCStoreMapping.storeEnvelope(
            wikiID: wiki.rawValue, operation: operation.rawValue, stamp: stamp, payload: payload)
        let (stream, reply) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(1))
        exporter.storeOperation(wiki.rawValue, request: envelope) { data in
            reply.yield(data)
            reply.finish()
        }
        let data = try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                for await data in stream { return data }
                throw CancellationError()
            }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                throw Timeout()
            }
            defer { group.cancelAll() }
            return try #require(try await group.next())
        }
        let outer = try JSONDecoder().decode(DaemonDomainReply.self, from: data)
        return try DaemonStoreWire.decodeReply(#require(outer.payload))
    }

    /// One entry of the staged work list the daemon returns for missing
    /// embedding work.
    private struct WorkItem: Decodable, Equatable {
        let id: String
        let text: String
    }

    private func workItems(handleID: String, wiki: WikiID,
                           transport: GRPCStoreTransport) async throws -> [WorkItem] {
        let request = try JSONEncoder().encode(DaemonPayloadReadRequest(handleID: handleID, chunkIndex: 0))
        let reply = try await send(.payloadRead, payload: request, wiki: wiki, transport: transport)
        return try workItems(in: #require(reply.result))
    }

    private func workItems(handleID: String, wiki: WikiID,
                           exporter: FixtureStoreExporter) async throws -> [WorkItem] {
        let request = try JSONEncoder().encode(DaemonPayloadReadRequest(handleID: handleID, chunkIndex: 0))
        let legacy = try await legacyReply(.payloadRead, payload: request, wiki: wiki, exporter: exporter)
        return try workItems(in: #require(legacy.result))
    }

    private func workItems(in payload: Data) throws -> [WorkItem] {
        let read = try JSONDecoder().decode(DaemonPayloadReadReply.self, from: payload)
        // Fixture payloads fit one chunk. A larger payload must fail here, not
        // pass on a compared prefix.
        try #require(read.isFinal)
        return try JSONDecoder().decode([WorkItem].self, from: read.bytes)
    }

    /// The daemon JSON-encodes the work list on every call, and JSONEncoder
    /// does not fix key order. Equal items can stage as different bytes, so
    /// this compares the decoded items and the count, not the payload digest.
    private func compareStagedWork<Request: Encodable, Reply: Decodable>(
        _ operation: DaemonStoreOperation, _ input: Request, as type: Reply.Type,
        workID: KeyPath<Reply, String>, itemCount: KeyPath<Reply, Int>,
        wiki: WikiID, transport: GRPCStoreTransport, exporter: FixtureStoreExporter
    ) async throws {
        let payload = try JSONEncoder().encode(input)
        let reply = try await send(operation, payload: payload, wiki: wiki, transport: transport)
        let legacy = try await legacyReply(operation, payload: payload, wiki: wiki, exporter: exporter)
        let decoder = JSONDecoder()
        let actual = try decoder.decode(type, from: #require(reply.result))
        let expected = try decoder.decode(type, from: #require(legacy.result))
        #expect(reply.error == legacy.error)
        #expect(actual[keyPath: itemCount] == expected[keyPath: itemCount], "\(operation): item count")
        let actualItems = try await workItems(handleID: actual[keyPath: workID], wiki: wiki, transport: transport)
        let expectedItems = try await workItems(handleID: expected[keyPath: workID], wiki: wiki, exporter: exporter)
        #expect(actualItems == expectedItems, "\(operation): gRPC \(actualItems) vs legacy \(expectedItems)")
    }

    @Test func stampedBlobWritesMatchLegacyExporter() async throws {
        let directory = try makeDirectory()
        defer { remove(directory) }
        let daemon = WikiDaemon(containerDirectory: directory)
        let grpcWiki = try createWiki(daemon)
        let legacyWiki = try createWiki(daemon, name: "Legacy write fixture")
        let exporter = FixtureStoreExporter(daemon: daemon)
        try await withSession(in: directory, handlers: makeGRPCStoreHandlers(daemon: daemon), daemon: daemon) { transport in
            func grpc(_ operation: DaemonStoreOperation, _ payload: Data, _ stamp: DaemonMutationStamp?) async throws -> Data {
                let reply = try await send(operation, payload: payload, wiki: grpcWiki, transport: transport, stamp: stamp)
                return try #require(reply.result)
            }
            func legacy(_ operation: DaemonStoreOperation, _ payload: Data, _ stamp: DaemonMutationStamp?) async throws -> Data {
                let reply = try await legacyReply(operation, payload: payload, wiki: legacyWiki, exporter: exporter, stamp: stamp)
                #expect(reply.error == nil)
                return try #require(reply.result)
            }
            func compare<Input: Encodable, Reply: Decodable>(
                _ operation: DaemonStoreOperation, _ grpcInput: Input, _ legacyInput: Input, as: Reply.Type,
                outcome: KeyPath<Reply, DaemonMutationOutcome>, event: KeyPath<Reply, DaemonResourceChangeEvent?>
            ) async throws -> (Reply, Reply) {
                let grpcStamp = DaemonMutationStamp(requestID: ULID.generate(), expectedEpoch: daemon.daemonEpoch)
                let legacyStamp = DaemonMutationStamp(requestID: ULID.generate(), expectedEpoch: daemon.daemonEpoch)
                let grpcReply = try await send(operation, payload: JSONEncoder().encode(grpcInput),
                    wiki: grpcWiki, transport: transport, stamp: grpcStamp)
                let xpcReply = try await legacyReply(operation, payload: JSONEncoder().encode(legacyInput),
                    wiki: legacyWiki, exporter: exporter, stamp: legacyStamp)
                #expect(grpcReply.error == xpcReply.error)
                let lhs = try JSONDecoder().decode(Reply.self, from: #require(grpcReply.result))
                let rhs = try JSONDecoder().decode(Reply.self, from: #require(xpcReply.result))
                #expect(lhs[keyPath: outcome].stamp == grpcStamp)
                #expect(rhs[keyPath: outcome].stamp == legacyStamp)
                #expect(lhs[keyPath: outcome].status == .committed)
                #expect(rhs[keyPath: outcome].status == .committed)
                #expect(lhs[keyPath: event]?.kind == rhs[keyPath: event]?.kind)
                #expect(lhs[keyPath: event]?.change == rhs[keyPath: event]?.change)
                return (lhs, rhs)
            }

            let bytes = Data("# Fixture\n\nTest content.".utf8)
            let grpcStrategy = try await stage(bytes, using: grpc)
            let legacyStrategy = try await stage(bytes, using: legacy)
            let (strategy, legacyStrategyReply) = try await compare(.saveWikiStrategy,
                DaemonSaveWikiStrategyRequest(name: "Fixture", instructions: grpcStrategy, expectedRevision: nil),
                DaemonSaveWikiStrategyRequest(name: "Fixture", instructions: legacyStrategy, expectedRevision: nil),
                as: DaemonSaveWikiStrategyReply.self, outcome: \.outcome, event: \.event)
            guard case .saved(let revision, let snapshot) = strategy.result,
                  case .saved(let legacyRevision, let legacySnapshot) = legacyStrategyReply.result else {
                Issue.record("Expected both strategy saves to advance the revision")
                return
            }
            #expect(revision == legacyRevision)
            #expect(snapshot?.name == legacySnapshot?.name)
            #expect(snapshot?.instructions == legacySnapshot?.instructions)
            #expect(snapshot?.revision == legacySnapshot?.revision)

            let grpcIndex = try await stage(bytes, using: grpc)
            let legacyIndex = try await stage(bytes, using: legacy)
            _ = try await compare(.updateWikiIndex, DaemonUpdateWikiIndexRequest(body: grpcIndex),
                                  DaemonUpdateWikiIndexRequest(body: legacyIndex),
                                  as: DaemonUpdateWikiIndexReply.self, outcome: \.outcome, event: \.event)

            let create = DaemonCreatePageRequest(title: "Fixture page", body: nil, createdBy: nil, provenance: [])
            let (page, legacyPage) = try await compare(.createPage, create, create,
                as: DaemonCreatePageReply.self, outcome: \.outcome, event: \.event)
            #expect(page.page.title == legacyPage.page.title)
            #expect(page.bodyByteCount == legacyPage.bodyByteCount)
            #expect(page.event?.id == page.page.id)
            #expect(legacyPage.event?.id == legacyPage.page.id)

            let update = DaemonUpdatePageRequest(id: page.page.id, title: "Updated", body: nil, lastEditedBy: nil, provenance: [])
            let legacyUpdate = DaemonUpdatePageRequest(id: legacyPage.page.id, title: update.title, body: nil, lastEditedBy: nil, provenance: [])
            let (updated, legacyUpdated) = try await compare(.updatePage, update, legacyUpdate,
                as: DaemonUpdatePageReply.self, outcome: \.outcome, event: \.event)
            #expect(updated.event?.id == page.page.id)
            #expect(legacyUpdated.event?.id == legacyPage.page.id)

            expectUnexpected(try await send(.updatePage, payload: JSONEncoder().encode(update),
                                            wiki: grpcWiki, transport: transport))
            let stamp = DaemonMutationStamp(requestID: ULID.generate(), expectedEpoch: daemon.daemonEpoch)
            let rejectedRead = try await send(.getWikiIndex, payload: Data(), wiki: grpcWiki,
                                              transport: transport, stamp: stamp)
            expectUnexpected(rejectedRead, containing: "Blob reads cannot carry a mutation stamp")
        }
    }

    @Test func readRepliesMatchLegacyExporter() async throws {
        let directory = try makeDirectory()
        defer { remove(directory) }
        let daemon = WikiDaemon(containerDirectory: directory)
        let wiki = try createWiki(daemon)
        let exporter = FixtureStoreExporter(daemon: daemon)
        try await withSession(in: directory, handlers: makeGRPCStoreHandlers(daemon: daemon), daemon: daemon) { transport in
            func compare<Input: Encodable, Reply: Decodable & Equatable>(
                _ operation: DaemonStoreOperation, _ input: Input, as type: Reply.Type,
                matches: (Reply, Reply) -> Bool = { $0 == $1 }
            ) async throws {
                let payload = try JSONEncoder().encode(input)
                let reply = try await send(operation, payload: payload, wiki: wiki, transport: transport)
                let legacy = try await legacyReply(operation, payload: payload, wiki: wiki, exporter: exporter)
                let decoder = JSONDecoder()
                let actual = try decoder.decode(type, from: #require(reply.result))
                let expected = try decoder.decode(type, from: #require(legacy.result))
                #expect(reply.error == legacy.error)
                #expect(matches(actual, expected), "\(operation): gRPC \(actual) vs legacy \(expected)")
            }

            let missingID = wiki.rawValue
            try await compare(.sourceOrigin, DaemonSourceOriginRequest(sourceID: missingID), as: DaemonSourceOriginReply.self)
            try await compare(.pageOrigin, DaemonPageOriginRequest(pageID: missingID), as: DaemonPageOriginReply.self)
            try await compare(.getWikiStrategyState, DaemonGetWikiStrategyStateRequest(), as: DaemonGetWikiStrategyStateReply.self)
            try await compare(.listChats, DaemonListChatsRequest(), as: DaemonListChatsReply.self)
            try await compare(.listBookmarkNodes, DaemonListBookmarkNodesRequest(), as: DaemonListBookmarkNodesReply.self)
            try await compare(.listSources, DaemonListSourcesRequest(), as: DaemonListSourcesReply.self)
            try await compare(.getWikiStrategy, DaemonGetWikiStrategyRequest(), as: DaemonGetWikiStrategyReply.self)
            try await compareStagedWork(
                .missingSourceEmbeddingWork, DaemonMissingSourceEmbeddingWorkRequest(),
                as: DaemonMissingSourceEmbeddingWorkReply.self, workID: \.work.id, itemCount: \.itemCount,
                wiki: wiki, transport: transport, exporter: exporter)
            try await compareStagedWork(
                .missingPageEmbeddingWork, DaemonMissingPageEmbeddingWorkRequest(),
                as: DaemonMissingPageEmbeddingWorkReply.self, workID: \.work.id, itemCount: \.itemCount,
                wiki: wiki, transport: transport, exporter: exporter)
        }
    }
}
#endif
