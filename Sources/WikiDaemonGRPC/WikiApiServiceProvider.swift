#if os(macOS)
import Foundation
import GRPCCore
import GRPCProtobuf
import SwiftProtobuf
import WikiDaemonGRPCContract
import WikiFSTypes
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
/// `GetSource`, `GetPage`, `ListPages`, `ReadContent`), the three upload
/// operations (`BeginUpload`, `WriteUpload`, `FinishUpload`), and the core
/// job operations (`SubmitJob`, `FindSubmission`, `ListJobs`, `GetJob`,
/// `CancelJob`, `RetryJob`); the four change/conflict/watch operations fail
/// with typed UNIMPLEMENTED.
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
    /// `job_watch` is advertised exactly when the mount carries a job event
    /// hub (contract § Events: the feature gate for WatchJobs and the
    /// ListJobs `snapshot_cursor`).
    public var features: [String] {
        jobs.eventHub == nil ? [] : ["job_watch"]
    }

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
        /// A numbered wiki index version a publication committed.
        case wikiIndexVersion(version: Int64)
        /// One text of a recorded merge conflict, at the revision the client
        /// reviewed. Served through the job seam (the ledger recomputes the
        /// token and owns the stored texts).
        case conflictText(
            jobID: String, target: Jobs.ConflictTarget,
            role: Jobs.ConflictTextRole, revision: Data)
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

    /// One GetPage read: the app–daemon reply (metadata + staged body) AND
    /// the head version id that SAME store read resolved. The pair is what
    /// `GetPage` publishes — the version id on the page and on its content
    /// reference — so both pins name the version the metadata read saw. A
    /// separate head read after the metadata would let a concurrent edit
    /// pair older metadata with a newer version id; the seam shape makes
    /// that second read unrepresentable.
    public struct PageRead: Sendable {
        public let reply: AppDaemonGetPageReply
        public let headVersionID: String?

        public init(reply: AppDaemonGetPageReply, headVersionID: String?) {
            self.reply = reply
            self.headVersionID = headVersionID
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
        /// One page read: the app–daemon reply with the head version id the
        /// SAME store read resolved (``PageRead``). An absent `page` marks
        /// not-found; a nil `headVersionID` leaves the version pins unset —
        /// the documented "cannot resolve it" signal.
        public var getPage: @Sendable (DaemonSessionStore.SessionContext, AppDaemonGetPageRequest) async throws
            -> PageRead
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
                -> PageRead = { _, _ in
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
    /// The caller's principal, resolved per request FROM the authenticated
    /// session context (Phase 4, D9): the transport boundary authenticates
    /// first, and the principal is a function of what it admitted — on the
    /// socket the local account that runs the daemon (display name absent),
    /// on the application-server listener the proxy's asserted login.
    private let principal: @Sendable (DaemonSessionStore.SessionContext) -> Principal
    private let reads: Reads
    /// The upload staging seam (contract § Uploads).
    private let uploads: Uploads
    /// The job operation seam backed by the job ledger (contract §
    /// Submissions).
    private let jobs: Jobs
    /// The instance id carried by typed failures when the mount has one
    /// (the socket serves the session store's per-process id); optional so
    /// the application server can omit it.
    private let serverInstanceID: String?

    public init(
        authorizer: SessionAuthorizer,
        principal: @escaping @Sendable (DaemonSessionStore.SessionContext) -> Principal,
        reads: Reads,
        serverInstanceID: String? = nil,
        // Appended last (the established default-param order): the seams
        // this phase's handlers need. Existing mounts compile unchanged.
        uploads: Uploads = .unwired("Uploads"),
        jobs: Jobs = .unwired("Jobs")
    ) {
        self.authorizer = authorizer
        self.principal = principal
        self.reads = reads
        self.uploads = uploads
        self.jobs = jobs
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
            // This boundary previously swallowed the error before mapping it.
            DebugLog.store(
                "wikiapi-boundary: wiki.api.v1 handler threw \(String(describing: type(of: error))): \(error)")
            // Unknown seam failure: honest INTERNAL, never a guessed family.
            throw WikiApiFailure(
                code: .internalError, reason: .unavailable,
                message: "The read failed: \(String(describing: type(of: error)))")
                .googleRPCStatus(serverInstanceID: serverInstanceID)
        }
    }

    // MARK: - GetCapabilities

    public func getCapabilities(
        request: GRPCCore.ServerRequest<WikiAPIGetCapabilitiesRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIGetCapabilitiesReply> {
        try await wire(request.metadata) { session in
            let principal = self.principal(session)
            let reply = WikiAPIGetCapabilitiesReply.with {
                $0.contractVersion = Self.contractVersion
                $0.principal = .with {
                    $0.login = principal.login
                    if let displayName = principal.displayName {
                        $0.displayName = displayName
                    }
                }
                // SubmitJob accepts both v1 intent arms.
                $0.supportedIntents = Self.supportedIntents
                $0.maxMessageBytes = Self.maxMessageBytes
                // The declared upload bounds (contract § Bounds and
                // defaults); uploads are served, so they are real values.
                $0.maxInlineBytes = Self.maxInlineBytes
                $0.maxUploadBytes = Self.maxUploadBytes
                $0.maxChunkBytes = Self.maxChunkBytes
                $0.maxReadBytes = Self.maxReadBytes
                $0.defaultPageSize = Self.defaultPageSize
                $0.maxPageSize = Self.maxPageSize
                $0.features = features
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
                        // The registry read's same data the app–daemon
                        // reply carries: creation/selection timestamps and
                        // the home page, each absent when unset.
                        if descriptor.hasCreatedAt { $0.createdAt = descriptor.createdAt }
                        if descriptor.hasLastUsedAt { $0.lastUsedAt = descriptor.lastUsedAt }
                        if descriptor.hasHomePageID {
                            $0.homePageID = .with { $0.value = descriptor.homePageID.value }
                        }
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
            // Absent version = the current head. The store read behind the
            // seam serves the head; the reply now publishes its version id
            // (below), and a client pins the BODY through ReadContent's
            // versioned reference — GetPage itself stays a head read.
            guard !message.hasVersion else {
                throw WikiApiFailure.notFound(
                    reason: .contentNotFound,
                    message: "GetPage serves the current head only")
            }
            let appRequest = AppDaemonGetPageRequest.with {
                $0.wikiID = .with { $0.value = message.wikiID.value }
                $0.pageID = .with { $0.value = message.pageID.value }
            }
            let read = try await reads.getPage(session, appRequest)
            let reply = read.reply
            guard reply.hasPage else {
                throw WikiApiFailure.notFound(
                    reason: .pageNotFound,
                    message: "No page \(message.pageID.value) in wiki \(message.wikiID.value)")
            }
            // Anti-probing (contract "Identity and authorization"): the wiki
            // named in the request bounds the answer, and a seam reply that
            // names a DIFFERENT page than the request asked for is the page
            // that does not exist for this caller — reported not found,
            // never leaked.
            guard reply.page.pageID.value == message.pageID.value else {
                throw WikiApiFailure.notFound(
                    reason: .pageNotFound,
                    message: "No page \(message.pageID.value) in wiki \(message.wikiID.value)")
            }
            let page = reply.page
            // The head version id came from the SAME store read the metadata
            // came from (one snapshot, carried on the PageRead): the page and
            // its content reference name the version that read saw, and a
            // ReadContent of the reference cannot skew to a later version. A
            // read that cannot resolve ids (nil) leaves both unset — the
            // documented absence signal, never a synthesized id.
            let versionID = read.headVersionID
            let mapped = WikiAPIGetPageReply.with {
                $0.page = .with {
                    $0.pageID = .with { $0.value = page.pageID.value }
                    $0.title = page.title
                    $0.slug = page.slug
                    if let versionID {
                        $0.versionID = .with { $0.value = versionID }
                    }
                    $0.versionNumber = page.version
                    if page.hasCreatedAt { $0.createdAt = page.createdAt }
                    if page.hasUpdatedAt { $0.updatedAt = page.updatedAt }
                    // The authorship the app model carries: absent when the
                    // store has none (pre-provenance pages).
                    if page.hasCreatedBy { $0.createdBy = page.createdBy }
                    if page.hasLastEditedBy { $0.lastEditedBy = page.lastEditedBy }
                    $0.content = .with {
                        $0.pageVersion = .with {
                            $0.pageID = .with { $0.value = page.pageID.value }
                            if let versionID {
                                $0.versionID = .with { $0.value = versionID }
                            }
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
                // The requested order maps onto the same sort the app–daemon
                // read serves; UNSPECIFIED stays unset, which that read
                // serves as its default (last updated first).
                switch message.sortBy {
                case .lastUpdated: $0.sortOrder = .updatedAt
                case .titleAz: $0.sortOrder = .title
                case .newestFirst: $0.sortOrder = .createdAt
                case .unspecified, .UNRECOGNIZED: break
                }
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
                        if row.hasCreatedAt { $0.createdAt = row.createdAt }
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
            let bytes: ContentBytes
            switch target {
            case .conflictText(let jobID, let conflictTarget, let role, let revision):
                bytes = try await jobs.conflictText(session, .init(
                    caller: caller(session), wikiID: message.wikiID.value,
                    jobID: jobID, target: conflictTarget, role: role,
                    revision: revision))
            default:
                guard let read = try await reads.readContent(
                    session, message.wikiID.value, target) else {
                    throw Self.contentNotFound(target, wikiID: message.wikiID.value)
                }
                bytes = read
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
        case .wikiIndexVersion(let reference):
            // The numbered index version a publication committed.
            return .wikiIndexVersion(version: reference.version)
        case .conflictText(let text):
            return .conflictText(
                jobID: text.jobID.value,
                target: Self.seamTarget(of: text.target),
                role: Self.conflictRole(text.role),
                revision: text.revision)
        case nil:
            throw WikiApiFailure.invalidRequest("ReadContent requires a content reference")
        }
    }

    /// The seam conflict target of a wire `ConflictTarget`.
    private static func seamTarget(
        of target: WikiAPIConflictTarget
    ) -> WikiApiServiceProvider.Jobs.ConflictTarget {
        switch target.target {
        case .page(let page): return .page(page.value)
        case .wikiIndex: return .index
        case nil: return .index
        }
    }

    /// The seam role of a wire `ConflictTextRole`.
    private static func conflictRole(
        _ role: WikiAPIConflictTextRole
    ) -> WikiApiServiceProvider.Jobs.ConflictTextRole {
        switch role {
        case .base: return .base
        case .current: return .current
        case .proposed: return .proposed
        case .unspecified, .UNRECOGNIZED: return .proposed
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
        case .wikiIndexVersion(let version):
            return .notFound(
                reason: .contentNotFound,
                message: "No wiki index version \(version) in wiki \(wikiID)")
        case .conflictText(let jobID, _, _, _):
            return .notFound(
                reason: .contentNotFound,
                message: "No conflict text for job \(jobID) in wiki \(wikiID)")
        }
    }

    // MARK: - Uploads

    /// The caller for one upload or job operation: the transport-resolved
    /// principal (never a request field — the contract forbids identity
    /// fields in requests) plus the session's connection id.
    private func caller(_ session: DaemonSessionStore.SessionContext) -> JobCaller {
        JobCaller(login: principal(session).login, connectionID: session.connectionID)
    }

    /// The 4 MiB transport bound is the listener's job; these are the
    /// contract's declared upload bounds this provider enforces.
    public static let maxInlineBytes: UInt64 = 1024 * 1024
    public static let maxUploadBytes: UInt64 = 256 * 1024 * 1024
    public static let maxChunkBytes: UInt32 = 1024 * 1024
    /// The intents SubmitJob accepts; both arms are empty in v1.
    public static let supportedIntents: [WikiAPIIntentKind] = [.convert, .ingest]

    public func beginUpload(
        request: GRPCCore.ServerRequest<WikiAPIBeginUploadRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIBeginUploadReply> {
        try await wire(request.metadata) { session in
            let message = request.message
            guard !message.wikiID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("BeginUpload requires a wiki id")
            }
            guard !message.uploadRequestID.isEmpty else {
                throw WikiApiFailure.invalidRequest("BeginUpload requires an upload_request_id")
            }
            // An exact total size above the declared upload bound is
            // REASON_TOO_LARGE before any staging happens.
            guard message.totalBytes <= Self.maxUploadBytes else {
                throw WikiApiFailure(
                    code: .resourceExhausted, reason: .tooLarge,
                    message: "BeginUpload declares \(message.totalBytes) bytes, "
                        + "above the \(Self.maxUploadBytes)-byte bound")
            }
            let result = try await uploads.begin(session, .init(
                caller: caller(session), wikiID: message.wikiID.value,
                uploadRequestID: message.uploadRequestID,
                displayName: message.displayName, mediaType: message.mediaType,
                totalBytes: message.totalBytes))
            let reply = WikiAPIBeginUploadReply.with {
                $0.uploadID = .with { $0.value = result.uploadID }
                $0.expiresAt = .init(date: result.expiresAt)
                $0.maxChunkBytes = result.maxChunkBytes
            }
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func writeUpload(
        request: GRPCCore.ServerRequest<WikiAPIWriteUploadRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIWriteUploadReply> {
        try await wire(request.metadata) { session in
            let message = request.message
            guard !message.wikiID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("WriteUpload requires a wiki id")
            }
            guard !message.uploadID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("WriteUpload requires an upload id")
            }
            // A chunk above the declared chunk bound is REASON_TOO_LARGE
            // (RESOURCE_EXHAUSTED) — the client was told max_chunk_bytes in
            // the BeginUpload reply. The 4 MiB message bound stays the
            // transport's check; this is the contract's chunk rule.
            guard message.data.count <= Int(Self.maxChunkBytes) else {
                throw WikiApiFailure(
                    code: .resourceExhausted, reason: .tooLarge,
                    message: "WriteUpload chunk carries \(message.data.count) bytes, "
                        + "above max_chunk_bytes \(Self.maxChunkBytes)")
            }
            let result = try await uploads.write(session, .init(
                caller: caller(session), wikiID: message.wikiID.value,
                uploadID: message.uploadID.value, offset: message.offset,
                data: message.data))
            let reply = WikiAPIWriteUploadReply.with {
                $0.committedOffset = result.committedOffset
                $0.totalBytes = result.totalBytes
                $0.expiresAt = .init(date: result.expiresAt)
            }
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func finishUpload(
        request: GRPCCore.ServerRequest<WikiAPIFinishUploadRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIFinishUploadReply> {
        try await wire(request.metadata) { session in
            let message = request.message
            guard !message.wikiID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("FinishUpload requires a wiki id")
            }
            guard !message.uploadID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("FinishUpload requires an upload id")
            }
            guard message.sha256.count == 32 else {
                throw WikiApiFailure.invalidRequest(
                    "FinishUpload requires the 32-byte SHA-256 of the whole content")
            }
            let result = try await uploads.finish(session, .init(
                caller: caller(session), wikiID: message.wikiID.value,
                uploadID: message.uploadID.value, sha256: message.sha256))
            let reply = WikiAPIFinishUploadReply.with {
                $0.uploadID = .with { $0.value = result.uploadID }
                $0.totalBytes = result.totalBytes
                $0.sha256 = result.sha256
                $0.expiresAt = .init(date: result.expiresAt)
            }
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    // MARK: - Job operations

    public func submitJob(
        request: GRPCCore.ServerRequest<WikiAPISubmitJobRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPISubmitJobReply> {
        try await wire(request.metadata) { session in
            let message = request.message
            guard !message.wikiID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("SubmitJob requires a wiki id")
            }
            guard !message.submissionID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("SubmitJob requires a submission id")
            }
            let intent: Jobs.Intent
            switch message.intent {
            case .convert: intent = .convert
            case .ingest: intent = .ingest
            case nil:
                throw WikiApiFailure.invalidRequest("SubmitJob requires one intent")
            }
            let input: Jobs.Input?
            switch message.input {
            case .inline(let inline):
                guard inline.data.count <= Int(Self.maxInlineBytes) else {
                    throw WikiApiFailure(
                        code: .resourceExhausted, reason: .tooLarge,
                        message: "Inline input carries \(inline.data.count) bytes, "
                            + "above max_inline_bytes \(Self.maxInlineBytes)")
                }
                input = .inline(
                    data: inline.data, displayName: inline.displayName,
                    mediaType: inline.mediaType)
            case .upload(let upload):
                guard upload.sha256.count == 32 else {
                    throw WikiApiFailure.invalidRequest(
                        "SubmitJob's upload input requires the 32-byte SHA-256")
                }
                input = .upload(uploadID: upload.uploadID.value, sha256: upload.sha256)
            case .source(let source):
                input = .source(
                    sourceID: source.sourceID.value,
                    contentVersionID: source.hasContentVersionID
                        ? source.contentVersionID.value : nil)
            case nil:
                // A lint selection submission processes pages, not sources,
                // so it carries no input arm — but only when the request
                // actually says lint.
                input = nil
            }
            let options = try Self.decodeImportOptions(message.importOptions)
            if input == nil, options?.lint == nil {
                throw WikiApiFailure.invalidRequest("SubmitJob requires one input")
            }
            // Cross-arm validation: every option names the arm its stage
            // belongs to; an unserved combination is rejected, never
            // dropped.
            if let options {
                if !options.extraSources.isEmpty, input?.isSourceArm != true {
                    throw WikiApiFailure.invalidRequest(
                        "SubmitJob import_options.extra_sources requires the source input arm")
                }
                if options.lint != nil, intent != .ingest || input != nil {
                    throw WikiApiFailure.invalidRequest(
                        "SubmitJob import_options.lint requires the ingest intent and no input arm")
                }
                if options.transcriptionIntent != nil || options.workloadIntent != nil,
                   intent != .convert {
                    throw WikiApiFailure.invalidRequest(
                        "SubmitJob import_options transcription and workload intents require the convert intent")
                }
            }
            let record = try await jobs.submit(session, .init(
                caller: caller(session), wikiID: message.wikiID.value,
                submissionID: message.submissionID.value,
                input: input, intent: intent, options: options))
            return GRPCCore.ServerResponse(message: .with { $0.job = Self.wireJob(record) })
        }
    }

    /// The stage-routing keys the daemon's extraction worker consumes
    /// today — `StageRoutingKey` (`Sources/WikiFSCore/Core/QueueTypes.swift`):
    /// the re-extraction backend override and the HTML format-route
    /// conversion backend override. The values are raw strings here because
    /// this module does not depend on WikiFSCore (D6, module purity).
    static let servedStageRoutingKeys: Set<String> = ["backend", "htmlBackend"]

    /// The additive `SubmitJobRequest.import_options` decode (D8). Every
    /// option must name an arm the request actually carries; an unserved
    /// value is `REASON_INVALID_REQUEST`, never a silently dropped field.
    static func decodeImportOptions(
        _ options: WikiAPIImportOptions?
    ) throws -> Jobs.ImportOptions? {
        guard let options else { return nil }
        var stageRouting: [String: String] = [:]
        for (key, value) in options.stageRouting {
            guard Self.servedStageRoutingKeys.contains(key) else {
                throw WikiApiFailure.invalidRequest(
                    "SubmitJob import_options.stage_routing key \(key) is not served")
            }
            stageRouting[key] = value
        }
        let transcription: Jobs.TranscriptionIntent? = switch options.transcriptionIntent {
        case .captions: Jobs.TranscriptionIntent.captions
        case .onDeviceSpeech: Jobs.TranscriptionIntent.onDeviceSpeech
        case .unspecified, .UNRECOGNIZED: nil
        }
        let workload: Jobs.WorkloadIntent? = switch options.workloadIntent {
        case .importConversion: Jobs.WorkloadIntent.importConversion
        case .refreshSource: Jobs.WorkloadIntent.refreshSource
        case .unspecified, .UNRECOGNIZED: nil
        }
        let decoded = Jobs.ImportOptions(
            extraSources: options.extraSources.map {
                .init(
                    sourceID: $0.sourceID.value,
                    contentVersionID: $0.hasContentVersionID
                        ? $0.contentVersionID.value : nil)
            },
            lint: options.hasLint
                ? .init(pageIDs: options.lint.pageIds.map(\.value)) : nil,
            stageRouting: stageRouting,
            transcriptionIntent: transcription,
            workloadIntent: workload,
            recordedNames: options.recordedNames)
        guard !decoded.isEmpty else { return nil }
        return decoded
    }

    public func findSubmission(
        request: GRPCCore.ServerRequest<WikiAPIFindSubmissionRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIFindSubmissionReply> {
        try await wire(request.metadata) { session in
            let message = request.message
            guard !message.wikiID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("FindSubmission requires a wiki id")
            }
            guard !message.submissionID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("FindSubmission requires a submission id")
            }
            // Absent job means no record for this caller — never an error;
            // a client may call FindSubmission freely after a lost reply.
            let record = try await jobs.find(session, .init(
                caller: caller(session), wikiID: message.wikiID.value,
                submissionID: message.submissionID.value))
            let reply = WikiAPIFindSubmissionReply.with { reply in
                if let record { reply.job = Self.wireJob(record) }
            }
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    public func listJobs(
        request: GRPCCore.ServerRequest<WikiAPIListJobsRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIListJobsReply> {
        try await wire(request.metadata) { session in
            let message = request.message
            guard !message.wikiID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("ListJobs requires a wiki id")
            }
            // The filter names concrete states only (UNSPECIFIED and an
            // unrecognized value are not a filter).
            guard message.states.allSatisfy({ state in
                if case .UNRECOGNIZED = state { return false }
                return state != .unspecified
            }) else {
                throw WikiApiFailure.invalidRequest(
                    "ListJobs states filter names concrete states only")
            }
            // page_size 0 = default; above the max clamps (contract § Lists
            // and reads).
            let pageSize = message.pageSize == 0
                ? Self.defaultPageSize
                : min(message.pageSize, Self.maxPageSize)
            let (records, nextCursor) = try await jobs.list(session, .init(
                caller: caller(session), wikiID: message.wikiID.value,
                // The guard above rejected the non-concrete values.
                states: message.states.compactMap { Self.jobStateRawByWire[$0] },
                pageSize: pageSize,
                cursor: message.hasPageCursor ? message.pageCursor : nil))
            let reply = WikiAPIListJobsReply.with {
                $0.jobs = records.map(Self.wireJob)
                if let nextCursor { $0.nextPageCursor = nextCursor }
                // The listing's snapshot cursor (contract § Events): bound
                // to the list cursor, so every page of the listing carries
                // the identical cursor. A continuation page decodes the
                // binding from the client's cursor; the first page decodes
                // it from the cursor the seam just minted (the position was
                // taken immediately before the first page's read); a
                // single-page listing takes the position itself. Present
                // only when the mount advertises job_watch.
                if let snapshot = Self.listingSnapshot(
                    nextCursor: nextCursor,
                    pageCursor: message.hasPageCursor ? message.pageCursor : nil,
                    hub: jobs.eventHub, wikiID: message.wikiID.value) {
                    $0.snapshotCursor = .with {
                        $0.epoch = snapshot.epoch
                        $0.sequence = snapshot.sequence
                    }
                }
            }
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    /// The snapshot cursor a ListJobs reply carries, decoded from the
    /// listing's cursor binding (contract § Events: "the list cursor binds
    /// it"). The seam's `v2` page cursors carry the listing's snapshot tail
    /// `:<epoch>:<sequence>`; every page of the listing decodes the
    /// identical binding from it.
    static func snapshotBinding(
        inPageCursor cursor: String
    ) -> (epoch: UInt64, sequence: UInt64)? {
        let parts = cursor.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 5, parts[0] == "v2",
              let epoch = UInt64(parts[3]), let sequence = UInt64(parts[4])
        else { return nil }
        return (epoch, sequence)
    }

    /// The snapshot for one ListJobs reply: a continuation page reuses the
    /// binding riding its incoming cursor; the first page uses the binding
    /// the seam minted for its next cursor (when more pages follow); a
    /// single-page listing takes the position itself. No hub means no
    /// snapshot (the mount does not advertise `job_watch`).
    private static func listingSnapshot(
        nextCursor: String?, pageCursor: String?,
        hub: WikiApiJobEventHub?, wikiID: String
    ) -> (epoch: UInt64, sequence: UInt64)? {
        if let pageCursor { return Self.snapshotBinding(inPageCursor: pageCursor) }
        if let nextCursor { return Self.snapshotBinding(inPageCursor: nextCursor) }
        guard let hub else { return nil }
        let position = hub.currentPosition(wikiID: wikiID)
        return (position.epoch, position.sequence)
    }

    public func getJob(
        request: GRPCCore.ServerRequest<WikiAPIGetJobRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIGetJobReply> {
        try await wire(request.metadata) { session in
            let message = request.message
            guard !message.wikiID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("GetJob requires a wiki id")
            }
            guard !message.jobID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("GetJob requires a job id")
            }
            let record = try await jobs.get(session, .init(
                caller: caller(session), wikiID: message.wikiID.value,
                jobID: message.jobID.value))
            return GRPCCore.ServerResponse(message: .with { $0.job = Self.wireJob(record) })
        }
    }

    public func cancelJob(
        request: GRPCCore.ServerRequest<WikiAPICancelJobRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPICancelJobReply> {
        try await wire(request.metadata) { session in
            let message = request.message
            guard !message.wikiID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("CancelJob requires a wiki id")
            }
            guard !message.jobID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("CancelJob requires a job id")
            }
            // Always safe to call: the seam returns the finished job for a
            // finished state instead of an error (contract § Cancellation).
            let record = try await jobs.cancel(session, .init(
                caller: caller(session), wikiID: message.wikiID.value,
                jobID: message.jobID.value))
            return GRPCCore.ServerResponse(message: .with { $0.job = Self.wireJob(record) })
        }
    }

    public func retryJob(
        request: GRPCCore.ServerRequest<WikiAPIRetryJobRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIRetryJobReply> {
        try await wire(request.metadata) { session in
            let message = request.message
            guard !message.wikiID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("RetryJob requires a wiki id")
            }
            guard !message.jobID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("RetryJob requires a job id")
            }
            guard !message.submissionID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("RetryJob requires a submission id")
            }
            let record = try await jobs.retry(session, .init(
                caller: caller(session), wikiID: message.wikiID.value,
                jobID: message.jobID.value, submissionID: message.submissionID.value))
            return GRPCCore.ServerResponse(message: .with { $0.job = Self.wireJob(record) })
        }
    }

    // MARK: - ListJobChanges

    public func listJobChanges(
        request: GRPCCore.ServerRequest<WikiAPIListJobChangesRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIListJobChangesReply> {
        try await wire(request.metadata) { session in
            let message = request.message
            guard !message.wikiID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("ListJobChanges requires a wiki id")
            }
            guard !message.jobID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("ListJobChanges requires a job id")
            }
            let pageSize = message.pageSize == 0
                ? Self.defaultPageSize
                : min(message.pageSize, Self.maxPageSize)
            let (changes, nextCursor) = try await jobs.listChanges(session, .init(
                caller: caller(session), wikiID: message.wikiID.value,
                jobID: message.jobID.value,
                pageSize: pageSize,
                cursor: message.hasPageCursor ? message.pageCursor : nil))
            let reply = WikiAPIListJobChangesReply.with {
                $0.changes = changes.map { change in
                    .with { wire in
                        if let pageID = change.pageID {
                            wire.page = .with { $0.value = pageID }
                            if let versionID = change.pageVersionID {
                                wire.pageVersion = .with { $0.value = versionID }
                            }
                        } else {
                            wire.wikiIndex = .with { _ in }
                            if let indexVersion = change.indexVersion {
                                wire.indexContent = .with {
                                    $0.wikiIndexVersion = .with {
                                        $0.version = indexVersion
                                    }
                                }
                            }
                        }
                    }
                }
                if let nextCursor { $0.nextPageCursor = nextCursor }
            }
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    // MARK: - ListJobConflicts

    public func listJobConflicts(
        request: GRPCCore.ServerRequest<WikiAPIListJobConflictsRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIListJobConflictsReply> {
        try await wire(request.metadata) { session in
            let message = request.message
            guard !message.wikiID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("ListJobConflicts requires a wiki id")
            }
            guard !message.jobID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("ListJobConflicts requires a job id")
            }
            let pageSize = message.pageSize == 0
                ? Self.defaultPageSize
                : min(message.pageSize, Self.maxPageSize)
            let (rows, nextCursor) = try await jobs.listConflicts(session, .init(
                caller: caller(session), wikiID: message.wikiID.value,
                jobID: message.jobID.value,
                pageSize: pageSize,
                cursor: message.hasPageCursor ? message.pageCursor : nil))
            let reply = WikiAPIListJobConflictsReply.with {
                $0.conflicts = rows.map { row in
                    .with { conflict in
                        switch row.target {
                        case .page(let pageID):
                            conflict.target = .with { $0.page = .with { $0.value = pageID } }
                        case .index:
                            conflict.target = .with { $0.wikiIndex = .with { _ in } }
                        }
                        if let title = row.title { conflict.title = title }
                        conflict.revision = Self.revisionBytes(row.revisionHex)
                        if let base = row.baseText {
                            conflict.base = Self.conflictRef(
                                jobID: message.jobID.value, target: row.target,
                                role: .base)
                            conflict.baseBytes = UInt64(Data(base.utf8).count)
                        }
                        if let current = row.currentText {
                            conflict.current = Self.conflictRef(
                                jobID: message.jobID.value, target: row.target,
                                role: .current)
                            conflict.currentBytes = UInt64(Data(current.utf8).count)
                        }
                        conflict.proposed = Self.conflictRef(
                            jobID: message.jobID.value, target: row.target, role: .proposed)
                        conflict.proposedBytes = UInt64(Data(row.proposedText.utf8).count)
                    }
                }
                if let nextCursor { $0.nextPageCursor = nextCursor }
            }
            return GRPCCore.ServerResponse(message: reply)
        }
    }

    // MARK: - ResolveJobConflict

    public func resolveJobConflict(
        request: GRPCCore.ServerRequest<WikiAPIResolveJobConflictRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.ServerResponse<WikiAPIResolveJobConflictReply> {
        try await wire(request.metadata) { session in
            let message = request.message
            guard !message.wikiID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("ResolveJobConflict requires a wiki id")
            }
            guard !message.jobID.value.isEmpty else {
                throw WikiApiFailure.invalidRequest("ResolveJobConflict requires a job id")
            }
            guard message.revision.count > 0 else {
                throw WikiApiFailure.invalidRequest(
                    "ResolveJobConflict requires the revision token it reviewed")
            }
            let target: Jobs.ConflictTarget
            switch message.target.target {
            case .page(let page):
                guard !page.value.isEmpty else {
                    throw WikiApiFailure.invalidRequest(
                        "ResolveJobConflict's page target requires a page id")
                }
                target = .page(page.value)
            case .wikiIndex:
                target = .index
            case nil:
                throw WikiApiFailure.invalidRequest("ResolveJobConflict requires a target")
            }
            let resolution: Jobs.ResolutionArm
            switch message.resolution {
            case .keepCurrent:
                resolution = .keepCurrent
            case .acceptProposed:
                resolution = .acceptProposed
            case .mergedBody(let body):
                switch body.body {
                case .inline(let data):
                    guard data.count <= Int(Self.maxInlineBytes) else {
                        throw WikiApiFailure(
                            code: .resourceExhausted, reason: .tooLarge,
                            message: "Merged body carries \(data.count) bytes, "
                                + "above max_inline_bytes \(Self.maxInlineBytes)")
                    }
                    resolution = .mergedBody(inline: data)
                case .upload(let upload):
                    guard upload.sha256.count == 32 else {
                        throw WikiApiFailure.invalidRequest(
                            "A merged-body upload requires the 32-byte SHA-256")
                    }
                    resolution = .mergedBodyUpload(
                        uploadID: upload.uploadID.value, sha256: upload.sha256)
                case nil:
                    throw WikiApiFailure.invalidRequest(
                        "merged_body requires inline bytes or a sealed upload")
                }
            case nil:
                throw WikiApiFailure.invalidRequest("ResolveJobConflict requires one resolution")
            }
            let record = try await jobs.resolve(session, .init(
                caller: caller(session), wikiID: message.wikiID.value,
                jobID: message.jobID.value, target: target,
                revision: message.revision, resolution: resolution))
            return GRPCCore.ServerResponse(message: .with { $0.job = Self.wireJob(record) })
        }
    }

    /// The typed UNIMPLEMENTED failure (REASON_NOT_IMPLEMENTED) for the one
    /// optional operation this mount may not serve: WatchJobs without the
    /// `job_watch` hub. Polling ListJobs works for every client per the
    /// contract.
    static func unimplemented(_ operation: String) -> WikiApiFailure {
        WikiApiFailure(
            code: .unimplemented, reason: .notImplemented,
            message: "\(operation) is not served by this server yet")
    }

    // MARK: - WatchJobs

    public func watchJobs(
        request: GRPCCore.ServerRequest<WikiAPIWatchJobsRequest>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.StreamingServerResponse<WikiAPIJobEvent> {
        // Authenticated FIRST (the same wire() gate as every unary call);
        // the stream body then runs under the session it admitted.
        guard let session = authorizer.sessionContext(from: request.metadata) else {
            throw WikiApiFailure(
                code: .unauthenticated, reason: .unauthenticated,
                message: "Missing, expired, or revoked session credential")
                .googleRPCStatus(serverInstanceID: serverInstanceID)
        }
        guard let hub = jobs.eventHub else {
            // A server without the job_watch feature fails typed
            // UNIMPLEMENTED (contract § Events); polling ListJobs works.
            // Thrown before the stream opens, so the rich status carries
            // the detail the client decodes.
            throw Self.unimplemented("WatchJobs")
                .googleRPCStatus(serverInstanceID: serverInstanceID)
        }
        let message = request.message
        guard !message.wikiID.value.isEmpty else {
            throw WikiApiFailure.invalidRequest("WatchJobs requires a wiki id")
        }
        let resume: WikiApiJobEventHub.Position?
        if message.hasResumeCursor {
            resume = .init(
                epoch: message.resumeCursor.epoch,
                sequence: message.resumeCursor.sequence)
        } else {
            resume = nil
        }
        let opened: (
            stream: WikiApiJobEventHub.WatchStream,
            replay: [WikiApiJobEventHub.Event],
            ticks: AsyncStream<Void>, epoch: UInt64, startSequence: UInt64
        )
        do {
            // Registration keyed by a unique per-stream id scoped to THIS
            // caller — never the session context's credentialHex, which is a
            // constant for every proxy-admitted call. Opened atomically with
            // the replay snapshot, so no event can fall between replay and
            // live. The typed failures (bad epoch, beyond retention) convert
            // to the contract's rich status HERE, outside the streaming
            // body, where error mapping would otherwise lose the detail.
            opened = try hub.openStream(
                callerLogin: principal(session).login, wikiID: message.wikiID.value,
                resumeCursor: resume)
        } catch let failure as WikiApiFailure {
            throw failure.googleRPCStatus(serverInstanceID: serverInstanceID)
        }
        let stream = opened.stream
        let streamEpoch = opened.epoch
        // Seed the reader cursor from the position openStream captured AT
        // REGISTRATION — never from a second hub read, which could land
        // after an event that arrived in between and drop it (the gap-free
        // violation). The reader loop below is the ONLY writer afterwards,
        // and it runs sequentially inside this one RPC.
        // swiftlint:disable:next nonisolated_unsafe
        nonisolated(unsafe) var nextSequence = opened.startSequence
        return GRPCCore.StreamingServerResponse(metadata: [:]) { writer in
            defer { hub.unregister(stream) }
            do {
                // Replay: every retained event after the cursor, once, in
                // order.
                for event in opened.replay {
                    try await writer.write(Self.wireEvent(event, epoch: streamEpoch))
                    nextSequence = event.sequence
                }
                // Live tail: the coalesced tick wakes this loop; the LOG —
                // not the tick count — is the delivery truth, so a burst
                // collapses to one tick and the loop drains everything past
                // its cursor.
                for await _ in opened.ticks {
                    let batch = hub.eventsAfter(stream: stream, after: nextSequence)
                    if batch.beyondRetention {
                        // The irrecoverable gap (contract § Events: on
                        // overflow or an epoch change the stream fails and
                        // the client repeats the ListJobs → subscribe
                        // sequence).
                        throw WikiApiFailure(
                            code: .failedPrecondition, reason: .resyncRequired,
                            message: "The job event stream fell behind the retained window")
                            .googleRPCStatus(serverInstanceID: self.serverInstanceID)
                    }
                    for event in batch.events {
                        try await writer.write(Self.wireEvent(event, epoch: streamEpoch))
                        nextSequence = event.sequence
                    }
                }
            } catch let failure as GoogleRPCStatus {
                // The rich statuses this body produced itself (resync) —
                // throw them as-is so the transport carries the detail.
                throw failure
            } catch {
                // A transport write failure or an unmapped error: the stream
                // dies; the client resyncs from ListJobs.
                throw error
            }
            // Tick channel finished by unregister (revocation or shutdown):
            // a plain end, the client resyncs from ListJobs.
            return GRPCCore.Metadata()
        }
    }

    /// The wire `JobEvent` for one hub hint, labeled with the epoch the
    /// stream was opened under.
    private static func wireEvent(
        _ event: WikiApiJobEventHub.Event, epoch: UInt64
    ) -> WikiAPIJobEvent {
        .with {
            $0.cursor = .with {
                $0.epoch = epoch
                $0.sequence = event.sequence
            }
            $0.jobID = .with { $0.value = event.jobID }
            $0.revision = event.revision
        }
    }

    /// The opaque review token from its ledger hex form (the same bytes
    /// `ListJobConflicts` serves as `Conflict.revision`).
    public static func revisionBytes(_ hex: String) -> Data {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex,
              let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex),
              let byte = UInt8(hex[index ..< next], radix: 16) {
            bytes.append(byte)
            index = next
        }
        return Data(bytes)
    }

    /// The `ContentRef` naming one conflict text, carrying the same
    /// revision token the Conflict listed (contract § Reading a conflict:
    /// a read cannot mix two versions of a conflict).
    static func conflictRef(
        jobID: String, target: Jobs.ConflictTarget, role: Jobs.ConflictTextRole
    ) -> WikiAPIContentRef {
        .with { reference in
            reference.conflictText = .with { text in
                text.jobID = .with { $0.value = jobID }
                switch target {
                case .page(let pageID):
                    text.target = .with { $0.page = .with { $0.value = pageID } }
                case .index:
                    text.target = .with { $0.wikiIndex = .with { _ in } }
                }
                switch role {
                case .base: text.role = .base
                case .current: text.role = .current
                case .proposed: text.role = .proposed
                }
            }
        }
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
    /// The optional context oneof of `wiki.api.v1.ErrorDetail` (the offset
    /// a mismatched write reports, the job a submission conflict names,
    /// the state an action was not permitted in).
    public let context: Context?

    /// The contract's `ErrorDetail.context` oneof, in its three arms.
    public enum Context: Sendable {
        /// `upload_offset` — the committed offset a mismatched write reports.
        case uploadOffset(committedOffset: UInt64)
        /// `submission_conflict` — the job the existing submission holds.
        case submissionConflict(existingJobID: String)
        /// `not_permitted` — the state and the actions it permitted.
        case notPermitted(state: WikiAPIJobState, permitted: [WikiAPIJobAction])
    }

    public init(
        code: GRPCCore.RPCError.Code,
        reason: WikiAPIReason,
        message: String,
        retryable: Bool = false,
        context: Context? = nil
    ) {
        self.code = code
        self.reason = reason
        self.message = message
        self.retryable = retryable
        self.context = context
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
            switch context {
            case .uploadOffset(let committedOffset):
                $0.uploadOffset = .with { $0.committedOffset = committedOffset }
            case .submissionConflict(let existingJobID):
                $0.submissionConflict = .with {
                    $0.existingJobID = .with { $0.value = existingJobID }
                }
            case .notPermitted(let state, let permitted):
                $0.notPermitted = .with {
                    $0.state = state
                    $0.permitted = permitted
                }
            case nil:
                break
            }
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
