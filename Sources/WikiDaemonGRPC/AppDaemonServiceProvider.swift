#if os(macOS)
import Foundation
import GRPCCore
import GRPCProtobuf
import WikiDaemonContract
import WikiDaemonGRPCContract

/// The daemon-side gRPC service implementation for the first slice
/// (credential admission, capabilities, registry read, registry events).
///
/// Shape per the contract: the provider is THIN. Workload answers come from
/// the injected ``Handlers`` (the same shared application operations the XPC
/// exporter routes to — one implementation, two transports); this class owns
/// only the transport-specific concerns: credential checks before dispatch,
/// family validation, bounded event forwarding, and typed failures.
///
/// Thrown errors: ``AppDaemonFailure`` values are converted to
/// `GoogleRPCStatus` (rich status with packed versioned details) right here
/// (``wire``); anything else surfaces as an INTERNAL status, never as a
/// credential or contract lie.
public final class AppDaemonServiceProvider: AppDaemonAppDaemon.ServiceProtocol, Sendable {

    /// Capability names this daemon serves. Stable dotted strings; clients
    /// check membership, not order.
    public static let capabilities = ["admission.v1", "registry.v1", "events.v1"]

    /// The hub-streamed event families this contract serves. STORE is served
    /// separately (the replaying producer path), QUEUE and CHAT ride the hub
    /// alongside REGISTRY; every other value stays reserved and unserved.
    static let hubServedFamilies: Set<AppDaemonEventFamily> = [.registry, .queue, .chat]

    /// Which hub family one streamed frame belongs to. A frame with no
    /// oneof payload cannot be routed; the caller drops it (a producer bug
    /// must not kill the stream with an INTERNAL error).
    static func hubFamily(of event: AppDaemonDaemonEvent) -> AppDaemonEventFamily? {
        guard let payload = event.event else { return nil }
        switch payload {
        case .registry: return .registry
        case .queue: return .queue
        case .chat: return .chat
        case .store: return nil
        }
    }

    /// The contract version this daemon serves (the proto package version).
    public static let contractVersion: UInt32 = 1

    /// Shared application operations behind the transport boundary. Kept
    /// protocol-shaped so fixtures can drive every reply (the shipping wiring
    /// routes to the same operations the XPC exporter calls).
    public typealias StoreEventWriter = @Sendable (AppDaemonDaemonEvent) async throws -> Void
    public typealias StoreEventProducer = @Sendable (AppDaemonSubscribeEventsRequest, StoreEventWriter) async throws -> Void

    public struct Handlers: Sendable {
        public var storeEvents: StoreEventProducer? = nil
        /// The wiki registry, MRU-ordered — the authoritative read.
        public var listWikis: @Sendable () async throws -> AppDaemonListWikisReply
        /// Create a wiki; returns the assigned descriptor.
        public var createWiki: @Sendable (String) async throws -> AppDaemonCreateWikiReply
        /// Delete a wiki by identity.
        public var deleteWiki: @Sendable (AppDaemonWikiId) async throws -> AppDaemonDeleteWikiReply
        /// Rename a wiki (display name only).
        public var renameWiki: @Sendable (AppDaemonWikiId, String) async throws -> AppDaemonRenameWikiReply
        /// Resolve a selector (ID or display name); returns descriptor or throws CODE_WIKI_NOT_FOUND.
        public var resolveWiki: @Sendable (AppDaemonResolveWikiRequest.OneOf_Selector) async throws -> AppDaemonResolveWikiReply
        /// Prepare (open) a wiki's store; throws CODE_WIKI_NOT_FOUND when unknown.
        public var openStore: @Sendable (AppDaemonWikiId) async throws -> AppDaemonOpenStoreReply
        /// Close a wiki's store. Idempotent.
        public var closeStore: @Sendable (AppDaemonWikiId) async throws -> AppDaemonCloseStoreReply
        /// The whole-database change token; token is absent when unavailable.
        public var getStoreChangeToken: @Sendable (AppDaemonWikiId) async throws -> AppDaemonGetStoreChangeTokenReply

        public var getPage: @Sendable (DaemonSessionStore.SessionContext, AppDaemonGetPageRequest) async throws -> AppDaemonGetPageReply
        public var listPages: @Sendable (DaemonSessionStore.SessionContext, AppDaemonListPagesRequest) async throws -> AppDaemonListPagesReply
        public var upsertPage: @Sendable (DaemonSessionStore.SessionContext, AppDaemonUpsertPageRequest) async throws -> AppDaemonUpsertPageReply

        public var search: @Sendable (DaemonSessionStore.SessionContext, AppDaemonSearchRequest) async throws -> AppDaemonSearchReply
        public var getQueueOwnershipStatus: @Sendable (DaemonSessionStore.SessionContext, AppDaemonGetQueueOwnershipStatusRequest) async throws -> AppDaemonGetQueueOwnershipStatusReply
        public var relinquishQueue: @Sendable (DaemonSessionStore.SessionContext, AppDaemonRelinquishQueueRequest) async throws -> AppDaemonRelinquishQueueReply
        public var hasActiveWork: @Sendable (DaemonSessionStore.SessionContext, AppDaemonHasActiveWorkRequest) async throws -> AppDaemonHasActiveWorkReply
        public var cancelItem: @Sendable (DaemonSessionStore.SessionContext, AppDaemonCancelItemRequest) async throws -> AppDaemonCancelItemReply
        public var retryItem: @Sendable (DaemonSessionStore.SessionContext, AppDaemonRetryItemRequest) async throws -> AppDaemonRetryItemReply
        public var pauseQueue: @Sendable (DaemonSessionStore.SessionContext, AppDaemonPauseQueueRequest) async throws -> AppDaemonPauseQueueReply
        public var resumeQueue: @Sendable (DaemonSessionStore.SessionContext, AppDaemonResumeQueueRequest) async throws -> AppDaemonResumeQueueReply
        public var reorderItem: @Sendable (DaemonSessionStore.SessionContext, AppDaemonReorderItemRequest) async throws -> AppDaemonReorderItemReply
        public var getQueueSnapshot: @Sendable (DaemonSessionStore.SessionContext, AppDaemonGetQueueSnapshotRequest) async throws -> AppDaemonGetQueueSnapshotReply
        public var enqueueItem: @Sendable (DaemonSessionStore.SessionContext, AppDaemonEnqueueItemRequest) async throws -> AppDaemonEnqueueItemReply
        public var cancelAllInFlight: @Sendable (DaemonSessionStore.SessionContext, AppDaemonCancelAllInFlightRequest) async throws -> AppDaemonCancelAllInFlightReply
        public var haltQueue: @Sendable (DaemonSessionStore.SessionContext, AppDaemonHaltQueueRequest) async throws -> AppDaemonHaltQueueReply
        public var submitChatTurn: @Sendable (DaemonSessionStore.SessionContext, AppDaemonSubmitChatTurnRequest) async throws -> AppDaemonSubmitChatTurnReply
        public var getChatSessionState: @Sendable (DaemonSessionStore.SessionContext, AppDaemonGetChatSessionStateRequest) async throws -> AppDaemonGetChatSessionStateReply
        public var getChatDiagnostics: @Sendable (DaemonSessionStore.SessionContext, AppDaemonGetChatDiagnosticsRequest) async throws -> AppDaemonGetChatDiagnosticsReply
        public var resetChatDiagnostics: @Sendable (DaemonSessionStore.SessionContext, AppDaemonResetChatDiagnosticsRequest) async throws -> AppDaemonResetChatDiagnosticsReply
        public var resolveChatPermission: @Sendable (DaemonSessionStore.SessionContext, AppDaemonResolveChatPermissionRequest) async throws -> AppDaemonResolveChatPermissionReply
        public var stopChat: @Sendable (DaemonSessionStore.SessionContext, AppDaemonStopChatRequest) async throws -> AppDaemonStopChatReply
        public var startChat: @Sendable (DaemonSessionStore.SessionContext, AppDaemonStartChatRequest) async throws -> AppDaemonStartChatReply
        public var continueChat: @Sendable (DaemonSessionStore.SessionContext, AppDaemonContinueChatRequest) async throws -> AppDaemonContinueChatReply
        public var sendChatMessage: @Sendable (DaemonSessionStore.SessionContext, AppDaemonSendChatMessageRequest) async throws -> AppDaemonSendChatMessageReply
        public var setChatConfigOption: @Sendable (DaemonSessionStore.SessionContext, AppDaemonSetChatConfigOptionRequest) async throws -> AppDaemonSetChatConfigOptionReply
        public var loadQueueTranscript: @Sendable (DaemonSessionStore.SessionContext, AppDaemonLoadQueueTranscriptRequest) async throws -> AppDaemonLoadQueueTranscriptReply
        public var loadQueueActivitySnapshots: @Sendable (DaemonSessionStore.SessionContext, AppDaemonLoadQueueActivitySnapshotsRequest) async throws -> AppDaemonLoadQueueActivitySnapshotsReply
        public var loadQueueReport: @Sendable (DaemonSessionStore.SessionContext, AppDaemonLoadQueueReportRequest) async throws -> AppDaemonLoadQueueReportReply
        public var loadQueueReportSummaries: @Sendable (DaemonSessionStore.SessionContext, AppDaemonLoadQueueReportSummariesRequest) async throws -> AppDaemonLoadQueueReportSummariesReply
        public var autocomplete: @Sendable (DaemonSessionStore.SessionContext, AppDaemonAutocompleteRequest) async throws -> AppDaemonAutocompleteReply
        public var upgradeSearchIndex: @Sendable (DaemonSessionStore.SessionContext, AppDaemonUpgradeSearchIndexRequest) async throws -> AppDaemonUpgradeSearchIndexReply

        /// Dispatch a typed store Small-family operation through the executor seam.
        public var storeSmall: @Sendable (DaemonSessionStore.SessionContext, AppDaemonStoreSmallRequest) async throws -> AppDaemonStoreSmallReply
        /// Dispatch a typed store List-family operation through the executor seam.
        public var storeList: @Sendable (DaemonSessionStore.SessionContext, AppDaemonStoreListRequest) async throws -> AppDaemonStoreListReply
        /// Dispatch a typed store Blob-family operation through the executor seam.
        public var storeBlob: @Sendable (DaemonSessionStore.SessionContext, AppDaemonStoreBlobRequest) async throws -> AppDaemonStoreBlobReply
        /// Dispatch a typed stamped store mutation through the executor seam.
        public var storeMutation: @Sendable (DaemonSessionStore.SessionContext, AppDaemonStoreMutationRequest) async throws -> AppDaemonStoreMutationReply

        public var beginPayloadUpload: @Sendable (DaemonSessionStore.SessionContext, AppDaemonBeginPayloadUploadRequest) async throws -> AppDaemonBeginPayloadUploadReply
        public var appendPayloadChunk: @Sendable (DaemonSessionStore.SessionContext, AppDaemonAppendPayloadChunkRequest) async throws -> AppDaemonAppendPayloadChunkReply
        public var commitPayloadUpload: @Sendable (DaemonSessionStore.SessionContext, AppDaemonCommitPayloadUploadRequest) async throws -> AppDaemonCommitPayloadUploadReply
        public var readPayloadChunk: @Sendable (DaemonSessionStore.SessionContext, AppDaemonReadPayloadChunkRequest) async throws -> AppDaemonReadPayloadChunkReply
        public var resolveStoreOutcome: @Sendable (DaemonSessionStore.SessionContext, AppDaemonResolveStoreOutcomeRequest) async throws -> AppDaemonResolveStoreOutcomeReply
        public var getStoreSinkHandshake: @Sendable (DaemonSessionStore.SessionContext) async throws -> AppDaemonGetStoreSinkHandshakeReply
        public var getStoreSessionBootstrap: @Sendable (DaemonSessionStore.SessionContext, AppDaemonGetStoreSessionBootstrapRequest) async throws -> AppDaemonGetStoreSessionBootstrapReply

        public init(
            listWikis: @escaping @Sendable () async throws -> AppDaemonListWikisReply = {
                throw AppDaemonFailure(code: .unavailable, message: "listWikis not wired")
            },
            createWiki: @escaping @Sendable (String) async throws -> AppDaemonCreateWikiReply = { _ in
                throw AppDaemonFailure(code: .unavailable, message: "createWiki not wired")
            },
            deleteWiki: @escaping @Sendable (AppDaemonWikiId) async throws -> AppDaemonDeleteWikiReply = { _ in
                throw AppDaemonFailure(code: .unavailable, message: "deleteWiki not wired")
            },
            renameWiki: @escaping @Sendable (AppDaemonWikiId, String) async throws -> AppDaemonRenameWikiReply = { _, _ in
                throw AppDaemonFailure(code: .unavailable, message: "renameWiki not wired")
            },
            resolveWiki: @escaping @Sendable (AppDaemonResolveWikiRequest.OneOf_Selector) async throws -> AppDaemonResolveWikiReply = { _ in
                throw AppDaemonFailure(code: .unavailable, message: "resolveWiki not wired")
            },
            openStore: @escaping @Sendable (AppDaemonWikiId) async throws -> AppDaemonOpenStoreReply = { _ in
                throw AppDaemonFailure(code: .unavailable, message: "openStore not wired")
            },
            closeStore: @escaping @Sendable (AppDaemonWikiId) async throws -> AppDaemonCloseStoreReply = { _ in
                throw AppDaemonFailure(code: .unavailable, message: "closeStore not wired")
            },
            getStoreChangeToken: @escaping @Sendable (AppDaemonWikiId) async throws -> AppDaemonGetStoreChangeTokenReply = { _ in
                throw AppDaemonFailure(code: .unavailable, message: "getStoreChangeToken not wired")
            },
            getPage: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonGetPageRequest) async throws -> AppDaemonGetPageReply = { _, _ in
                throw AppDaemonFailure(code: .unavailable, message: "GetPage not wired")
            },
            listPages: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonListPagesRequest) async throws -> AppDaemonListPagesReply = { _, _ in
                throw AppDaemonFailure(code: .unavailable, message: "ListPages not wired")
            },
            upsertPage: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonUpsertPageRequest) async throws -> AppDaemonUpsertPageReply = { _, _ in
                throw AppDaemonFailure(code: .unavailable, message: "UpsertPage not wired")
            },
            search: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonSearchRequest) async throws -> AppDaemonSearchReply = { _, _ in
                throw AppDaemonFailure(code: .unavailable, message: "Search not wired")
            },
            getQueueOwnershipStatus: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonGetQueueOwnershipStatusRequest) async throws -> AppDaemonGetQueueOwnershipStatusReply = { _, _ in
                throw AppDaemonFailure(code: .unavailable, message: "GetQueueOwnershipStatus not wired")
            },
            relinquishQueue: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonRelinquishQueueRequest) async throws -> AppDaemonRelinquishQueueReply = { _, _ in
                throw AppDaemonFailure(code: .unavailable, message: "RelinquishQueue not wired")
            },
            hasActiveWork: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonHasActiveWorkRequest) async throws -> AppDaemonHasActiveWorkReply = { _, _ in
                throw AppDaemonFailure(code: .unavailable, message: "HasActiveWork not wired")
            },
            cancelItem: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonCancelItemRequest) async throws -> AppDaemonCancelItemReply = { _, _ in
                throw AppDaemonFailure(code: .unavailable, message: "CancelItem not wired")
            },
            retryItem: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonRetryItemRequest) async throws -> AppDaemonRetryItemReply = { _, _ in
                throw AppDaemonFailure(code: .unavailable, message: "RetryItem not wired")
            },
            pauseQueue: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonPauseQueueRequest) async throws -> AppDaemonPauseQueueReply = { _, _ in
                throw AppDaemonFailure(code: .unavailable, message: "PauseQueue not wired")
            },
            resumeQueue: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonResumeQueueRequest) async throws -> AppDaemonResumeQueueReply = { _, _ in
                throw AppDaemonFailure(code: .unavailable, message: "ResumeQueue not wired")
            },
            reorderItem: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonReorderItemRequest) async throws -> AppDaemonReorderItemReply = { _, _ in
                throw AppDaemonFailure(code: .unavailable, message: "ReorderItem not wired")
            },
            getQueueSnapshot: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonGetQueueSnapshotRequest) async throws -> AppDaemonGetQueueSnapshotReply = { _, _ in throw AppDaemonFailure(code: .unavailable, message: "GetQueueSnapshot not wired") },
            enqueueItem: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonEnqueueItemRequest) async throws -> AppDaemonEnqueueItemReply = { _, _ in throw AppDaemonFailure(code: .unavailable, message: "EnqueueItem not wired") },
            cancelAllInFlight: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonCancelAllInFlightRequest) async throws -> AppDaemonCancelAllInFlightReply = { _, _ in throw AppDaemonFailure(code: .unavailable, message: "CancelAllInFlight not wired") },
            haltQueue: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonHaltQueueRequest) async throws -> AppDaemonHaltQueueReply = { _, _ in throw AppDaemonFailure(code: .unavailable, message: "HaltQueue not wired") },
            submitChatTurn: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonSubmitChatTurnRequest) async throws -> AppDaemonSubmitChatTurnReply = { _, _ in throw AppDaemonFailure(code: .unavailable, message: "SubmitChatTurn not wired") },
            getChatSessionState: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonGetChatSessionStateRequest) async throws -> AppDaemonGetChatSessionStateReply = { _, _ in throw AppDaemonFailure(code: .unavailable, message: "GetChatSessionState not wired") },
            getChatDiagnostics: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonGetChatDiagnosticsRequest) async throws -> AppDaemonGetChatDiagnosticsReply = { _, _ in throw AppDaemonFailure(code: .unavailable, message: "GetChatDiagnostics not wired") },
            resetChatDiagnostics: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonResetChatDiagnosticsRequest) async throws -> AppDaemonResetChatDiagnosticsReply = { _, _ in throw AppDaemonFailure(code: .unavailable, message: "ResetChatDiagnostics not wired") },
            resolveChatPermission: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonResolveChatPermissionRequest) async throws -> AppDaemonResolveChatPermissionReply = { _, _ in throw AppDaemonFailure(code: .unavailable, message: "ResolveChatPermission not wired") },
            stopChat: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonStopChatRequest) async throws -> AppDaemonStopChatReply = { _, _ in throw AppDaemonFailure(code: .unavailable, message: "StopChat not wired") },
            startChat: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonStartChatRequest) async throws -> AppDaemonStartChatReply = { _, _ in throw AppDaemonFailure(code: .unavailable, message: "StartChat not wired") },
            continueChat: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonContinueChatRequest) async throws -> AppDaemonContinueChatReply = { _, _ in throw AppDaemonFailure(code: .unavailable, message: "ContinueChat not wired") },
            sendChatMessage: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonSendChatMessageRequest) async throws -> AppDaemonSendChatMessageReply = { _, _ in throw AppDaemonFailure(code: .unavailable, message: "SendChatMessage not wired") },
            setChatConfigOption: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonSetChatConfigOptionRequest) async throws -> AppDaemonSetChatConfigOptionReply = { _, _ in throw AppDaemonFailure(code: .unavailable, message: "SetChatConfigOption not wired") },
            loadQueueTranscript: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonLoadQueueTranscriptRequest) async throws -> AppDaemonLoadQueueTranscriptReply = { _, _ in throw AppDaemonFailure(code: .unavailable, message: "LoadQueueTranscript not wired") },
            loadQueueActivitySnapshots: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonLoadQueueActivitySnapshotsRequest) async throws -> AppDaemonLoadQueueActivitySnapshotsReply = { _, _ in throw AppDaemonFailure(code: .unavailable, message: "LoadQueueActivitySnapshots not wired") },
            loadQueueReport: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonLoadQueueReportRequest) async throws -> AppDaemonLoadQueueReportReply = { _, _ in throw AppDaemonFailure(code: .unavailable, message: "LoadQueueReport not wired") },
            loadQueueReportSummaries: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonLoadQueueReportSummariesRequest) async throws -> AppDaemonLoadQueueReportSummariesReply = { _, _ in throw AppDaemonFailure(code: .unavailable, message: "LoadQueueReportSummaries not wired") },
            autocomplete: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonAutocompleteRequest) async throws -> AppDaemonAutocompleteReply = { _, _ in
                throw AppDaemonFailure(code: .unavailable, message: "Autocomplete not wired")
            },
            upgradeSearchIndex: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonUpgradeSearchIndexRequest) async throws -> AppDaemonUpgradeSearchIndexReply = { _, _ in
                throw AppDaemonFailure(code: .unavailable, message: "UpgradeSearchIndex not wired")
            },
            storeSmall: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonStoreSmallRequest) async throws -> AppDaemonStoreSmallReply = { _, _ in
                throw AppDaemonFailure(code: .unavailable, message: "storeSmall not wired")
            },
            storeList: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonStoreListRequest) async throws -> AppDaemonStoreListReply = { _, _ in
                throw AppDaemonFailure(code: .unavailable, message: "storeList not wired")
            },
            storeBlob: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonStoreBlobRequest) async throws -> AppDaemonStoreBlobReply = { _, _ in
                throw AppDaemonFailure(code: .unavailable, message: "storeBlob not wired")
            },
            storeMutation: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonStoreMutationRequest) async throws -> AppDaemonStoreMutationReply = { _, _ in
                throw AppDaemonFailure(code: .unavailable, message: "storeMutation not wired")
            },
            beginPayloadUpload: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonBeginPayloadUploadRequest) async throws -> AppDaemonBeginPayloadUploadReply = { _, _ in
                throw AppDaemonFailure(code: .unavailable, message: "beginPayloadUpload not wired")
            },
            appendPayloadChunk: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonAppendPayloadChunkRequest) async throws -> AppDaemonAppendPayloadChunkReply = { _, _ in
                throw AppDaemonFailure(code: .unavailable, message: "appendPayloadChunk not wired")
            },
            commitPayloadUpload: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonCommitPayloadUploadRequest) async throws -> AppDaemonCommitPayloadUploadReply = { _, _ in
                throw AppDaemonFailure(code: .unavailable, message: "commitPayloadUpload not wired")
            },
            readPayloadChunk: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonReadPayloadChunkRequest) async throws -> AppDaemonReadPayloadChunkReply = { _, _ in
                throw AppDaemonFailure(code: .unavailable, message: "readPayloadChunk not wired")
            },
            resolveStoreOutcome: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonResolveStoreOutcomeRequest) async throws -> AppDaemonResolveStoreOutcomeReply = { _, _ in
                throw AppDaemonFailure(code: .unavailable, message: "resolveStoreOutcome not wired")
            },
            getStoreSinkHandshake: @escaping @Sendable (DaemonSessionStore.SessionContext) async throws -> AppDaemonGetStoreSinkHandshakeReply = { _ in
                throw AppDaemonFailure(code: .unavailable, message: "getStoreSinkHandshake not wired")
            },
            getStoreSessionBootstrap: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonGetStoreSessionBootstrapRequest) async throws -> AppDaemonGetStoreSessionBootstrapReply = { _, _ in
                throw AppDaemonFailure(code: .unavailable, message: "getStoreSessionBootstrap not wired")
            }
        ) {
            self.listWikis = listWikis
            self.createWiki = createWiki
            self.deleteWiki = deleteWiki
            self.renameWiki = renameWiki
            self.resolveWiki = resolveWiki
            self.openStore = openStore
            self.closeStore = closeStore
            self.getStoreChangeToken = getStoreChangeToken
            self.getPage = getPage
            self.listPages = listPages
            self.upsertPage = upsertPage
            self.search = search
            self.getQueueOwnershipStatus = getQueueOwnershipStatus
            self.relinquishQueue = relinquishQueue
            self.hasActiveWork = hasActiveWork
            self.cancelItem = cancelItem
            self.retryItem = retryItem
            self.pauseQueue = pauseQueue
            self.resumeQueue = resumeQueue
            self.reorderItem = reorderItem
            self.getQueueSnapshot = getQueueSnapshot
            self.enqueueItem = enqueueItem
            self.cancelAllInFlight = cancelAllInFlight
            self.haltQueue = haltQueue
            self.submitChatTurn = submitChatTurn
            self.getChatSessionState = getChatSessionState
            self.getChatDiagnostics = getChatDiagnostics
            self.resetChatDiagnostics = resetChatDiagnostics
            self.resolveChatPermission = resolveChatPermission
            self.stopChat = stopChat
            self.startChat = startChat
            self.continueChat = continueChat
            self.sendChatMessage = sendChatMessage
            self.setChatConfigOption = setChatConfigOption
            self.loadQueueTranscript = loadQueueTranscript
            self.loadQueueActivitySnapshots = loadQueueActivitySnapshots
            self.loadQueueReport = loadQueueReport
            self.loadQueueReportSummaries = loadQueueReportSummaries
            self.autocomplete = autocomplete
            self.upgradeSearchIndex = upgradeSearchIndex
            self.storeSmall = storeSmall
            self.storeList = storeList
            self.storeBlob = storeBlob
            self.storeMutation = storeMutation
            self.beginPayloadUpload = beginPayloadUpload
            self.appendPayloadChunk = appendPayloadChunk
            self.commitPayloadUpload = commitPayloadUpload
            self.readPayloadChunk = readPayloadChunk
            self.resolveStoreOutcome = resolveStoreOutcome
            self.getStoreSinkHandshake = getStoreSinkHandshake
            self.getStoreSessionBootstrap = getStoreSessionBootstrap
        }
    }

    private let store: DaemonSessionStore
    private let hub: DaemonRegistryEventHub
    /// The ONE shared authorization check (D10): every handler validates the
    /// bearer credential through it, built over this provider's own store.
    private let authorizer: SessionAuthorizer
    private let handlers: Handlers
    /// The capabilities reply's contract version. Production uses
    /// ``Self/contractVersion``; the interop fixtures override it to prove
    /// the client's incompatible-capabilities gate.
    private let servedContractVersion: UInt32
    /// The instance id served in replies. Production uses the store's fresh
    /// per-process id; fixtures fix it to the corpus value.
    private let servedInstanceID: String

    public init(
        store: DaemonSessionStore,
        hub: DaemonRegistryEventHub,
        handlers: Handlers,
        contractVersion: UInt32? = nil,
        daemonInstanceID: String? = nil
    ) {
        self.store = store
        self.hub = hub
        self.authorizer = SessionAuthorizer(store: store)
        self.handlers = handlers
        self.servedContractVersion = contractVersion ?? Self.contractVersion
        self.servedInstanceID = daemonInstanceID ?? store.daemonInstanceID
    }

    // MARK: - Admission

    public func admitSession(
        request: GRPCCore.ServerRequest<AppDaemonAdmitSessionRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonAdmitSessionReply> {
        try await wire {
            let bootstrap = try Self.bearerCredential(from: request.metadata)
            guard let sessionHex = store.exchange(bootstrapHex: bootstrap) else {
                throw AppDaemonFailure(
                    code: .unauthenticated,
                    message: "Missing, expired, or revoked admission credential")
            }
            let reply = AppDaemonAdmitSessionReply.with {
                $0.sessionCredential = Data(Self.credentialBytes(sessionHex))
                $0.daemonInstanceID = servedInstanceID
                $0.admittedAt = .init(date: Date())
            }
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    // MARK: - Capabilities

    public func getCapabilities(
        request: GRPCCore.ServerRequest<AppDaemonGetCapabilitiesRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonGetCapabilitiesReply> {
        try await wire {
            // Session check BEFORE the handshake answer: a missing/expired/
            // revoked credential never learns the daemon's shape.
            _ = try authenticate(request.metadata)
            let reply = AppDaemonGetCapabilitiesReply.with {
                $0.contractVersion = servedContractVersion
                $0.daemonInstanceID = servedInstanceID
                $0.capabilities = Self.capabilities
                $0.servedAt = .init(date: Date())
            }
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    // MARK: - Registry

    public func listWikis(
        request: GRPCCore.ServerRequest<AppDaemonListWikisRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonListWikisReply> {
        try await wire {
            _ = try authenticate(request.metadata)
            let reply = try await handlers.listWikis()
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    // MARK: - Events

    public func subscribeEvents(
        request: GRPCCore.ServerRequest<AppDaemonSubscribeEventsRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.StreamingServerResponse<AppDaemonDaemonEvent> {
        // Authenticate + validate families BEFORE the stream exists: a
        // missing credential or unserved family is a typed unary status, not
        // a stream that dies after one frame.
        let session = try await wire {
            let authenticated = try authenticate(request.metadata)
            if request.message.families == [.store], handlers.storeEvents != nil,
               !request.message.wikiID.value.isEmpty {
                return authenticated
            }
            // Split diagnostics: name the actual client mistake instead of
            // falling through to the family-served error for the likeliest
            // wrong-request shapes.
            if request.message.families.contains(.store) {
                if request.message.wikiID.value.isEmpty {
                    throw AppDaemonFailure(
                        code: .invalidRequest,
                        message: "A store subscription requires one wiki")
                }
                if handlers.storeEvents == nil {
                    throw AppDaemonFailure(
                        code: .unavailable,
                        message: "Store event streaming is not available on this server")
                }
            }
            guard !request.message.hasWikiID, !request.message.hasResumeCursor else {
                throw AppDaemonFailure(
                    code: .invalidRequest,
                    message: "Only store subscriptions carry a wiki or resume cursor; registry subscriptions take neither")
            }
            // Reject unsupported combinations so a client
            // never believes a family is flowing when it is not.
            for family in request.message.families {
                guard Self.hubServedFamilies.contains(family) else {
                    throw AppDaemonFailure(
                        code: .invalidRequest,
                        message: "Event family not served by this contract version: \(family.rawValue)")
                }
            }
            return authenticated
        }

        // Subscribe + register OUTSIDE the streaming producer: the handle
        // carries the hub's subscription id (revocation closes exactly
        // this subscriber), and registration refuses a revoked session so
        // the stream cannot outlive its session atomically. The RPC's
        // cancellation handle is captured for the handle so revocation can
        // interrupt a subscriber stalled in transport flow control.
        if request.message.families == [.store], let produce = handlers.storeEvents {
            let handle = SubscriptionHandle(close: {})
            handle.attachCancellation(context.cancellation)
            guard store.registerStream(sessionHex: session.credentialHex, handle) else {
                throw AppDaemonFailure(code: .unauthenticated, message: "Session revoked")
            }
            let message = request.message
            return GRPCCore.StreamingServerResponse(metadata: [:]) { writer in
                defer { self.store.unregisterStream(sessionHex: session.credentialHex, id: handle.id) }
                return try await self.wire {
                    try await produce(message) { try await writer.write($0) }
                    return GRPCCore.Metadata()
                }
            }
        }
        let subscription = hub.subscribe()
        let handle = SubscriptionHandle { [hub] in hub.close(subscriptionID: subscription.id) }
        handle.attachCancellation(context.cancellation)
        guard store.registerStream(sessionHex: session.credentialHex, handle) else {
            handle.finish()
            throw AppDaemonFailure(
                code: .unauthenticated,
                message: "Session was revoked before the subscription started")
        }

        // The subscriber sees ONLY its requested families: a queue-only
        // client never believes registry frames are flowing, and vice versa.
        let requested = Set(request.message.families)

        return GRPCCore.StreamingServerResponse(metadata: [:]) { writer in
            try await self.wire {
                defer {
                    self.store.unregisterStream(sessionHex: session.credentialHex, id: handle.id)
                }

                // The revocation/shutdown sentinel (nil) ends this loop with
                // a plain return. Loop completion WITHOUT the sentinel is
                // the hub's overflow path: the contract requires the typed
                // resync failure, never a silent end. The reason is read
                // from the hub by subscription id — it distinguishes
                // overflow from revocation even when the sentinel was
                // dropped by a full buffer.
                for await event in subscription.stream {
                    guard let event else {
                        return GRPCCore.Metadata()
                    }
                    guard let family = Self.hubFamily(of: event), requested.contains(family) else {
                        continue
                    }
                    try await writer.write(event)
                }
                if self.hub.terminalReason(subscriptionID: subscription.id) == .overflow {
                    throw AppDaemonFailure(
                        code: .resyncRequired,
                        message: "Subscription buffer overflow; resync from authoritative state")
                }
                // Revoked or shutdown: plain end, the client resyncs from
                // authoritative state.
                return GRPCCore.Metadata()
            }
        }
    }

    // MARK: - Auth plumbing

    /// Boundary error conversion: AppDaemonFailure becomes the rich status
    /// (typed details in `grpc-status-details-bin`); anything else rethrows
    /// unchanged so the framework's honest INTERNAL mapping applies.
    private func wire<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let failure as AppDaemonFailure {
            throw failure.googleRPCStatus(instanceID: servedInstanceID)
        }
    }

    // MARK: - Auth plumbing

    /// Step-2 schema-only stubs. The schemas and generated bindings exist,
    /// but the runtime handlers land in the family migration (step 3).
    /// Each stub fails typed (UNAVAILABLE) so a premature caller gets a
    /// clean signal rather than an INTERNAL error.
    private func step2Stub(_ method: String) -> Error {
        AppDaemonFailure(
            code: .unavailable,
            message: "\(method) is schema-defined but not yet implemented (step-3 migration)")
    }

    public func createWiki(
        request: GRPCCore.ServerRequest<AppDaemonCreateWikiRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonCreateWikiReply> {
        try await wire {
            _ = try authenticate(request.metadata)
            let reply = try await handlers.createWiki(request.message.name)
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func deleteWiki(
        request: GRPCCore.ServerRequest<AppDaemonDeleteWikiRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonDeleteWikiReply> {
        try await wire {
            _ = try authenticate(request.metadata)
            let reply = try await handlers.deleteWiki(request.message.id)
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func renameWiki(
        request: GRPCCore.ServerRequest<AppDaemonRenameWikiRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonRenameWikiReply> {
        try await wire {
            _ = try authenticate(request.metadata)
            let reply = try await handlers.renameWiki(request.message.id, request.message.displayName)
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func resolveWiki(
        request: GRPCCore.ServerRequest<AppDaemonResolveWikiRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonResolveWikiReply> {
        try await wire {
            _ = try authenticate(request.metadata)
            guard let selector = request.message.selector else {
                throw AppDaemonFailure(code: .invalidRequest, message: "resolveWiki requires a selector")
            }
            let reply = try await handlers.resolveWiki(selector)
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func openStore(
        request: GRPCCore.ServerRequest<AppDaemonOpenStoreRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonOpenStoreReply> {
        try await wire {
            _ = try authenticate(request.metadata)
            let reply = try await handlers.openStore(request.message.wikiID)
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func closeStore(
        request: GRPCCore.ServerRequest<AppDaemonCloseStoreRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonCloseStoreReply> {
        try await wire {
            _ = try authenticate(request.metadata)
            let reply = try await handlers.closeStore(request.message.wikiID)
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func getStoreChangeToken(
        request: GRPCCore.ServerRequest<AppDaemonGetStoreChangeTokenRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonGetStoreChangeTokenReply> {
        try await wire {
            _ = try authenticate(request.metadata)
            let reply = try await handlers.getStoreChangeToken(request.message.wikiID)
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func getPage(
        request: GRPCCore.ServerRequest<AppDaemonGetPageRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonGetPageReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            let reply = try await handlers.getPage(session, request.message)
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func listPages(
        request: GRPCCore.ServerRequest<AppDaemonListPagesRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonListPagesReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            let reply = try await handlers.listPages(session, request.message)
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func upsertPage(
        request: GRPCCore.ServerRequest<AppDaemonUpsertPageRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonUpsertPageReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            let reply = try await handlers.upsertPage(session, request.message)
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func storeSmall(
        request: GRPCCore.ServerRequest<AppDaemonStoreSmallRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonStoreSmallReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            let reply = try await handlers.storeSmall(session, request.message)
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func storeList(
        request: GRPCCore.ServerRequest<AppDaemonStoreListRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonStoreListReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            let reply = try await handlers.storeList(session, request.message)
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func storeBlob(
        request: GRPCCore.ServerRequest<AppDaemonStoreBlobRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonStoreBlobReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            let reply = try await handlers.storeBlob(session, request.message)
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func storeMutation(
        request: GRPCCore.ServerRequest<AppDaemonStoreMutationRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonStoreMutationReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            let reply = try await handlers.storeMutation(session, request.message)
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func beginPayloadUpload(
        request: GRPCCore.ServerRequest<AppDaemonBeginPayloadUploadRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonBeginPayloadUploadReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            let reply = try await handlers.beginPayloadUpload(session, request.message)
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func appendPayloadChunk(
        request: GRPCCore.ServerRequest<AppDaemonAppendPayloadChunkRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonAppendPayloadChunkReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            let reply = try await handlers.appendPayloadChunk(session, request.message)
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func commitPayloadUpload(
        request: GRPCCore.ServerRequest<AppDaemonCommitPayloadUploadRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonCommitPayloadUploadReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            let reply = try await handlers.commitPayloadUpload(session, request.message)
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func readPayloadChunk(
        request: GRPCCore.ServerRequest<AppDaemonReadPayloadChunkRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonReadPayloadChunkReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            let reply = try await handlers.readPayloadChunk(session, request.message)
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func resolveStoreOutcome(
        request: GRPCCore.ServerRequest<AppDaemonResolveStoreOutcomeRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonResolveStoreOutcomeReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            let reply = try await handlers.resolveStoreOutcome(session, request.message)
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func getStoreSinkHandshake(
        request: GRPCCore.ServerRequest<AppDaemonGetStoreSinkHandshakeRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonGetStoreSinkHandshakeReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return GRPCCore.ServerResponse(message: try await handlers.getStoreSinkHandshake(session))
        }
    }

    public func getStoreSessionBootstrap(
        request: GRPCCore.ServerRequest<AppDaemonGetStoreSessionBootstrapRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonGetStoreSessionBootstrapReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            let reply = try await handlers.getStoreSessionBootstrap(session, request.message)
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func search(
        request: GRPCCore.ServerRequest<AppDaemonSearchRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonSearchReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            let reply = try await handlers.search(session, request.message)
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func autocomplete(
        request: GRPCCore.ServerRequest<AppDaemonAutocompleteRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonAutocompleteReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            let reply = try await handlers.autocomplete(session, request.message)
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func upgradeSearchIndex(
        request: GRPCCore.ServerRequest<AppDaemonUpgradeSearchIndexRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonUpgradeSearchIndexReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            let reply = try await handlers.upgradeSearchIndex(session, request.message)
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func getQueueSnapshot(
        request: GRPCCore.ServerRequest<AppDaemonGetQueueSnapshotRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonGetQueueSnapshotReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return .init(message: try await handlers.getQueueSnapshot(session, request.message))
        }
    }

    public func enqueueItem(
        request: GRPCCore.ServerRequest<AppDaemonEnqueueItemRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonEnqueueItemReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return .init(message: try await handlers.enqueueItem(session, request.message))
        }
    }

    public func cancelItem(
        request: GRPCCore.ServerRequest<AppDaemonCancelItemRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonCancelItemReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return GRPCCore.ServerResponse(message: try await handlers.cancelItem(session, request.message))
        }
    }

    public func cancelAllInFlight(
        request: GRPCCore.ServerRequest<AppDaemonCancelAllInFlightRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonCancelAllInFlightReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return .init(message: try await handlers.cancelAllInFlight(session, request.message))
        }
    }

    public func retryItem(
        request: GRPCCore.ServerRequest<AppDaemonRetryItemRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonRetryItemReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return GRPCCore.ServerResponse(message: try await handlers.retryItem(session, request.message))
        }
    }

    public func pauseQueue(
        request: GRPCCore.ServerRequest<AppDaemonPauseQueueRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonPauseQueueReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return GRPCCore.ServerResponse(message: try await handlers.pauseQueue(session, request.message))
        }
    }

    public func resumeQueue(
        request: GRPCCore.ServerRequest<AppDaemonResumeQueueRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonResumeQueueReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return GRPCCore.ServerResponse(message: try await handlers.resumeQueue(session, request.message))
        }
    }

    public func haltQueue(
        request: GRPCCore.ServerRequest<AppDaemonHaltQueueRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonHaltQueueReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return .init(message: try await handlers.haltQueue(session, request.message))
        }
    }

    public func reorderItem(
        request: GRPCCore.ServerRequest<AppDaemonReorderItemRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonReorderItemReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return GRPCCore.ServerResponse(message: try await handlers.reorderItem(session, request.message))
        }
    }

    public func hasActiveWork(
        request: GRPCCore.ServerRequest<AppDaemonHasActiveWorkRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonHasActiveWorkReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return GRPCCore.ServerResponse(message: try await handlers.hasActiveWork(session, request.message))
        }
    }

    public func loadQueueTranscript(
        request: GRPCCore.ServerRequest<AppDaemonLoadQueueTranscriptRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonLoadQueueTranscriptReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return .init(message: try await handlers.loadQueueTranscript(session, request.message))
        }
    }

    public func loadQueueActivitySnapshots(
        request: GRPCCore.ServerRequest<AppDaemonLoadQueueActivitySnapshotsRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonLoadQueueActivitySnapshotsReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return .init(message: try await handlers.loadQueueActivitySnapshots(session, request.message))
        }
    }

    public func loadQueueReport(
        request: GRPCCore.ServerRequest<AppDaemonLoadQueueReportRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonLoadQueueReportReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return .init(message: try await handlers.loadQueueReport(session, request.message))
        }
    }

    public func loadQueueReportSummaries(
        request: GRPCCore.ServerRequest<AppDaemonLoadQueueReportSummariesRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonLoadQueueReportSummariesReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return .init(message: try await handlers.loadQueueReportSummaries(session, request.message))
        }
    }

    public func getQueueOwnershipStatus(
        request: GRPCCore.ServerRequest<AppDaemonGetQueueOwnershipStatusRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonGetQueueOwnershipStatusReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return GRPCCore.ServerResponse(message: try await handlers.getQueueOwnershipStatus(session, request.message))
        }
    }

    public func relinquishQueue(
        request: GRPCCore.ServerRequest<AppDaemonRelinquishQueueRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonRelinquishQueueReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return GRPCCore.ServerResponse(message: try await handlers.relinquishQueue(session, request.message))
        }
    }

    public func startChat(
        request: GRPCCore.ServerRequest<AppDaemonStartChatRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonStartChatReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return .init(message: try await handlers.startChat(session, request.message))
        }
    }

    public func submitChatTurn(
        request: GRPCCore.ServerRequest<AppDaemonSubmitChatTurnRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonSubmitChatTurnReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return .init(message: try await handlers.submitChatTurn(session, request.message))
        }
    }

    public func continueChat(
        request: GRPCCore.ServerRequest<AppDaemonContinueChatRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonContinueChatReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return .init(message: try await handlers.continueChat(session, request.message))
        }
    }

    public func sendChatMessage(
        request: GRPCCore.ServerRequest<AppDaemonSendChatMessageRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonSendChatMessageReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return .init(message: try await handlers.sendChatMessage(session, request.message))
        }
    }

    public func stopChat(
        request: GRPCCore.ServerRequest<AppDaemonStopChatRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonStopChatReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return .init(message: try await handlers.stopChat(session, request.message))
        }
    }

    public func getChatSessionState(
        request: GRPCCore.ServerRequest<AppDaemonGetChatSessionStateRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonGetChatSessionStateReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return .init(message: try await handlers.getChatSessionState(session, request.message))
        }
    }

    public func getChatDiagnostics(
        request: GRPCCore.ServerRequest<AppDaemonGetChatDiagnosticsRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonGetChatDiagnosticsReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return .init(message: try await handlers.getChatDiagnostics(session, request.message))
        }
    }

    public func resetChatDiagnostics(
        request: GRPCCore.ServerRequest<AppDaemonResetChatDiagnosticsRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonResetChatDiagnosticsReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return .init(message: try await handlers.resetChatDiagnostics(session, request.message))
        }
    }

    public func resolveChatPermission(
        request: GRPCCore.ServerRequest<AppDaemonResolveChatPermissionRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonResolveChatPermissionReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return .init(message: try await handlers.resolveChatPermission(session, request.message))
        }
    }

    public func setChatConfigOption(
        request: GRPCCore.ServerRequest<AppDaemonSetChatConfigOptionRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<AppDaemonSetChatConfigOptionReply> {
        try await wire {
            let session = try authenticate(request.metadata)
            return .init(message: try await handlers.setChatConfigOption(session, request.message))
        }
    }

    /// Validate the bearer credential BEFORE any workload dispatch. Throws
    /// typed UNAUTHENTICATED for missing/unknown/revoked/prior-instance
    /// credentials. The validation goes through the ONE shared authorizer
    /// (D10) — the same check WikiApiServiceProvider runs.
    private func authenticate(
        _ metadata: GRPCCore.Metadata
    ) throws -> DaemonSessionStore.SessionContext {
        let bearer = try Self.bearerCredential(from: metadata)
        guard let session = authorizer.sessionContext(bearerHex: bearer) else {
            throw AppDaemonFailure(
                code: .unauthenticated,
                message: "Missing, expired, or revoked session credential")
        }
        return session
    }

    private static func bearerCredential(from metadata: GRPCCore.Metadata) throws -> String {
        for value in metadata[stringValues: "authorization"] {
            let string = value.trimmingCharacters(in: .whitespaces)
            if string.lowercased().hasPrefix("bearer ") {
                return String(string.dropFirst("bearer ".count))
                    .trimmingCharacters(in: .whitespaces)
            }
        }
        throw AppDaemonFailure(code: .unauthenticated, message: "authorization metadata missing")
    }

    /// Hex-string credential → the 32 bytes the reply message carries.
    static func credentialBytes(_ hex: String) -> [UInt8] {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex,
              let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex) {
            if let byte = UInt8(hex[index ..< next], radix: 16) {
                bytes.append(byte)
            }
            index = next
        }
        return bytes
    }

    /// A registered live subscription. Session revocation calls
    /// ``finish()`` (idempotent): the hub ends the stream with the REVOKED
    /// reason AND the RPC's cancellation handle is cancelled — out-of-band
    /// interruption for a subscriber stalled in transport flow control.
    // The `terminated` flag is covered by `lock`; hub + ids are immutable
    // after init.
    // swiftlint:disable:next unchecked_sendable
    private final class SubscriptionHandle: DaemonSessionStore.SessionStreamHandle, @unchecked Sendable {
        let id = UUID()
        private let close: @Sendable () -> Void
        private let lock = NSLock()
        private var terminated = false
        private var cancellation: GRPCCore.ServerContext.RPCCancellationHandle?

        init(close: @escaping @Sendable () -> Void) {
            self.close = close
        }

        /// Attach the RPC's cancellation handle (called once, right after
        /// construction, before registration).
        func attachCancellation(_ handle: GRPCCore.ServerContext.RPCCancellationHandle) {
            lock.lock()
            cancellation = handle
            lock.unlock()
        }

        func finish() {
            var cancellation: GRPCCore.ServerContext.RPCCancellationHandle?
            lock.lock()
            guard !terminated else {
                lock.unlock()
                return
            }
            terminated = true
            cancellation = self.cancellation
            lock.unlock()
            close()
            // Out-of-band interrupt AFTER the hub state is recorded: a
            // writer suspended in transport flow control unwinds through
            // the cancelled task instead of waiting for the queue.
            cancellation?.cancel()
        }
    }
}
#endif
