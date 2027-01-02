#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiAPIContract
import WikiFSTypes

extension GRPCStoreTransport {
    private static var listReplyFailure: AppDaemonFailure {
        .init(code: .storeUnexpected, message: "Invalid StoreList reply")
    }

    static func sendList(_ session: AppDaemonSessionClient, operation: DaemonStoreOperation,
                         wikiID: String, payload: Data?) async throws -> Data {
        struct Pagination: Decodable { let pageToken: String? }
        let decoder = JSONDecoder()
        let data = payload ?? Data("{}".utf8)
        let token = try decoder.decode(Pagination.self, from: data).pageToken
        func decode<T: Decodable>(_ type: T.Type) throws -> T { try decoder.decode(type, from: data) }
        func call(_ arm: AppDaemonStoreListRequest.OneOf_Operation) async throws -> AppDaemonStoreListReply.OneOf_Operation {
            let reply = try await session.storeList(.with {
                $0.wikiID.value = wikiID
                $0.operation = arm
                if let token { $0.pageToken = token }
            })
            guard reply.hasWikiID, reply.wikiID.value == wikiID, let result = reply.operation else {
                throw listReplyFailure
            }
            return result
        }
        func cursor(_ token: String) -> DaemonReplyCursor {
            .init(pageToken: token.isEmpty ? nil : token, nextAvailable: !token.isEmpty, accumulatedEncodedByteCount: 0)
        }
        func encode<T: Encodable>(_ value: T) throws -> Data { try JSONEncoder().encode(value) }
        func limit<T: FixedWidthInteger>(_ value: Int) throws -> T {
            guard let result = T(exactly: value) else {
                throw AppDaemonFailure(code: .invalidRequest, message: "List limit is outside the int32 range")
            }
            return result
        }
        switch operation {
        case .chatMessages:
            let input = try decode(DaemonChatMessagesRequest.self)
            guard case .chatMessages(let r) = try await call(.chatMessages(.with { $0.chatID.value = input.chatID })) else { throw listReplyFailure }
            // The daemon currently omits events; the DTO requires them.
            return try encode(DaemonChatMessagesReply(messages: r.messages.map(storeChatMessage), cursor: cursor(r.nextPageToken)))
        case .deletionImpact:
            let input = try decode(DaemonDeletionImpactRequest.self)
            let targets: [AppDaemonResourceDeletionTarget] = input.targets.map { target in .with {
                switch target {
                case .page(let id): $0.page.value = id
                case .source(let id): $0.source.value = id
                }
            } }
            guard case .deletionImpact(let r) = try await call(.deletionImpact(.with { $0.targets = targets })), r.hasImpact else { throw listReplyFailure }
            // The daemon only sends the link count, not the blockers needed to assess deletion.
            guard targets.isEmpty else {
                throw AppDaemonFailure(code: .storeUnexpected, message: "Deletion impact reply omits blocker details")
            }
            return try encode(DaemonDeletionImpactReply(impact: .init(linkingPages: [], bookmarks: [], provenanceBlockers: [], incomingLinkCount: Int(r.impact.incomingLinkCount)), cursor: cursor(r.nextPageToken)))
        case .embedDescriptors:
            guard case .embedDescriptors(let r) = try await call(.embedDescriptors(.init())) else { throw listReplyFailure }
            return try encode(DaemonEmbedDescriptorsReply(entries: r.entries.map { entry in
                let d = entry.descriptor
                guard entry.hasSourceID, entry.hasDescriptor, d.hasID else { throw listReplyFailure }
                return .init(sourceID: entry.sourceID.value, descriptor: .init(id: d.id.value,
                    mimeType: d.hasMimeType ? d.mimeType : nil, externalIdentity: d.hasExternalIdentity ? d.externalIdentity : nil,
                    agentName: d.hasAgentName ? d.agentName : nil, planURL: d.hasPlanURL ? d.planURL : nil))
            }, cursor: cursor(r.nextPageToken)))
        case .listAllChatsOrderedByID:
            guard case .listAllChatsOrderedByID(let r) = try await call(.listAllChatsOrderedByID(.init())) else { throw listReplyFailure }
            return try encode(DaemonListAllChatsOrderedByIDReply(chats: r.chats.map(listChatSummary), cursor: cursor(r.nextPageToken)))
        case .listBookmarkNodes:
            guard case .listBookmarkNodes(let r) = try await call(.listBookmarkNodes(.init())) else { throw listReplyFailure }
            // Deferred: the daemon refuses nonempty results until bookmark fields can round-trip.
            guard r.nodes.isEmpty else { throw AppDaemonFailure(code: .operationFailed, message: "Bookmark node mapping is deferred") }
            return try encode(DaemonListBookmarkNodesReply(nodes: [], cursor: cursor(r.nextPageToken)))
        case .listChats:
            guard case .listChats(let r) = try await call(.listChats(.init())) else { throw listReplyFailure }
            return try encode(DaemonListChatsReply(chats: r.chats.map(listChatSummary), cursor: cursor(r.nextPageToken)))
        case .listPages:
            let input = try decode(DaemonListPagesRequest.self)
            // Adopted read (D4): wiki.api.v1 ListPages with the requested
            // sort. UNSPECIFIED would serve the daemon's default, but the
            // app always names one, so every order maps explicitly.
            let sortBy: WikiAPIPageSortBy
            switch input.sortBy {
            case .lastUpdated: sortBy = .lastUpdated
            case .titleAZ: sortBy = .titleAz
            case .newestFirst: sortBy = .newestFirst
            }
            let reply = try await WikiApiSessionClient(session: session).listPages(
                wikiID: WikiID(rawValue: wikiID),
                pageCursor: token,
                sortBy: sortBy)
            let pages = reply.pages.map { page in
                DaemonPageSummary(id: page.pageID.value, title: page.title,
                                  updatedAt: page.updatedAt.date, createdAt: page.createdAt.date)
            }
            let nextToken = reply.hasNextPageCursor ? reply.nextPageCursor : ""
            return try encode(DaemonListPagesReply(pages: pages, cursor: cursor(nextToken)))
        case .listPersistedChatTurns:
            let input = try decode(DaemonListPersistedChatTurnsRequest.self)
            guard case .listPersistedChatTurns(let r) = try await call(.listPersistedChatTurns(.with { $0.chatID.value = input.chatID })) else { throw listReplyFailure }
            return try encode(DaemonListPersistedChatTurnsReply(turns: r.turns.map(storePersistedTurn), cursor: cursor(r.nextPageToken)))
        case .listSources:
            guard case .listSources(let r) = try await call(.listSources(.init())) else { throw listReplyFailure }
            return try encode(DaemonListSourcesReply(sources: r.sources.map(storeSourceSummary), cursor: cursor(r.nextPageToken)))
        case .markedSourceIDs:
            guard case .markedSourceIds(let r) = try await call(.markedSourceIds(.init())) else { throw listReplyFailure }
            return try encode(DaemonMarkedSourceIDsReply(sourceIDs: r.sourceIds.map(\.value), cursor: cursor(r.nextPageToken)))
        case .pageEditHistory:
            let input = try decode(DaemonPageEditHistoryRequest.self)
            guard case .pageEditHistory(let r) = try await call(.pageEditHistory(.with { $0.pageID.value = input.pageID })) else { throw listReplyFailure }
            return try encode(DaemonPageEditHistoryReply(entries: r.entries.map { p in
                guard p.hasVersionID, p.hasSavedAt else { throw listReplyFailure }
                return .init(versionID: p.versionID.value, title: p.title, blobHash: p.hasBlobHash ? p.blobHash : nil,
                    agentName: .init(rawValue: p.agentName), agentKind: p.agentKind, activityKind: p.activityKind,
                    plan: p.hasPlan ? p.plan : nil, externalRef: p.hasExternalRef ? p.externalRef : nil,
                    runTitle: p.hasRunTitle ? p.runTitle : nil, savedAt: p.savedAt.date)
            }, cursor: cursor(r.nextPageToken)))
        case .pagesCitingSources:
            let input = try decode(DaemonPagesCitingSourcesRequest.self)
            let count = input.limit
            guard case .pagesCitingSources(let r) = try await call(.pagesCitingSources(.with {
                $0.sourceIds = input.sourceIDs.map { id in .with { $0.value = id } }
                $0.limit = try limit(count)
            })) else { throw listReplyFailure }
            return try encode(DaemonPagesCitingSourcesReply(pages: r.pages.map {
                .init(pageID: $0.pageID.value, title: $0.hasTitle ? $0.title : nil)
            }, cursor: cursor(r.nextPageToken)))
        case .pageVersionHistory:
            let input = try decode(DaemonPageVersionHistoryRequest.self)
            guard case .pageVersionHistory(let r) = try await call(.pageVersionHistory(.with { $0.pageID.value = input.pageID })) else { throw listReplyFailure }
            return try encode(DaemonPageVersionHistoryReply(versions: r.versions.map { v in
                guard v.hasID, v.hasPageID, v.hasSavedAt else { throw listReplyFailure }
                return .init(id: v.id.value, pageID: v.pageID.value, parentID: v.hasParentID ? v.parentID.value : nil,
                    mergeParentID: v.hasMergeParentID ? v.mergeParentID.value : nil, blobHash: v.blobHash,
                    title: v.title, activityID: v.hasActivityID ? v.activityID : nil, savedAt: v.savedAt.date)
            }, cursor: cursor(r.nextPageToken)))
        case .processedMarkdownAgentNames:
            let input = try decode(DaemonProcessedMarkdownAgentNamesRequest.self)
            guard case .processedMarkdownAgentNames(let r) = try await call(.processedMarkdownAgentNames(.with { $0.sourceID.value = input.sourceID })) else { throw listReplyFailure }
            return try encode(DaemonProcessedMarkdownAgentNamesReply(entries: r.entries.map {
                .init(versionID: $0.versionID.value, agentName: $0.agentName)
            }, cursor: cursor(r.nextPageToken)))
        case .processedMarkdownAlternatives:
            let input = try decode(DaemonProcessedMarkdownAlternativesRequest.self)
            guard case .processedMarkdownAlternatives(let r) = try await call(.processedMarkdownAlternatives(.with { $0.sourceID.value = input.sourceID })) else { throw listReplyFailure }
            // Deferred: the daemon cannot represent nonempty extraction alternatives.
            guard r.alternatives.isEmpty else { throw AppDaemonFailure(code: .operationFailed, message: "Extraction alternative mapping is deferred") }
            let handle = try await storeReadHandle(session, id: Data(r.contents.id.utf8), expectedCount: r.contentByteCount)
            return try encode(DaemonProcessedMarkdownAlternativesReply(alternatives: [], contents: handle,
                contentByteCount: handle.declaredByteCount, cursor: cursor(r.nextPageToken)))
        case .processedMarkdownHistory:
            let input = try decode(DaemonProcessedMarkdownHistoryRequest.self)
            guard case .processedMarkdownHistory(let r) = try await call(.processedMarkdownHistory(.with { $0.sourceID.value = input.sourceID })) else { throw listReplyFailure }
            let handle = try await storeReadHandle(session, id: Data(r.contents.id.utf8), expectedCount: r.contentByteCount)
            return try encode(DaemonProcessedMarkdownHistoryReply(versions: r.versions.map(storeMarkdownHeader), contents: handle,
                contentByteCount: handle.declaredByteCount, cursor: cursor(r.nextPageToken)))
        case .readChatTranscriptPage:
            let input = try decode(DaemonReadChatTranscriptPageRequest.self)
            let count = input.limit
            guard case .readChatTranscriptPage(let r) = try await call(.readChatTranscriptPage(.with {
                $0.chatID.value = input.chatID
                $0.limit = try limit(count)
                if let after = input.after { $0.after.rawValue = after.rawValue }
            })), r.hasPage, r.page.hasCheckpoint else { throw listReplyFailure }
            let items = try r.page.items.map(storePersistedTranscriptItem)
            return try encode(DaemonReadChatTranscriptPageReply(page: .init(items: items,
                checkpoint: .init(rawValue: r.page.checkpoint.rawValue),
                nextCursor: r.page.hasNextCursor ? .init(rawValue: r.page.nextCursor.rawValue) : nil), cursor: cursor(r.nextPageToken)))
        case .recentLogEntries:
            let input = try decode(DaemonRecentLogEntriesRequest.self)
            let count = input.limit
            guard case .recentLogEntries(let r) = try await call(.recentLogEntries(.with { $0.limit = try limit(count) })) else { throw listReplyFailure }
            let entries = try r.entries.map(storeLogEntry)
            return try encode(DaemonRecentLogEntriesReply(entries: entries, cursor: cursor(r.nextPageToken)))
        case .siblingImageResolvers:
            guard case .siblingImageResolvers(let r) = try await call(.siblingImageResolvers(.init())) else { throw listReplyFailure }
            return try encode(DaemonSiblingImageResolversReply(entries: r.entries.map { entry in
                .init(sourceID: entry.sourceID.value, resolvers: entry.resolvers.map {
                    .init(originalPath: $0.originalPath, sourceID: $0.sourceID.value)
                })
            }, cursor: cursor(r.nextPageToken)))
        case .sourceDerivedChains:
            guard case .sourceDerivedChains(let r) = try await call(.sourceDerivedChains(.init())) else { throw listReplyFailure }
            return try encode(DaemonSourceDerivedChainsReply(entries: r.entries.map {
                .init(sourceID: $0.sourceID.value, chain: $0.chain.map(\.value))
            }, cursor: cursor(r.nextPageToken)))
        case .sourceEditHistory:
            let input = try decode(DaemonSourceEditHistoryRequest.self)
            guard case .sourceEditHistory(let r) = try await call(.sourceEditHistory(.with { $0.sourceID.value = input.sourceID })) else { throw listReplyFailure }
            return try encode(DaemonSourceEditHistoryReply(origins: r.origins.map(listSourceOrigin), cursor: cursor(r.nextPageToken)))
        case .sourceOriginsBySource:
            guard case .sourceOriginsBySource(let r) = try await call(.sourceOriginsBySource(.init())) else { throw listReplyFailure }
            return try encode(DaemonSourceOriginsBySourceReply(entries: r.entries.map {
                guard $0.hasSourceID, $0.hasOrigin else { throw listReplyFailure }
                return .init(sourceID: $0.sourceID.value, origin: try listSourceOrigin($0.origin))
            }, cursor: cursor(r.nextPageToken)))
        case .sourcesWithPendingFormatJobs:
            guard case .sourcesWithPendingFormatJobs(let r) = try await call(.sourcesWithPendingFormatJobs(.init())) else { throw listReplyFailure }
            return try encode(DaemonSourcesWithPendingFormatJobsReply(sourceIDs: r.sourceIds.map(\.value), cursor: cursor(r.nextPageToken)))
        case .workspaceConflicts:
            let input = try decode(DaemonWorkspaceConflictsRequest.self)
            guard case .workspaceConflicts(let r) = try await call(.workspaceConflicts(.with { $0.workspaceID.value = input.workspaceID })) else { throw listReplyFailure }
            return try encode(DaemonWorkspaceConflictsReply(conflicts: r.conflicts.map { v in
                guard v.hasWorkspaceID, v.hasPageID, v.hasCreatedAt else { throw listReplyFailure }
                return .init(workspaceID: v.workspaceID.value, pageID: v.pageID.value,
                    baseVersionID: v.hasBaseVersionID ? v.baseVersionID.value : nil,
                    mainVersionID: v.hasMainVersionID ? v.mainVersionID.value : nil,
                    workspaceTarget: try listWorkspaceTarget(v), createdAt: v.createdAt.date)
            }, cursor: cursor(r.nextPageToken)))
        case .workspaceRefs:
            let input = try decode(DaemonWorkspaceRefsRequest.self)
            guard case .workspaceRefs(let r) = try await call(.workspaceRefs(.with { $0.workspaceID.value = input.workspaceID })) else { throw listReplyFailure }
            return try encode(DaemonWorkspaceRefsReply(refs: r.refs.map { v in
                guard v.hasWorkspaceID, v.hasOwnerID, v.hasUpdatedAt else { throw listReplyFailure }
                return .init(workspaceID: v.workspaceID.value, ownerID: v.ownerID.value,
                    baseVersionID: v.hasBaseVersionID ? v.baseVersionID.value : nil,
                    versionID: v.hasVersionID ? v.versionID.value : nil, blobHash: v.hasBlobHash ? v.blobHash : nil,
                    title: v.hasTitle ? v.title : nil, updatedAt: v.updatedAt.date)
            }, cursor: cursor(r.nextPageToken)))
        default:
            throw AppDaemonFailure(code: .invalidRequest, message: "Not a StoreList operation: \(operation.rawValue)")
        }
    }

    private static func listChatSummary(_ v: AppDaemonChatSummary) throws -> DaemonChatSummary {
        guard v.hasID, v.hasCreatedAt, v.hasUpdatedAt, v.kind == .edit else { throw listReplyFailure }
        return .init(id: v.id.value, kind: .edit, title: v.title, createdAt: v.createdAt.date,
            updatedAt: v.updatedAt.date, messageCount: Int(v.messageCount),
            acpSessionId: v.hasAcpSessionID ? v.acpSessionID.value : nil,
            modelProviderId: v.hasModelProviderID ? v.modelProviderID.value : nil,
            modelId: v.hasModelID ? v.modelID.value : nil,
            configuredThinkingOptionID: v.hasConfiguredThinkingOptionID ? v.configuredThinkingOptionID.value : nil,
            effectiveThinkingOptionID: v.hasEffectiveThinkingOptionID ? v.effectiveThinkingOptionID.value : nil)
    }

    private static func listWorkspaceTarget(_ v: AppDaemonWorkspaceConflict) throws -> DaemonWorkspaceConflictTarget {
        switch v.workspaceTarget.value {
        case .pageVersion(let id): return .pageVersion(id: id.value)
        case .stagedBlob(let hash): return .stagedBlob(hash: hash)
        // The current daemon omits this required target.
        case nil: throw AppDaemonFailure(code: .storeUnexpected, message: "Workspace conflict reply is missing its target")
        }
    }

    static func storeLogEntry(_ value: AppDaemonLogEntry) throws -> DaemonLogEntry {
        guard value.hasID, value.hasTimestamp else { throw listReplyFailure }
        let kind: DaemonLogEntry.Kind = switch value.kind {
        case .ingest: .ingest
        case .query: .query
        case .lint: .lint
        case .unspecified, .UNRECOGNIZED(_): throw listReplyFailure
        }
        return .init(
            id: value.id.value,
            timestamp: value.timestamp.date,
            kind: kind,
            title: value.title,
            note: value.hasNote ? value.note : nil)
    }

    static func storePersistedTranscriptItem(
        _ value: AppDaemonPersistedChatTranscriptItem
    ) throws -> DaemonPersistedChatTranscriptItem {
        guard value.hasCursor, value.hasItem, value.hasCreatedAt else {
            throw listReplyFailure
        }
        return .init(
            cursor: .init(rawValue: value.cursor.rawValue),
            item: try storeTranscriptItem(value.item),
            projectedEventJSON: value.hasProjectedEventJson ? value.projectedEventJson : nil,
            projectedPlainText: value.projectedPlainText,
            createdAt: value.createdAt.date,
            summary: value.hasSummary ? value.summary : nil)
    }

    private static func storeTranscriptItem(
        _ value: AppDaemonChatTranscriptItem
    ) throws -> DaemonChatTranscriptItem {
        switch value.item {
        case .message(let message):
            guard message.hasTurnID, message.hasCreatedAt else { throw listReplyFailure }
            let role: DaemonChatTranscriptMessageRole = switch message.role {
            case .user: .user
            case .assistant: .assistant
            case .reasoning: .reasoning
            case .unspecified, .UNRECOGNIZED(_): throw listReplyFailure
            }
            return .message(.init(
                messageID: message.messageID, turnID: message.turnID.value,
                role: role, text: message.text, createdAt: message.createdAt.date))
        case .toolCall(let toolCall):
            guard toolCall.hasTurnID, toolCall.hasUpdatedAt else { throw listReplyFailure }
            let status: DaemonChatToolCallStatus = switch toolCall.status {
            case .pending: .pending
            case .running: .running
            case .completed: .completed
            case .failed: .failed
            case .cancelled: .cancelled
            case .unspecified, .UNRECOGNIZED(_): throw listReplyFailure
            }
            return .toolCall(.init(
                toolCallID: toolCall.toolCallID, turnID: toolCall.turnID.value,
                toolName: toolCall.toolName, status: status,
                detail: toolCall.hasDetail ? toolCall.detail : nil,
                output: toolCall.hasOutput ? toolCall.output : nil,
                permissionRequestID: toolCall.hasPermissionRequestID ? toolCall.permissionRequestID : nil,
                updatedAt: toolCall.updatedAt.date))
        case .systemNotice(let notice):
            guard notice.hasCreatedAt else { throw listReplyFailure }
            let kind: DaemonChatSystemNoticeKind = switch notice.kind {
            case .session: .session
            case .recovery: .recovery
            case .queue: .queue
            case .diagnostics: .diagnostics
            case .unspecified, .UNRECOGNIZED(_): throw listReplyFailure
            }
            return .systemNotice(.init(
                noticeID: notice.noticeID,
                turnID: notice.hasTurnID ? notice.turnID.value : nil,
                kind: kind, title: notice.title, message: notice.message,
                createdAt: notice.createdAt.date))
        case .turnFailure(let failure):
            guard failure.hasTurnID, failure.hasCreatedAt else { throw listReplyFailure }
            let category: DaemonChatTurnFailureCategory = switch failure.category {
            case .cancelled: .cancelled
            case .interrupted: .interrupted
            case .runtimeError: .runtimeError
            case .permissionDenied: .permissionDenied
            case .transportError: .transportError
            case .unspecified, .UNRECOGNIZED(_): throw listReplyFailure
            }
            return .turnFailure(.init(
                failureID: failure.failureID, turnID: failure.turnID.value,
                category: category, message: failure.message,
                createdAt: failure.createdAt.date))
        case nil:
            throw listReplyFailure
        }
    }

    private static func listSourceOrigin(_ p: AppDaemonSourceOrigin) throws -> DaemonSourceOrigin {
        guard p.hasFetchedAt else { throw listReplyFailure }
        return .init(versionID: p.versionID, agentName: p.agentName, agentKind: p.agentKind,
            activityKind: p.activityKind, plan: p.hasPlan ? p.plan : nil,
            externalRef: p.hasExternalRef ? p.externalRef : nil, externalIdentity: p.hasExternalIdentity ? p.externalIdentity : nil,
            runTitle: p.hasRunTitle ? p.runTitle : nil, fetchedAt: p.fetchedAt.date)
    }
}
#endif
