#if os(macOS)
import Foundation
import GRPCCore
import GRPCProtobuf
import SwiftProtobuf
import WikiDaemonGRPCContract
import WikiAPIContract
import WikiAPIGRPC

/// The `wiki.api.v1` read service as ONE component that does not know which
/// process runs it (D3, plans/single-application-api.md Phase 2). The daemon
/// mounts it on the Unix socket; the application server (Phase 4) mounts the
/// same class behind the authenticated proxy with a different principal
/// source.
///
/// Process-specific knowledge is injected through the initializer: the
/// session authorizer (the ONE shared check of D10), the principal supplier,
/// and the read seams in ``Reads``. The class holds no daemon lifecycle
/// object, no XPC connection, and no session store — the seams speak in the
/// same reply shapes the app–daemon read handlers return, and this class owns
/// the transport-specific work: authenticate before any dispatch (D10),
/// map to `wiki.api.v1` replies, type every failure with exactly one
/// `WikiAPIErrorDetail` (D6 — never the app–daemon `ErrorDetails`), and
/// enforce the declared message bound.
///
/// This slice serves the six reads (`GetCapabilities`, `ListWikis`,
/// `GetSource`, `GetPage`, `ListPages`, `ReadContent`); the thirteen upload
/// and job operations fail with typed UNIMPLEMENTED.
public final class WikiApiServiceProvider: WikiAPIWikiApi.ServiceProtocol, Sendable {

    /// The wiki.api package version this provider serves (1 for
    /// wiki.api.v1).
    public static let contractVersion: UInt32 = 1

    /// The declared transport bound for one encoded message (same bound the
    /// listener's transport enforces).
    public static let maxMessageBytes: UInt64 = UInt64(DaemonGRPCListener.maxMessageBytes)

    /// The largest `ReadContent` limit this server accepts. Sized so a
    /// full-limit reply stays under the 4 MiB message bound with room for
    /// framing; a larger limit is REASON_TOO_LARGE (RESOURCE_EXHAUSTED).
    public static let maxReadBytes: UInt32 = 2 * 1024 * 1024

    /// Paging bounds this server advertises. The registry and page listings
    /// are small, so replies carry the whole listing in one page; the bounds
    /// exist so clients can size requests.
    public static let defaultPageSize: UInt32 = 100
    public static let maxPageSize: UInt32 = 1000

    /// The capability names this provider serves, as stable dotted names.
    public static let features: [String] = []

    // MARK: - Seams

    /// The caller as the transport boundary resolved it. On the socket the
    /// login is the local account that runs the daemon and the display name
    /// is absent (D9); the application server supplies its own resolution.
    public struct Principal: Sendable {
        public let login: String
        public let displayName: String?

        public init(login: String, displayName: String? = nil) {
            self.login = login
            self.displayName = displayName
        }
    }

    /// Which stored text a `ReadContent` reference names. Versioned forms
    /// carry an exact version id; a nil version id names the current head.
    /// The wiki-index and merge-conflict references are not representable:
    /// this build serves neither, and their RPCs fail UNIMPLEMENTED before
    /// any dispatch.
    public enum ContentTarget: Sendable, Equatable {
        /// A page version's Markdown body (the page's stored text).
        case pageBody(pageID: String, versionID: String?)
        /// A source's stored original bytes.
        case sourceContent(sourceID: String, versionID: String?)
        /// A source's converted Markdown.
        case sourceMarkdown(sourceID: String, versionID: String?)
    }

    /// Full stored bytes for one content target. The seam returns the whole
    /// text and `totalSize`; this provider validates the request's offset
    /// and limit against `totalSize` and slices — the same materialize-then-
    /// slice shape the app–daemon page reads already use for bodies.
    public struct ContentBytes: Sendable {
        public let data: Data
        public let totalSize: UInt64

        public init(data: Data, totalSize: UInt64) {
            self.data = data
            self.totalSize = totalSize
        }
    }

    /// One source record for `GetSource`. Version ids stay nil when the
    /// mount cannot resolve them; `GetSource` then leaves the version
    /// wrappers unset, so no client can ever hold a reference this server
    /// cannot resolve.
    public struct SourceRecord: Sendable {
        public let displayName: String
        public let mediaType: String?
        public let byteSize: UInt64
        public let contentVersionID: String?
        public let markdownVersionID: String?
        public let createdAt: Date?

        public init(
            displayName: String,
            mediaType: String? = nil,
            byteSize: UInt64,
            contentVersionID: String? = nil,
            markdownVersionID: String? = nil,
            createdAt: Date? = nil
        ) {
            self.displayName = displayName
            self.mediaType = mediaType
            self.byteSize = byteSize
            self.contentVersionID = contentVersionID
            self.markdownVersionID = markdownVersionID
            self.createdAt = createdAt
        }
    }

    /// The process-specific reads, in the same reply shapes the app–daemon
    /// read handlers return. Every closure receives the authenticated
    /// session context first — the seam style of `AppDaemonServiceProvider`
    /// — so a mount can scope connection-local state; a read that ignores
    /// the context simply discards it. Not-found is expressed as data (an
    /// absent page / nil record), never as a thrown app–daemon failure;
    /// thrown failures are translated (see ``WikiApiFailure``).
    public struct Reads: Sendable {
        /// The wiki registry, MRU-ordered — the app–daemon ListWikis reply.
        public var listWikis: @Sendable (DaemonSessionStore.SessionContext) async throws
            -> AppDaemonListWikisReply
        /// One page with its full body. An absent `page` marks not-found.
        public var getPage: @Sendable (DaemonSessionStore.SessionContext, AppDaemonGetPageRequest) async throws
            -> AppDaemonGetPageReply
        /// One page listing: summary rows plus the continuation token.
        public var listPages: @Sendable (DaemonSessionStore.SessionContext, AppDaemonListPagesRequest) async throws
            -> AppDaemonListPagesReply
        /// One source record, or nil when the source does not exist.
        public var getSource: @Sendable (DaemonSessionStore.SessionContext, String, String) async throws
            -> SourceRecord?
        /// Full stored bytes for one reference, or nil when the wiki, page,
        /// source, or named version does not exist. The `String` is the
        /// request's wiki id.
        public var readContent: @Sendable (DaemonSessionStore.SessionContext, String, ContentTarget) async throws
            -> ContentBytes?

        public init(
            listWikis: @escaping @Sendable (DaemonSessionStore.SessionContext) async throws
                -> AppDaemonListWikisReply = { _ in
                    throw WikiApiFailure(code: .unavailable, reason: .unavailable,
                                         message: "listWikis is not wired", retryable: true)
                },
            getPage: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonGetPageRequest) async throws
                -> AppDaemonGetPageReply = { _, _ in
                    throw WikiApiFailure(code: .unavailable, reason: .unavailable,
                                         message: "getPage is not wired", retryable: true)
                },
            listPages: @escaping @Sendable (DaemonSessionStore.SessionContext, AppDaemonListPagesRequest) async throws
                -> AppDaemonListPagesReply = { _, _ in
                    throw WikiApiFailure(code: .unavailable, reason: .unavailable,
                                         message: "listPages is not wired", retryable: true)
                },
            getSource: @escaping @Sendable (DaemonSessionStore.SessionContext, String, String) async throws
                -> SourceRecord? = { _, _, _ in
                    throw WikiApiFailure(code: .unavailable, reason: .unavailable,
                                         message: "getSource is not wired", retryable: true)
                },
            readContent: @escaping @Sendable (DaemonSessionStore.SessionContext, String, ContentTarget) async throws
                -> ContentBytes? = { _, _, _ in
                    throw WikiApiFailure(code: .unavailable, reason: .unavailable,
                                         message: "readContent is not wired", retryable: true)
                }
        ) {
            self.listWikis = listWikis
            self.getPage = getPage
            self.listPages = listPages
            self.getSource = getSource
            self.readContent = readContent
        }
    }

    // MARK: - State

    /// The ONE shared authorization check (D10).
    private let authorizer: SessionAuthorizer
    /// The principal supplier (D9 on the socket: `NSUserName()`, no display
    /// name).
    private let principal: @Sendable () -> Principal
    private let reads: Reads
    /// The instance id carried by typed failures when the mount has one
    /// (the socket serves the session store's per-process id); optional so
    /// the application server can omit it.
    private let serverInstanceID: String?

    public init(
        authorizer: SessionAuthorizer,
        principal: @escaping @Sendable () -> Principal,
        reads: Reads,
        serverInstanceID: String? = nil
    ) {
        self.authorizer = authorizer
        self.principal = principal
        self.reads = reads
        self.serverInstanceID = serverInstanceID
    }

    // MARK: - Plumbing

    /// Authenticate BEFORE any workload dispatch, run the body, and convert
    /// every failure to the contract's status with exactly one
    /// `WikiAPIErrorDetail` (D6: the wiki.api.v1 detail type — a seam's
    /// app–daemon failure is translated here, never leaked).
    private func wire<T>(
        _ metadata: GRPCCore.Metadata,
        _ body: (DaemonSessionStore.SessionContext) async throws -> T
    ) async throws -> T {
        guard let session = authorizer.sessionContext(from: metadata) else {
            throw WikiApiFailure(
                code: .unauthenticated, reason: .unauthenticated,
                message: "Missing, expired, or revoked session credential")
                .googleRPCStatus(serverInstanceID: serverInstanceID)
        }
        do {
            return try await body(session)
        } catch let failure as WikiApiFailure {
            throw failure.googleRPCStatus(serverInstanceID: serverInstanceID)
        } catch let failure as AppDaemonFailure {
            throw WikiApiFailure(failure).googleRPCStatus(serverInstanceID: serverInstanceID)
        } catch {
            // Unknown seam failure: honest INTERNAL, never a guessed family.
            throw WikiApiFailure(
                code: .internalError, reason: .unavailable,
                message: "The read failed: \(String(describing: type(of: error)))")
                .googleRPCStatus(serverInstanceID: serverInstanceID)
        }
    }

    /// The 13 operations served in a later phase (uploads, the job ledger,
    /// `FindSubmission`, `WatchJobs`, conflict resolution). Each fails typed
    /// UNIMPLEMENTED carrying REASON_NOT_IMPLEMENTED — polling `ListJobs`
    /// still works for every client per the contract.
    private static func unimplemented(_ operation: String) -> WikiApiFailure {
        WikiApiFailure(
            code: .unimplemented, reason: .notImplemented,
            message: "\(operation) is not served by this server yet")
    }

    // MARK: - GetCapabilities

    public func getCapabilities(
        request: GRPCCore.ServerRequest<WikiAPIGetCapabilitiesRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIGetCapabilitiesReply> {
        try await wire(request.metadata) { _ in
            let principal = self.principal()
            let reply = WikiAPIGetCapabilitiesReply.with {
                $0.contractVersion = Self.contractVersion
                $0.principal = .with {
                    $0.login = principal.login
                    if let displayName = principal.displayName {
                        $0.displayName = displayName
                    }
                }
                // No intents are accepted yet: job operations arrive in a
                // later phase, so the advertised intent set is empty.
                $0.supportedIntents = []
                $0.maxMessageBytes = Self.maxMessageBytes
                // Upload bounds stay zero while uploads are not served.
                $0.maxInlineBytes = 0
                $0.maxUploadBytes = 0
                $0.maxChunkBytes = 0
                $0.maxReadBytes = Self.maxReadBytes
                $0.defaultPageSize = Self.defaultPageSize
                $0.maxPageSize = Self.maxPageSize
                $0.features = Self.features
                $0.servedAt = .init(date: Date())
            }
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    // MARK: - ListWikis

    public func listWikis(
        request: GRPCCore.ServerRequest<WikiAPIListWikisRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIListWikisReply> {
        try await wire(request.metadata) { session in
            let reply = try await reads.listWikis(session)
            let mapped = WikiAPIListWikisReply.with {
                $0.wikis = reply.wikis.map { descriptor in
                    .with {
                        $0.wikiID = .with { $0.value = descriptor.id.value }
                        $0.displayName = descriptor.displayName
                    }
                }
                // The whole listing fits one page here, so the reply is the
                // last page: no continuation cursor.
            }
            return GRPCCore.ServerResponse(message: mapped)
        }
    }

    // MARK: - GetSource

    public func getSource(
        request: GRPCCore.ServerRequest<WikiAPIGetSourceRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIGetSourceReply> {
        try await wire(request.metadata) { session in
            let message = request.message
            guard !message.wikiID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("GetSource requires a wiki id")
            }
            guard !message.sourceID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("GetSource requires a source id")
            }
            guard let record = try await reads.getSource(
                session, message.wikiID.value, message.sourceID.value)
            else {
                throw WikiApiFailure.notFound(
                    reason: .sourceNotFound,
                    message: "No source \(message.sourceID.value) in wiki \(message.wikiID.value)")
            }
            let reply = WikiAPIGetSourceReply.with {
                $0.source = .with {
                    $0.sourceID = .with { $0.value = message.sourceID.value }
                    $0.displayName = record.displayName
                    if let mediaType = record.mediaType { $0.mediaType = mediaType }
                    $0.byteSize = record.byteSize
                    if let version = record.contentVersionID {
                        $0.contentVersion = .with { $0.value = version }
                    }
                    if let version = record.markdownVersionID {
                        $0.markdownVersion = .with { $0.value = version }
                    }
                    if let date = record.createdAt { $0.createdAt = .init(date: date) }
                }
            }
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    // MARK: - GetPage

    public func getPage(
        request: GRPCCore.ServerRequest<WikiAPIGetPageRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIGetPageReply> {
        try await wire(request.metadata) { session in
            let message = request.message
            guard !message.wikiID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("GetPage requires a wiki id")
            }
            guard !message.pageID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("GetPage requires a page id")
            }
            // Absent version = the current head; a named version cannot
            // exist here because no reply ever issued a version id.
            guard !message.hasVersion else {
                throw WikiApiFailure.notFound(
                    reason: .contentNotFound,
                    message: "GetPage serves the current head only")
            }
            let appRequest = AppDaemonGetPageRequest.with {
                $0.wikiID = .with { $0.value = message.wikiID.value }
                $0.pageID = .with { $0.value = message.pageID.value }
            }
            let reply = try await reads.getPage(session, appRequest)
            guard reply.hasPage else {
                throw WikiApiFailure.notFound(
                    reason: .pageNotFound,
                    message: "No page \(message.pageID.value) in wiki \(message.wikiID.value)")
            }
            let page = reply.page
            let mapped = WikiAPIGetPageReply.with {
                $0.page = .with {
                    $0.pageID = .with { $0.value = page.pageID.value }
                    $0.title = page.title
                    $0.slug = page.slug
                    // The app–daemon page data carries a version number but
                    // no version id, so versionID stays unset: absence is
                    // the documented "this build cannot resolve it" signal,
                    // never a synthesized id.
                    $0.versionNumber = page.version
                    if page.hasCreatedAt { $0.createdAt = page.createdAt }
                    if page.hasUpdatedAt { $0.updatedAt = page.updatedAt }
                    $0.content = .with {
                        $0.pageVersion = .with {
                            $0.pageID = .with { $0.value = page.pageID.value }
                        }
                    }
                }
            }
            return GRPCCore.ServerResponse(message: mapped)
        }
    }

    // MARK: - ListPages

    public func listPages(
        request: GRPCCore.ServerRequest<WikiAPIListPagesRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIListPagesReply> {
        try await wire(request.metadata) { session in
            let message = request.message
            guard !message.wikiID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("ListPages requires a wiki id")
            }
            let appRequest = AppDaemonListPagesRequest.with {
                $0.wikiID = .with { $0.value = message.wikiID.value }
                // The continuation cursor passes through unchanged; the
                // page-size bounds are advisory here because the read
                // serves the whole remaining listing in one page.
                if message.hasPageCursor { $0.continuationToken = message.pageCursor }
            }
            let reply = try await reads.listPages(session, appRequest)
            let mapped = WikiAPIListPagesReply.with {
                $0.pages = reply.pages.map { row in
                    .with {
                        $0.pageID = .with { $0.value = row.pageID.value }
                        $0.title = row.title
                        if row.hasUpdatedAt { $0.updatedAt = row.updatedAt }
                    }
                }
                if reply.hasNextPageToken { $0.nextPageCursor = reply.nextPageToken }
            }
            return GRPCCore.ServerResponse(message: mapped)
        }
    }

    // MARK: - ReadContent

    public func readContent(
        request: GRPCCore.ServerRequest<WikiAPIReadContentRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIReadContentReply> {
        try await wire(request.metadata) { session in
            let message = request.message
            guard !message.wikiID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("ReadContent requires a wiki id")
            }
            let target = try Self.contentTarget(of: message)
            // Bounds BEFORE the read: limit 0 is REASON_INVALID_REQUEST,
            // above max_read_bytes is REASON_TOO_LARGE (RESOURCE_EXHAUSTED)
            // so an oversize request never turns into an oversize reply.
            guard message.limit > 0 else {
                throw WikiApiFailure.invalidRequest("ReadContent limit must be at least 1")
            }
            guard message.limit <= Self.maxReadBytes else {
                throw WikiApiFailure(
                    code: .resourceExhausted, reason: .tooLarge,
                    message: "ReadContent limit \(message.limit) exceeds \(Self.maxReadBytes)")
            }
            guard let bytes = try await reads.readContent(session, message.wikiID.value, target) else {
                throw Self.contentNotFound(target, wikiID: message.wikiID.value)
            }
            // offset == totalSize reads the (empty) end; a larger offset is
            // REASON_INVALID_REQUEST.
            guard message.offset <= bytes.totalSize else {
                throw WikiApiFailure.invalidRequest(
                    "ReadContent offset \(message.offset) is beyond the text size \(bytes.totalSize)")
            }
            let end = min(message.offset &+ UInt64(message.limit), bytes.totalSize)
            let start = Int(min(message.offset, UInt64(Int.max)))
            let slice = bytes.data.count > start
                ? bytes.data.subdata(in: start ..< Int(end))
                : Data()
            let reply = WikiAPIReadContentReply.with {
                $0.data = slice
                $0.nextOffset = end
                $0.totalSize = bytes.totalSize
            }
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    /// Decode the served arms of a `ReadContent` reference. The wiki-index
    /// and merge-conflict arms are UNIMPLEMENTED here (their documents are
    /// produced by job operations this build does not serve).
    private static func contentTarget(
        of message: WikiAPIReadContentRequest
    ) throws -> ContentTarget {
        switch message.reference.reference {
        case .sourceContent(let reference):
            return .sourceContent(
                sourceID: reference.sourceID.value,
                versionID: reference.hasVersionID ? reference.versionID.value : nil)
        case .sourceMarkdown(let reference):
            return .sourceMarkdown(
                sourceID: reference.sourceID.value,
                versionID: reference.hasVersionID ? reference.versionID.value : nil)
        case .pageVersion(let reference):
            return .pageBody(
                pageID: reference.pageID.value,
                versionID: reference.hasVersionID ? reference.versionID.value : nil)
        case .wikiIndexVersion:
            throw unimplemented("ReadContent of a wiki index version")
        case .conflictText:
            throw unimplemented("ReadContent of a merge conflict text")
        case nil:
            throw WikiApiFailure.invalidRequest("ReadContent requires a content reference")
        }
    }

    /// The per-arm typed not-found: the reference arm decides which reason
    /// names the missing thing, and an explicit version id that cannot be
    /// resolved is the content that is missing.
    private static func contentNotFound(
        _ target: ContentTarget, wikiID: String
    ) -> WikiApiFailure {
        switch target {
        case .pageBody(let pageID, .some(let versionID)):
            return .notFound(
                reason: .contentNotFound,
                message: "No page \(pageID) version \(versionID) in wiki \(wikiID)")
        case .pageBody(let pageID, nil):
            return .notFound(
                reason: .pageNotFound,
                message: "No page \(pageID) in wiki \(wikiID)")
        case .sourceContent(let sourceID, .some(let versionID)),
             .sourceMarkdown(let sourceID, .some(let versionID)):
            return .notFound(
                reason: .contentNotFound,
                message: "No source \(sourceID) version \(versionID) in wiki \(wikiID)")
        case .sourceContent(let sourceID, nil), .sourceMarkdown(let sourceID, nil):
            return .notFound(
                reason: .sourceNotFound,
                message: "No source \(sourceID) in wiki \(wikiID)")
        }
    }

    // MARK: - Not-yet-served operations

    public func beginUpload(
        request: GRPCCore.ServerRequest<WikiAPIBeginUploadRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIBeginUploadReply> {
        try await wire(request.metadata) { _ in throw Self.unimplemented("BeginUpload") }
    }

    public func writeUpload(
        request: GRPCCore.ServerRequest<WikiAPIWriteUploadRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIWriteUploadReply> {
        try await wire(request.metadata) { _ in throw Self.unimplemented("WriteUpload") }
    }

    public func finishUpload(
        request: GRPCCore.ServerRequest<WikiAPIFinishUploadRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIFinishUploadReply> {
        try await wire(request.metadata) { _ in throw Self.unimplemented("FinishUpload") }
    }

    public func submitJob(
        request: GRPCCore.ServerRequest<WikiAPISubmitJobRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPISubmitJobReply> {
        try await wire(request.metadata) { _ in throw Self.unimplemented("SubmitJob") }
    }

    public func findSubmission(
        request: GRPCCore.ServerRequest<WikiAPIFindSubmissionRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIFindSubmissionReply> {
        try await wire(request.metadata) { _ in throw Self.unimplemented("FindSubmission") }
    }

    public func listJobs(
        request: GRPCCore.ServerRequest<WikiAPIListJobsRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIListJobsReply> {
        try await wire(request.metadata) { _ in throw Self.unimplemented("ListJobs") }
    }

    public func getJob(
        request: GRPCCore.ServerRequest<WikiAPIGetJobRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIGetJobReply> {
        try await wire(request.metadata) { _ in throw Self.unimplemented("GetJob") }
    }

    public func cancelJob(
        request: GRPCCore.ServerRequest<WikiAPICancelJobRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPICancelJobReply> {
        try await wire(request.metadata) { _ in throw Self.unimplemented("CancelJob") }
    }

    public func retryJob(
        request: GRPCCore.ServerRequest<WikiAPIRetryJobRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIRetryJobReply> {
        try await wire(request.metadata) { _ in throw Self.unimplemented("RetryJob") }
    }

    public func listJobChanges(
        request: GRPCCore.ServerRequest<WikiAPIListJobChangesRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIListJobChangesReply> {
        try await wire(request.metadata) { _ in throw Self.unimplemented("ListJobChanges") }
    }

    public func listJobConflicts(
        request: GRPCCore.ServerRequest<WikiAPIListJobConflictsRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIListJobConflictsReply> {
        try await wire(request.metadata) { _ in throw Self.unimplemented("ListJobConflicts") }
    }

    public func resolveJobConflict(
        request: GRPCCore.ServerRequest<WikiAPIResolveJobConflictRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIResolveJobConflictReply> {
        try await wire(request.metadata) { _ in throw Self.unimplemented("ResolveJobConflict") }
    }

    public func watchJobs(
        request: GRPCCore.ServerRequest<WikiAPIWatchJobsRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.StreamingServerResponse<WikiAPIJobEvent> {
        try await wire(request.metadata) { _ in throw Self.unimplemented("WatchJobs") }
    }
}

// MARK: - Typed failure

/// The typed failure of the wiki.api.v1 socket surface: one gRPC status code
/// plus the reason carried by the contract's single `WikiAPIErrorDetail`.
/// Handlers throw this (or a seam throws an app–daemon failure, translated
/// in ``WikiApiServiceProvider/wire``); `googleRPCStatus` produces the
/// throw-worthy rich status whose `grpc-status-details-bin` packs the
/// detail — never the app–daemon `ErrorDetails` (D6).
public struct WikiApiFailure: Error {
    public let code: GRPCCore.RPCError.Code
    public let reason: WikiAPIReason
    public let message: String
    public let retryable: Bool

    public init(
        code: GRPCCore.RPCError.Code,
        reason: WikiAPIReason,
        message: String,
        retryable: Bool = false
    ) {
        self.code = code
        self.reason = reason
        self.message = message
        self.retryable = retryable
    }

    /// Translate an app–daemon failure a seam threw. Not-found families map
    /// to the contract's matching reasons; everything else lands on a
    /// conservative status so a translated failure never claims a guarantee
    /// the original did not make.
    public init(_ failure: AppDaemonFailure) {
        switch failure.code {
        case .invalidRequest, .invalidEnvelope, .invalidRendererEventID:
            self.init(code: .invalidArgument, reason: .invalidRequest, message: failure.message)
        case .unauthenticated:
            self.init(code: .unauthenticated, reason: .unauthenticated, message: failure.message)
        case .wikiNotFound:
            self.init(code: .notFound, reason: .wikiNotFound, message: failure.message)
        case .pageNotFound:
            self.init(code: .notFound, reason: .pageNotFound, message: failure.message)
        case .sourceNotFound:
            self.init(code: .notFound, reason: .sourceNotFound, message: failure.message)
        case .sourceVersionNotFound, .sourceMarkdownVersionNotFound, .noProcessedMarkdown:
            self.init(code: .notFound, reason: .contentNotFound, message: failure.message)
        case .capabilityMismatch:
            self.init(code: .failedPrecondition, reason: .capabilityMismatch, message: failure.message)
        case .resyncRequired:
            self.init(code: .failedPrecondition, reason: .resyncRequired, message: failure.message)
        case .unavailable:
            self.init(code: .unavailable, reason: .unavailable,
                      message: failure.message, retryable: true)
        case .resourceExhausted:
            self.init(code: .resourceExhausted, reason: .tooLarge, message: failure.message)
        case .deadlineExceeded:
            self.init(code: .deadlineExceeded, reason: .deadlineExceeded, message: failure.message)
        default:
            self.init(code: .internalError, reason: .unavailable, message: failure.message)
        }
    }

    public static func invalidRequest(_ message: String) -> WikiApiFailure {
        WikiApiFailure(code: .invalidArgument, reason: .invalidRequest, message: message)
    }

    public static func notFound(reason: WikiAPIReason, message: String) -> WikiApiFailure {
        WikiApiFailure(code: .notFound, reason: reason, message: message)
    }

    /// The rich status: `grpc-status-details-bin` carries exactly one packed
    /// `wiki.api.v1.ErrorDetail`.
    public func googleRPCStatus(serverInstanceID: String?) -> GoogleRPCStatus {
        let detail = WikiAPIErrorDetail.with {
            $0.version = Self.errorDetailVersion
            $0.reason = reason
            $0.message = message
            $0.retryable = retryable
            if let serverInstanceID { $0.serverInstanceID = serverInstanceID }
        }
        let packed: Google_Protobuf_Any
        do {
            packed = try Google_Protobuf_Any.with {
                $0.typeURL = "type.googleapis.com/\(WikiAPIErrorDetail.protoMessageName)"
                $0.value = try detail.serializedBytes()
            }
        } catch {
            // Encoding this fixed-shape value cannot fail in practice; if it
            // ever does, degrade to a bare status rather than a lie.
            return GoogleRPCStatus(code: code, message: message, details: [])
        }
        return GoogleRPCStatus(code: code, message: message, details: [.any(packed)])
    }

    /// The current semantics version of `wiki.api.v1.ErrorDetail`.
    static let errorDetailVersion: UInt32 = 1
}
#endif
