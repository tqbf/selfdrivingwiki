#if os(macOS)
import CryptoKit
import Foundation
import Synchronization
import WikiDaemonContract
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiAPIContract
import WikiFSTypes

/// Store requests that exchange staging handles must share one admitted session.
public struct GRPCStoreTransport: RemoteWikiStoreTransport {
    private struct UploadID: Hashable, Sendable {
        let rawValue: String
    }

    /// Byte totals for uploads in progress. The chunk acknowledgment is empty
    /// on the wire, so the legacy progress fields are reconstructed from the
    /// ordered chunks sent through this transport. An upload that is
    /// abandoned without a failure keeps its total until the transport goes
    /// away.
    private final class UploadProgress: Sendable {
        let byteCounts = Mutex<[UploadID: Int]>([:])
    }

    private let session: AppDaemonSessionClient
    private let uploadProgress = UploadProgress()

    private final class StoreStreams: Sendable {
        struct Subscription {
            let id: UUID
            let epoch: UInt64
            let task: Task<Void, Never>
        }

        let tasks = Mutex<[WikiID: Subscription]>([:])

        deinit { tasks.withLock { $0.values.forEach { $0.task.cancel() } } }
    }

    private let streams = StoreStreams()
    private let deliverEvent: (@Sendable (Data) -> Void)?
    private let streamFailed: @Sendable (WikiID, any Error) -> Void

    public init(
        session: AppDaemonSessionClient,
        deliverEvent: (@Sendable (Data) -> Void)? = nil,
        streamFailed: @escaping @Sendable (WikiID, any Error) -> Void = { wikiID, error in
            DebugLog.store("Store event stream ended for \(wikiID.rawValue): \(error)")
        }
    ) {
        self.session = session
        self.deliverEvent = deliverEvent
        self.streamFailed = streamFailed
    }

    public func stopStoreEvents() {
        stopStoreEvents(notifying: nil)
    }

    func stopStoreEvents(notifying failure: AppDaemonFailure?) {
        let stopped = streams.tasks.withLock { tasks in
            let stopped = tasks
            tasks.removeAll()
            return stopped
        }
        for (wikiID, subscription) in stopped {
            subscription.task.cancel()
            if let failure { streamFailed(wikiID, failure) }
        }
    }

    private func startStoreEvents(_ reply: DaemonSinkHandshakeReply) {
        guard let deliverEvent else { return }
        streams.tasks.withLock { tasks in
            for watermark in reply.perWiki {
                let wikiID = WikiID(rawValue: watermark.wikiID)
                // A different wiki's handshake can advertise a newer cursor
                // than this live stream has delivered. Keep the live stream.
                if tasks[wikiID]?.epoch == reply.daemonEpoch { continue }
                tasks[wikiID]?.task.cancel()
                let id = UUID()
                let cursor = AppDaemonStoreEventCursor.with {
                    $0.epoch = reply.daemonEpoch
                    $0.sequence = watermark.lastSequence
                }
                let task = session.subscribeStoreEvents(wikiID: wikiID, cursor: cursor) { frame in
                    guard case .store(let store) = frame.event, store.hasWikiID,
                          store.wikiID.value == wikiID.rawValue, frame.epoch == cursor.epoch else {
                        throw Self.invalidReply
                    }
                    guard frame.sequence > cursor.sequence else { return }
                    let batch = try store.batch.map(Self.storeChange)
                    let event = DaemonStoreEvent(epoch: frame.epoch, wikiID: wikiID.rawValue,
                        sequence: frame.sequence, changeToken: store.changeToken, batch: batch)
                    let data = try JSONEncoder().encode(DaemonStoreEventEnvelope(event: event))
                    try Task.checkCancellation()
                    deliverEvent(data)
                } ended: { [weak streams, streamFailed] error in
                    let wasCurrent = streams?.tasks.withLock { tasks in
                        guard tasks[wikiID]?.id == id else { return false }
                        tasks.removeValue(forKey: wikiID)
                        return true
                    } ?? false
                    if wasCurrent { streamFailed(wikiID, error) }
                }
                tasks[wikiID] = .init(id: id, epoch: reply.daemonEpoch, task: task)
            }
        }
    }

    private static func storeChange(_ event: AppDaemonResourceChange) throws -> DaemonResourceChangeEvent {
        let change: String
        switch event.kind {
        case .created: change = "created"
        case .updated: change = "updated"
        case .deleted: change = "deleted"
        case .unspecified, .UNRECOGNIZED:
            // A current daemon only stamps concrete change kinds.
            throw invalidReply
        }
        let target: (kind: String?, id: String)
        switch event.target {
        case .page(let value): target = ("page", value.id.value)
        case .source(let value): target = ("source", value.id.value)
        case .chat(let value): target = ("chat", value.id.value)
        case .bookmark(let value): target = ("bookmark", value.id.value)
        case .log(let value): target = ("log", value.id.value)
        case .systemPrompt(let value): target = ("systemPrompt", value.legacyID)
        case .wikiIndex(let value): target = ("wikiIndex", value.legacyID)
        case .strategy(let value): target = ("strategy", value.legacyID)
        case .legacyUnclassified(let value): target = (nil, value.id)
        case nil: throw invalidReply
        }
        return .init(kind: target.kind, id: target.id, change: change, seq: event.seq)
    }

    public var connectionIdentifier: String? { nil }

    private static func sourceVersion(_ value: AppDaemonSourceVersion) throws -> DaemonSourceVersion {
        guard value.hasSourceID, value.hasFetchedAt else { throw invalidReply }
        return .init(id: value.id, sourceID: value.sourceID.value,
                     parentID: value.hasParentID ? value.parentID : nil,
                     blobHash: value.hasBlobHash ? value.blobHash : nil,
                     mimeType: value.hasMimeType ? value.mimeType : nil,
                     activityID: value.hasActivityID ? value.activityID : nil,
                     externalIdentity: value.hasExternalIdentity ? value.externalIdentity : nil,
                     fetchedAt: value.fetchedAt.date)
    }

    private static func pageSource(_ value: AppDaemonPageVersionSource) throws -> DaemonPageVersionSource {
        guard value.hasPageVersionID, value.hasSourceID else { throw invalidReply }
        let role: DaemonPageVersionSourceRole
        switch value.role {
        case .primary: role = .primary
        case .supporting: role = .supporting
        default: throw invalidReply
        }
        return .init(pageVersionID: value.pageVersionID.value, sourceID: value.sourceID.value, role: role)
    }

    public func send(_ request: DaemonDomainRequest) async throws -> DaemonDomainReply {
        try await sendWithPageBody(request, propagateUnauthenticated: false).reply
    }

    /// The exact-arity `RemoteWikiStoreTransport` witness. The type's own
    /// declaration must be the unambiguous match for `send` and for the protocol:
    /// without it, a one-argument `sendWithPageBody` call resolves to the
    /// protocol's default implementation (an exact match beats a defaulted
    /// argument), which calls `send` back — infinite async recursion.
    public func sendWithPageBody(
        _ request: DaemonDomainRequest
    ) async throws -> (reply: DaemonDomainReply, pageBody: Data?) {
        try await sendWithPageBody(request, propagateUnauthenticated: false)
    }

    func sendWithPageBody(
        _ request: DaemonDomainRequest, propagateUnauthenticated: Bool = false
    ) async throws -> (reply: DaemonDomainReply, pageBody: Data?) {
        let reply: DaemonStoreReply
        var pageBody: Data?
        do {
            let result = try await sendResult(request, pageBody: &pageBody)
            reply = DaemonStoreReply(result: result, error: nil)
        } catch let failure as AppDaemonFailure where !failure.isTransportFailure {
            if propagateUnauthenticated && failure.code == .unauthenticated { throw failure }
            reply = DaemonStoreReply(result: nil, error: failure.storeError)
        }
        return (.init(version: request.version, requestID: request.requestID, family: request.family,
                      operation: request.operation, payload: try DaemonStoreWire.encode(reply)), pageBody)
    }

    /// The `wiki.api.v1` session client for the adopted reads (D4): it
    /// shares the app–daemon session's connection and bearer, so there is
    /// no second transport and no second credential.
    var wikiAPI: WikiApiSessionClient { WikiApiSessionClient(session: session) }

    /// Assembles a pinned content reference's full text in bounded reads
    /// (the server's advertised `max_read_bytes` per call), ending when the
    /// offsets say the content is complete. A chunk that makes no progress
    /// is an invalid reply, never an infinite loop.
    private static func readPinnedBody(
        _ wikiAPI: WikiApiSessionClient, wikiID: WikiID,
        reference: WikiAPIContentRef.OneOf_Reference
    ) async throws -> Data {
        let chunkLimit = WikiApiServiceProvider.maxReadBytes
        var assembled = Data()
        var offset: UInt64 = 0
        var totalSize: UInt64 = 0
        while true {
            let reply = try await wikiAPI.readContent(
                wikiID: wikiID, reference: reference, offset: offset, limit: chunkLimit)
            totalSize = reply.totalSize
            // Offsets must move forward within the text; empty data is only
            // legal at the end (offset == total_size).
            guard offset <= totalSize, reply.nextOffset >= offset,
                  reply.nextOffset <= totalSize else {
                throw AppDaemonFailure(
                    code: .invalidEnvelope, message: "Invalid ReadContent reply offsets")
            }
            guard reply.nextOffset > offset else {
                guard offset >= totalSize, reply.data.isEmpty else {
                    throw AppDaemonFailure(
                        code: .invalidEnvelope, message: "ReadContent made no progress")
                }
                break
            }
            assembled.append(reply.data)
            offset = reply.nextOffset
            if offset >= totalSize { break }
        }
        return assembled
    }

    private func sendResult(_ request: DaemonDomainRequest, pageBody: inout Data?) async throws -> Data {
        guard request.family == .store, let envelope = request.payload,
              let operation = DaemonStoreOperation(rawValue: request.operation) else {
            throw Self.invalidRequest
        }
        let store = try Self.decode(DaemonStoreRequest.self, envelope)
        guard store.operation == request.operation else { throw Self.invalidRequest }
        let payload: Data
        switch Self.route(for: operation) {
        case .dedicated:
            payload = try await sendDedicated(operation, store: store, pageBody: &pageBody)
        case .small:
            payload = try await sendSmall(operation, store: store)
        case .list:
            payload = try await Self.sendList(session, operation: operation, wikiID: store.wikiID, payload: store.payload)
        case .blob:
            payload = try await Self.sendBlob(session, operation: operation, store: store)
        case .mutation:
            payload = try await Self.sendMutation(operation, store: store, session: session)
        }
        return payload
    }

    /// Returns the snapshot and the positions needed to begin writes and subscriptions.
    public func sessionBootstrap(
        wikiID: WikiID
    ) async throws -> (snapshot: DaemonStoreSessionBootstrap, daemonEpoch: UInt64, eventCursor: AppDaemonStoreEventCursor) {
        let reply = try await session.getStoreSessionBootstrap(.with { $0.wikiID.value = wikiID.rawValue })
        let cursor = AppDaemonStoreEventCursor.with {
            $0.epoch = reply.eventCursorEpoch
            $0.sequence = reply.eventCursorSequence
        }
        return (try GRPCStoreMapping.storeSessionBootstrap(from: reply), reply.daemonEpoch, cursor)
    }

    private func sendDedicated(
        _ operation: DaemonStoreOperation, store: DaemonStoreRequest, pageBody: inout Data?
    ) async throws -> Data {
        let payload: Data
        switch operation {
        case .sinkHandshake:
            let reply = try await session.getStoreSinkHandshake()
            let watermarks = try reply.perWiki.map { watermark in
                guard watermark.hasWikiID, !watermark.wikiID.value.isEmpty else { throw Self.invalidReply }
                return DaemonSinkHandshakeWatermark(wikiID: watermark.wikiID.value,
                    changeToken: watermark.changeToken, lastSequence: watermark.lastSequence)
            }
            let handshake = DaemonSinkHandshakeReply(daemonEpoch: reply.daemonEpoch, perWiki: watermarks)
            payload = try JSONEncoder().encode(handshake)
            startStoreEvents(handshake)
        case .getPage:
            let input = try Self.decode(DaemonGetPageRequest.self, store.payload)
            // Adopted read (D4): the wiki.api.v1 GetPage reply carries the
            // head version id on the page AND its content reference, so the
            // body read through ReadContent is pinned to the version the
            // metadata describes — the app–daemon copy answered atomically,
            // and the adoption keeps the reply self-consistent. An absent
            // page surfaces as the same typed store error the app–daemon
            // path threw (identifier context included).
            let reply = try await wikiAPI.getPage(
                wikiID: WikiID(rawValue: store.wikiID),
                pageID: PageID(rawValue: input.id))
            let page = reply.page
            guard page.hasVersionID,
                  case .pageVersion(let versionReference) = page.content.reference,
                  versionReference.hasVersionID else {
                throw Self.invalidReply
            }
            let bytes = try await Self.readPinnedBody(
                wikiAPI, wikiID: WikiID(rawValue: store.wikiID),
                reference: .pageVersion(versionReference))
            pageBody = bytes
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let metadata = DaemonPageMetadata(
                id: page.pageID.value, title: page.title, slug: page.slug,
                createdAt: page.createdAt.date, updatedAt: page.updatedAt.date, version: Int(page.versionNumber),
                createdBy: page.hasCreatedBy ? page.createdBy : nil,
                lastEditedBy: page.hasLastEditedBy ? page.lastEditedBy : nil)
            // The handle id names the pinned version (the body's identity on
            // this surface); the count and digest verify the bytes read.
            let handle = DaemonPayloadHandle(
                id: page.versionID.value, declaredByteCount: bytes.count, sha256Hex: digest)
            payload = try JSONEncoder().encode(DaemonGetPageReply(
                page: metadata, body: handle, bodyByteCount: bytes.count))
        case .upsertPage:
            let input = try Self.decode(DaemonUpsertPageRequest.self, store.payload)
            guard let stamp = store.stamp else {
                throw AppDaemonFailure(code: .invalidRequest, message: "UpsertPage requires a mutation stamp")
            }
            var request = AppDaemonUpsertPageRequest()
            request.wikiID.value = store.wikiID
            request.title = input.title
            if let target = input.pageID { request.target.value = target }
            if let author = input.author { request.author = author }
            if let handle = input.rawBody { request.bodyHandle.id = Data(handle.id.utf8) }
            request.provenance = try input.provenance.map(Self.blobPageSource)
            request.stamp = try Self.mutationWireStamp(for: stamp)
            switch input.expectation {
            case .unrestricted:
                request.unrestricted = .init()
            case .expectedAbsence:
                request.expectedAbsent = .init()
            case .expectedHead(let versionID):
                guard let target = input.pageID else {
                    throw AppDaemonFailure(code: .invalidRequest, message: "Expected head requires a page ID")
                }
                request.expectedHead = .with {
                    $0.pageID.value = target
                    $0.expectedVersionID = versionID
                }
            }
            let output = try await session.upsertPage(request)
            guard output.hasPageID, output.hasOutcome else { throw Self.invalidReply }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            payload = try encoder.encode(DaemonUpsertPageReply(
                result: .init(id: output.pageID.value, didCreate: output.didCreate),
                outcome: Self.blobOutcome(output.outcome),
                event: Self.blobEvent(output.hasEvent ? output.event : nil)))
        case .sessionBootstrap:
            let bootstrap = try await sessionBootstrap(wikiID: WikiID(rawValue: store.wikiID))
            payload = try JSONEncoder().encode(bootstrap.snapshot)
            // Bootstrap can prepare a wiki absent from the daemon-wide handshake.
            startStoreEvents(.init(daemonEpoch: bootstrap.eventCursor.epoch, perWiki: [
                .init(wikiID: store.wikiID, changeToken: bootstrap.snapshot.changeToken,
                      lastSequence: bootstrap.eventCursor.sequence)
            ]))
        case .chatTranscriptCheckpoint:
            let input = try Self.decode(DaemonChatTranscriptCheckpointRequest.self, store.payload)
            let output = try await session.storeSmall(.with {
                $0.wikiID.value = store.wikiID
                $0.operation = .chatTranscriptCheckpoint(.with { $0.chatID.value = input.chatID })
            })
            guard output.wikiID.value == store.wikiID,
                  case .chatTranscriptCheckpoint(let result) = output.operation,
                  result.hasCheckpoint else { throw Self.invalidReply }
            payload = try JSONEncoder().encode(DaemonChatTranscriptCheckpointReply(
                checkpoint: .init(rawValue: result.checkpoint.rawValue)))
        case .chatAttachments:
            let input = try Self.decode(DaemonChatAttachmentsRequest.self, store.payload)
            let output = try await session.storeSmall(.with {
                $0.wikiID.value = store.wikiID
                $0.operation = .chatAttachments(.with { $0.chatID.value = input.chatID })
            })
            guard output.wikiID.value == store.wikiID,
                  case .chatAttachments(let result) = output.operation else { throw Self.invalidReply }
            let targets = try result.targets.map { target -> DaemonChatAttachmentTarget in
                switch target.target {
                case .page(let id): return .page(id: id.value)
                case .source(let id): return .source(id: id.value)
                case .chat(let id): return .chat(id: id.value)
                case nil: throw Self.invalidReply
                }
            }
            payload = try JSONEncoder().encode(DaemonChatAttachmentsReply(targets: targets))
        case .fetchState:
            let input = try Self.decode(DaemonFetchStateRequest.self, store.payload)
            let output = try await session.storeSmall(.with {
                $0.wikiID.value = store.wikiID
                $0.operation = .fetchState(.with { $0.sourceID.value = input.sourceID })
            })
            guard output.wikiID.value == store.wikiID,
                  case .fetchState(let result) = output.operation else { throw Self.invalidReply }
            let state: DaemonSourceFetchState?
            switch result.state {
            case .unspecified: state = nil
            case .pending: state = .pending
            case .formatJobPending: state = .formatJobPending
            case .complete: state = .complete
            default: throw Self.invalidReply
            }
            payload = try JSONEncoder().encode(DaemonFetchStateReply(state: state))
        case .wikiStrategyRevision:
            _ = try Self.decode(DaemonWikiStrategyRevisionRequest.self, store.payload)
            let output = try await session.storeSmall(.with {
                $0.wikiID.value = store.wikiID
                $0.operation = .wikiStrategyRevision(.init())
            })
            guard output.wikiID.value == store.wikiID,
                  case .wikiStrategyRevision(let result) = output.operation else { throw Self.invalidReply }
            payload = try JSONEncoder().encode(DaemonWikiStrategyRevisionReply(
                revision: result.hasRevision ? result.revision : nil))
        case .workspacePageVersion:
            let input = try Self.decode(DaemonWorkspacePageVersionRequest.self, store.payload)
            let output = try await session.storeSmall(.with {
                $0.wikiID.value = store.wikiID
                $0.operation = .workspacePageVersion(.with {
                    $0.workspaceID = input.workspaceID
                    $0.pageID.value = input.pageID
                })
            })
            guard output.wikiID.value == store.wikiID,
                  case .workspacePageVersion(let result) = output.operation else { throw Self.invalidReply }
            payload = try JSONEncoder().encode(DaemonWorkspacePageVersionReply(
                versionID: result.hasVersionID ? result.versionID : nil))
        case .getMetadata:
            let input = try Self.decode(DaemonGetMetadataRequest.self, store.payload)
            let output = try await session.storeSmall(.with {
                $0.wikiID.value = store.wikiID
                $0.operation = .getMetadata(.with { $0.key = input.key })
            })
            guard output.wikiID.value == store.wikiID, case .getMetadata(let result) = output.operation else {
                throw AppDaemonFailure(code: .storeUnexpected, message: "Invalid GetMetadata reply")
            }
            payload = try JSONEncoder().encode(DaemonGetMetadataReply(value: result.hasValue ? result.value : nil))
        case .hasImageSiblings:
            let input = try Self.decode(DaemonHasImageSiblingsRequest.self, store.payload)
            let output = try await session.storeSmall(.with {
                $0.wikiID.value = store.wikiID
                $0.operation = .hasImageSiblings_p(.with { $0.sourceID.value = input.sourceID })
            })
            guard output.wikiID.value == store.wikiID, case .hasImageSiblings_p(let result) = output.operation else {
                throw AppDaemonFailure(code: .storeUnexpected, message: "Invalid HasImageSiblings reply")
            }
            payload = try JSONEncoder().encode(DaemonHasImageSiblingsReply(hasSiblings: result.hasSiblings_p))
        case .hasProcessedMarkdown:
            let input = try Self.decode(DaemonHasProcessedMarkdownRequest.self, store.payload)
            let output = try await session.storeSmall(.with {
                $0.wikiID.value = store.wikiID
                $0.operation = .hasProcessedMarkdown_p(.with { $0.sourceID.value = input.sourceID })
            })
            guard output.wikiID.value == store.wikiID, case .hasProcessedMarkdown_p(let result) = output.operation else {
                throw AppDaemonFailure(code: .storeUnexpected, message: "Invalid HasProcessedMarkdown reply")
            }
            payload = try JSONEncoder().encode(DaemonHasProcessedMarkdownReply(hasAny: result.hasAny_p))
        case .pageHeadVersionID:
            let input = try Self.decode(DaemonPageHeadVersionIDRequest.self, store.payload)
            let output = try await session.storeSmall(.with {
                $0.wikiID.value = store.wikiID
                $0.operation = .pageHeadVersionID(.with { $0.pageID.value = input.pageID })
            })
            guard output.wikiID.value == store.wikiID, case .pageHeadVersionID(let result) = output.operation else {
                throw Self.invalidReply
            }
            payload = try JSONEncoder().encode(DaemonPageHeadVersionIDReply(
                versionID: result.hasVersionID ? result.versionID : nil))
        case .resolveChatByTitle:
            let input = try Self.decode(DaemonResolveChatByTitleRequest.self, store.payload)
            let output = try await session.storeSmall(.with {
                $0.wikiID.value = store.wikiID
                $0.operation = .resolveChatByTitle(.with { $0.title = input.title })
            })
            guard output.wikiID.value == store.wikiID, case .resolveChatByTitle(let result) = output.operation else {
                throw Self.invalidReply
            }
            payload = try JSONEncoder().encode(DaemonResolveChatByTitleReply(
                chatID: result.hasChatID ? result.chatID.value : nil))
        case .resolveSourceByName:
            let input = try Self.decode(DaemonResolveSourceByNameRequest.self, store.payload)
            let output = try await session.storeSmall(.with {
                $0.wikiID.value = store.wikiID
                $0.operation = .resolveSourceByName(.with { $0.displayName = input.displayName })
            })
            guard output.wikiID.value == store.wikiID, case .resolveSourceByName(let result) = output.operation else {
                throw Self.invalidReply
            }
            payload = try JSONEncoder().encode(DaemonResolveSourceByNameReply(
                sourceID: result.hasSourceID ? result.sourceID.value : nil))
        case .resolveTitleToID:
            let input = try Self.decode(DaemonResolveTitleToIDRequest.self, store.payload)
            let output = try await session.storeSmall(.with {
                $0.wikiID.value = store.wikiID
                $0.operation = .resolveTitleToID(.with { $0.title = input.title })
            })
            guard output.wikiID.value == store.wikiID, case .resolveTitleToID(let result) = output.operation else {
                throw Self.invalidReply
            }
            payload = try JSONEncoder().encode(DaemonResolveTitleToIDReply(
                pageID: result.hasPageID ? result.pageID.value : nil))
        case .activeContentVersion:
            let input = try Self.decode(DaemonActiveContentVersionRequest.self, store.payload)
            let output = try await session.storeSmall(.with {
                $0.wikiID.value = store.wikiID
                $0.operation = .activeContentVersion(.with { $0.sourceID.value = input.sourceID })
            })
            guard output.wikiID.value == store.wikiID,
                  case .activeContentVersion(let result) = output.operation else { throw Self.invalidReply }
            payload = try JSONEncoder().encode(DaemonActiveContentVersionReply(
                version: result.hasVersion ? Self.sourceVersion(result.version) : nil))
        case .initialContentVersion:
            let input = try Self.decode(DaemonInitialContentVersionRequest.self, store.payload)
            let output = try await session.storeSmall(.with {
                $0.wikiID.value = store.wikiID
                $0.operation = .initialContentVersion(.with { $0.sourceID.value = input.sourceID })
            })
            guard output.wikiID.value == store.wikiID,
                  case .initialContentVersion(let result) = output.operation else { throw Self.invalidReply }
            payload = try JSONEncoder().encode(DaemonInitialContentVersionReply(
                version: result.hasVersion ? Self.sourceVersion(result.version) : nil))
        case .sourceVersion:
            let input = try Self.decode(DaemonSourceVersionRequest.self, store.payload)
            let output = try await session.storeSmall(.with {
                $0.wikiID.value = store.wikiID
                $0.operation = .sourceVersion(.with { $0.versionID = input.versionID })
            })
            guard output.wikiID.value == store.wikiID,
                  case .sourceVersion(let result) = output.operation else { throw Self.invalidReply }
            payload = try JSONEncoder().encode(DaemonSourceVersionReply(
                version: result.hasVersion ? Self.sourceVersion(result.version) : nil))
        case .pageHeadSources:
            let input = try Self.decode(DaemonPageHeadSourcesRequest.self, store.payload)
            let output = try await session.storeSmall(.with {
                $0.wikiID.value = store.wikiID
                $0.operation = .pageHeadSources(.with { $0.pageID.value = input.pageID })
            })
            guard output.wikiID.value == store.wikiID,
                  case .pageHeadSources(let result) = output.operation else { throw Self.invalidReply }
            payload = try JSONEncoder().encode(DaemonPageHeadSourcesReply(sources: result.sources.map(Self.pageSource)))
        case .pageVersionSources:
            let input = try Self.decode(DaemonPageVersionSourcesRequest.self, store.payload)
            let output = try await session.storeSmall(.with {
                $0.wikiID.value = store.wikiID
                $0.operation = .pageVersionSources(.with { $0.versionID = input.versionID })
            })
            guard output.wikiID.value == store.wikiID,
                  case .pageVersionSources(let result) = output.operation else { throw Self.invalidReply }
            payload = try JSONEncoder().encode(DaemonPageVersionSourcesReply(sources: result.sources.map(Self.pageSource)))
        case .upgradeSearchIndex:
            _ = try Self.decode(DaemonSearchUpgradeStartRequest.self, store.payload)
            let output = try await session.upgradeSearchIndex(.with { $0.wikiID.value = store.wikiID })
            let outcome: DaemonSearchUpgradeStartOutcome
            switch output.outcome {
            case .started: outcome = .started
            case .notNeeded: outcome = .notNeeded
            case .embedderUnavailable: outcome = .embedderUnavailable
            default: throw AppDaemonFailure(code: .storeUnexpected, message: "Invalid UpgradeSearchIndex outcome")
            }
            guard let total = Int(exactly: output.scannedTotal) else {
                throw AppDaemonFailure(code: .storeUnexpected, message: "UpgradeSearchIndex total is out of range")
            }
            payload = try JSONEncoder().encode(DaemonSearchUpgradeStartReply(outcome: outcome, total: total))
        case .resolveOutcome:
            let input = try Self.decode(DaemonResolveOutcomeRequest.self, store.payload)
            guard input.wikiID == store.wikiID,
                  let original = DaemonStoreOperation(rawValue: input.operation),
                  let arm = GRPCStoreMapping.mutationOutcomeArm(for: original) else {
                throw Self.invalidRequest
            }
            let digest = try Self.digest(input.payloadFingerprintSHA256Hex)
            let output = try await session.resolveStoreOutcome(.with {
                $0.wikiID.value = input.wikiID
                $0.stamp.requestID = Data(input.stamp.requestID.utf8)
                $0.stamp.expectedEpoch = input.stamp.expectedEpoch
                $0.originalArm = arm
                $0.originalPayloadDigest = digest
            })
            let result: DaemonResolveOutcomeReply
            switch output.outcome {
            case .known(let value):
                // The wire groups joined and committed outcomes into one known result.
                result = .init(status: .committed, result: value.originalReplyPayload)
            case .unknown:
                result = .init(status: .outcomeUnknown, result: nil)
            case nil:
                throw Self.invalidReply
            }
            payload = try JSONEncoder().encode(result)
        case .payloadBegin:
            let input = try Self.decode(DaemonPayloadBeginRequest.self, store.payload)
            let digest = try Self.digest(input.sha256Hex)
            let size = try Self.unsigned(input.declaredByteCount)
            let output = try await session.beginPayloadUpload(.with {
                $0.wikiID.value = store.wikiID
                $0.totalBytes = size
                $0.sha256 = digest
            })
            payload = try JSONEncoder().encode(DaemonPayloadBeginReply(uploadID: Self.identifier(output.uploadID)))
        case .payloadChunk:
            let input = try Self.decode(DaemonPayloadChunkRequest.self, store.payload)
            let digest = try Self.digest(input.runningSHA256Hex)
            let index = try Self.unsigned(input.orderIndex)
            do {
                _ = try await session.appendPayloadChunk(.with {
                    $0.uploadID = Data(input.uploadID.utf8)
                    $0.chunkIndex = index
                    $0.chunk = input.bytes
                    $0.runningSha256 = digest
                })
            } catch {
                forgetUpload(input.uploadID)
                throw error
            }
            // The gRPC acknowledgment is empty. Reconstruct legacy progress
            // from the ordered chunks acknowledged on this upload.
            let receivedBytes = uploadProgress.byteCounts.withLock { counts in
                counts[UploadID(rawValue: input.uploadID), default: 0] += input.bytes.count
                return counts[UploadID(rawValue: input.uploadID), default: 0]
            }
            payload = try JSONEncoder().encode(DaemonPayloadChunkReply(
                receivedChunkCount: input.orderIndex + 1, receivedByteCount: receivedBytes))
        case .payloadCommit:
            let input = try Self.decode(DaemonPayloadCommitRequest.self, store.payload)
            // A commit ends its upload, whether it succeeds or fails.
            defer { forgetUpload(input.uploadID) }
            let output = try await session.commitPayloadUpload(.with { $0.uploadID = Data(input.uploadID.utf8) })
            guard output.hasHandle, output.hasExpiresAt, output.sha256.count == 32,
                  let size = Int(exactly: output.size) else { throw Self.invalidReply }
            let handle = try DaemonPayloadHandle(id: Self.identifier(output.handle.id), declaredByteCount: size,
                sha256Hex: output.sha256.map { String(format: "%02x", $0) }.joined())
            payload = try JSONEncoder().encode(DaemonPayloadCommitReply(handle: handle, expiresAt: output.expiresAt.date))
        case .payloadRead:
            let input = try Self.decode(DaemonPayloadReadRequest.self, store.payload)
            let index = try Self.unsigned(input.chunkIndex)
            let output = try await session.readPayloadChunk(.with {
                $0.handle.id = Data(input.handleID.utf8)
                $0.chunkIndex = index
            })
            guard let size = Int(exactly: output.totalSize), let count = Int(exactly: output.chunkCount) else {
                throw Self.invalidReply
            }
            payload = try JSONEncoder().encode(DaemonPayloadReadReply(totalByteCount: size, chunkIndex: input.chunkIndex,
                chunkCount: count, bytes: output.chunk, isFinal: output.isFinal))
        default:
            throw AppDaemonFailure(code: .capabilityMismatch, message: "Store operation is not mapped to gRPC: \(operation.rawValue)")
        }
        return payload
    }

    private func sendSmall(_ operation: DaemonStoreOperation, store: DaemonStoreRequest) async throws -> Data {
        func encodeReply<Input: Decodable, Reply: Encodable>(
            using mapping: (Input, String, AppDaemonSessionClient) async throws -> Reply
        ) async throws -> Data {
            let input = try Self.decode(Input.self, store.payload)
            let reply = try await mapping(input, store.wikiID, session)
            return try JSONEncoder().encode(reply)
        }

        if store.stamp != nil, !DaemonStoreOperation.smallMutators.contains(operation) {
            throw AppDaemonFailure(code: .invalidRequest, message: "StoreSmall reads cannot carry a mutation stamp")
        }
        let stamp = try store.stamp.map(Self.mutationWireStamp(for:))

        func encodeMutationReply<Input: Decodable, Reply: Encodable>(
            using mapping: (Input, String, AppDaemonSessionClient, AppDaemonMutationStamp?) async throws -> Reply
        ) async throws -> Data {
            let input = try Self.decode(Input.self, store.payload)
            let reply = try await mapping(input, store.wikiID, session, stamp)
            return try JSONEncoder().encode(reply)
        }

        switch operation {
        case .activeExtractionProvenance: return try await encodeReply(using: Self.activeExtractionProvenance)
        case .chatUsageSummary: return try await encodeReply(using: Self.chatUsageSummary)
        case .getChat: return try await encodeReply(using: Self.getChat)
        case .getWikiStrategyState: return try await encodeReply(using: Self.getWikiStrategyState)
        case .pageOKFMetadata: return try await encodeReply(using: Self.pageOKFMetadata)
        case .pageOrigin: return try await encodeReply(using: Self.pageOrigin)
        case .rendererInputByteCount: return try await encodeReply(using: Self.rendererInputByteCount)
        case .rendererSourcePreference: return try await encodeReply(using: Self.rendererSourcePreference)
        case .rendererSourcePresentation: return try await encodeReply(using: Self.rendererSourcePresentation)
        case .searchSimilar: return try await encodeReply(using: Self.searchSimilar)
        case .searchSimilarChats: return try await encodeReply(using: Self.searchSimilarChats)
        case .searchSimilarSources: return try await encodeReply(using: Self.searchSimilarSources)
        case .setMetadata: return try await encodeMutationReply(using: Self.setMetadata)
        case .sourceMarkdownOKFMetadata: return try await encodeReply(using: Self.sourceMarkdownOKFMetadata)
        case .sourceMatchingURLIdentity: return try await encodeReply(using: Self.sourceMatchingURLIdentity)
        case .sourceOrigin: return try await encodeReply(using: Self.sourceOrigin)
        case .vacuumActivities: return try await encodeMutationReply(using: Self.vacuumActivities)
        case .vacuumBlobs: return try await encodeMutationReply(using: Self.vacuumBlobs)
        case .vacuumPageVersions: return try await encodeMutationReply(using: Self.vacuumPageVersions)
        case .workspaceSummary: return try await encodeReply(using: Self.workspaceSummary)
        default:
            throw AppDaemonFailure(code: .capabilityMismatch,
                                   message: "Store operation is not mapped to StoreSmall: \(operation.rawValue)")
        }
    }

    /// Ends the byte accounting for one upload.
    private func forgetUpload(_ rawValue: String) {
        uploadProgress.byteCounts.withLock { counts in
            counts[UploadID(rawValue: rawValue)] = nil
        }
    }

    /// The wire form of a caller's mutation stamp. The request ID must be a
    /// canonical ULID, which is what the daemon's admission ledger keys on.
    static func mutationWireStamp(for stamp: DaemonMutationStamp) throws -> AppDaemonMutationStamp {
        let requestIDLength = 26
        let crockfordAlphabet: Set<UInt8> = Set("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8)
        let bytes = Data(stamp.requestID.utf8)
        guard bytes.count == requestIDLength, let first = bytes.first, first <= UInt8(ascii: "7"),
              bytes.allSatisfy(crockfordAlphabet.contains) else {
            throw AppDaemonFailure(code: .invalidRequest, message: "Invalid mutation stamp request ID")
        }
        return .with {
            $0.requestID = bytes
            $0.expectedEpoch = stamp.expectedEpoch
        }
    }

    private static var invalidRequest: AppDaemonFailure { .init(code: .invalidRequest, message: "Invalid store staging request") }
    private static var invalidReply: AppDaemonFailure { .init(code: .storeUnexpected, message: "Invalid store staging reply") }

    private static func decode<T: Decodable>(_ type: T.Type, _ data: Data?) throws -> T {
        guard let data else { throw invalidRequest }
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw invalidRequest }
    }

    private static func unsigned(_ value: Int) throws -> UInt64 {
        guard let value = UInt64(exactly: value) else { throw invalidRequest }
        return value
    }

    private static func identifier(_ data: Data) throws -> String {
        guard let value = String(data: data, encoding: .utf8), !value.isEmpty else { throw invalidReply }
        return value
    }

    private static func digest(_ hex: String) throws -> Data {
        let bytes = Array(hex.utf8)
        guard bytes.count == 64 else { throw invalidRequest }
        return try Data(stride(from: 0, to: bytes.count, by: 2).map { index in
            guard let byte = UInt8(String(decoding: bytes[index...index + 1], as: UTF8.self), radix: 16) else {
                throw invalidRequest
            }
            return byte
        })
    }
}
#endif
