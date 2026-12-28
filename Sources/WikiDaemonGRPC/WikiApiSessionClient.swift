#if os(macOS)
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import WikiAPIContract
import WikiAPIGRPC
import WikiFSTypes

/// The typed `wiki.api.v1` session client for the app (decision D4 of
/// `plans/single-application-api.md`: when both contracts have an
/// operation, the app uses `wiki.api.v1`).
///
/// The client shares ONE socket connection and ONE session bearer with the
/// app–daemon session client it is built on: the same `GRPCClient` the
/// `AppDaemonSessionClient` runs (no second transport, no second
/// connection loop), and the same bearer hex — the daemon's `WikiApi`
/// provider authenticates that bearer through the one `SessionAuthorizer`
/// (decision D10). Its lifetime is the session's lifetime: closing the
/// session client tears down the shared connection for both surfaces.
///
/// Failures surface as `AppDaemonFailure` — the app's existing typed
/// vocabulary — mapped from the contract's single `wiki.api.v1
/// ErrorDetail` (decision D6: never the app–daemon `ErrorDetails`).
// `stub` is immutable after init; the session owns the mutable session
// state under its own lock.
// swiftlint:disable:next unchecked_sendable
public final class WikiApiSessionClient: @unchecked Sendable {

    /// Explicit per-call deadlines (the same rule the app–daemon client
    /// applies: every unary call carries one).
    public enum Deadlines {
        public static let unary: Duration = .seconds(30)
    }

    private let session: AppDaemonSessionClient
    private let stub: WikiAPIWikiApi.Client<HTTP2ClientTransport.Posix>

    /// Build on an already-bootstrapped (or bootstrapping) app–daemon
    /// session client. Workload calls fail unauthenticated until the
    /// session's own `bootstrap()` has published the bearer.
    public init(session: AppDaemonSessionClient) {
        self.session = session
        self.stub = WikiAPIWikiApi.Client(wrapping: session.sharedConnection)
    }

    /// The `wiki.api.v1` capabilities reply.
    ///
    /// NOT yet used for session bootstrap: the app binds its credential to
    /// the daemon instance id the app–daemon `GetCapabilitiesReply`
    /// carries, and where that binding moves after adoption is still
    /// deferred (plans/single-application-api.md). This method exists so
    /// the adoption slice that moves the binding only has to re-route.
    public func getCapabilities() async throws -> WikiAPIGetCapabilitiesReply {
        try await unary(WikiAPIGetCapabilitiesRequest()) { request, options in
            try await self.stub.getCapabilities(request: request, options: options)
        }
    }

    /// The wiki registry, MRU-ordered, one page. The served registry fits
    /// one page, so an absent `nextPageCursor` is the end of the listing.
    public func listWikis(pageCursor: String? = nil) async throws -> WikiAPIListWikisReply {
        try await unary(WikiAPIListWikisRequest.with { request in
            if let pageCursor { request.pageCursor = pageCursor }
        }) { request, options in
            try await self.stub.listWikis(request: request, options: options)
        }
    }

    /// One wiki page's metadata and its content reference (the body reads
    /// through ``readContent``).
    public func getPage(wikiID: WikiID, pageID: PageID) async throws -> WikiAPIGetPageReply {
        do {
            return try await unary(WikiAPIGetPageRequest.with { request in
                request.wikiID = .with { $0.value = wikiID.rawValue }
                request.pageID = .with { $0.value = pageID.rawValue }
            }) { request, options in
                try await self.stub.getPage(request: request, options: options)
            }
        } catch let failure as AppDaemonFailure where failure.code == .pageNotFound {
            // The same typed surface the app–daemon GetPage path produced:
            // an absent page carries the store executor's identifier
            // context, built from the id THIS call asked for.
            throw AppDaemonFailure(storeError: .notFound(pageID.rawValue))
        }
    }

    /// One page listing: summary rows plus the continuation cursor. The
    /// `sort_by` maps onto the store read's order (unspecified serves the
    /// server default, last updated first).
    public func listPages(
        wikiID: WikiID, pageCursor: String? = nil,
        sortBy: WikiAPIPageSortBy = .unspecified
    ) async throws -> WikiAPIListPagesReply {
        try await unary(WikiAPIListPagesRequest.with { request in
            request.wikiID = .with { $0.value = wikiID.rawValue }
            if let pageCursor { request.pageCursor = pageCursor }
            request.sortBy = sortBy
        }) { request, options in
            try await self.stub.listPages(request: request, options: options)
        }
    }

    /// One ingested source's stored record.
    public func getSource(wikiID: WikiID, sourceID: SourceID) async throws -> WikiAPIGetSourceReply {
        do {
            return try await unary(WikiAPIGetSourceRequest.with { request in
                request.wikiID = .with { $0.value = wikiID.rawValue }
                request.sourceID = .with { $0.value = sourceID.rawValue }
            }) { request, options in
                try await self.stub.getSource(request: request, options: options)
            }
        } catch let failure as AppDaemonFailure where failure.code == .sourceNotFound {
            // Same identifier context the app–daemon source reads produce.
            throw AppDaemonFailure(storeError: .sourceNotFound(sourceID.rawValue))
        }
    }

    /// The only way to read stored content: a bounded read of one content
    /// reference. `offset` may equal the text's size (empty data); `limit`
    /// must be 1 to the server's `max_read_bytes` (2 MiB on this daemon).
    public func readContent(
        wikiID: WikiID, reference: WikiAPIContentRef.OneOf_Reference,
        offset: UInt64, limit: UInt32
    ) async throws -> WikiAPIReadContentReply {
        try await unary(WikiAPIReadContentRequest.with { request in
            request.wikiID = .with { $0.value = wikiID.rawValue }
            request.reference = .with { $0.reference = reference }
            request.offset = offset
            request.limit = limit
        }) { request, options in
            try await self.stub.readContent(request: request, options: options)
        }
    }

    // MARK: - Job operations (the app's enqueue/cancel/retry adoption,
    // decisions D4/D7 of plans/single-application-api.md)

    /// Submit one import job. The caller builds the request (the queue
    /// command client maps the app's `QueueItemRequest` onto it, additive
    /// import options included); this method carries the wire call and the
    /// contract's error-detail mapping.
    public func submitJob(_ request: WikiAPISubmitJobRequest) async throws -> WikiAPISubmitJobReply {
        try await unary(request) { request, options in
            try await self.stub.submitJob(request: request, options: options)
        }
    }

    /// One job's current record.
    public func getJob(wikiID: WikiID, jobID: JobID) async throws -> WikiAPIGetJobReply {
        try await unary(WikiAPIGetJobRequest.with { request in
            request.wikiID = .with { $0.value = wikiID.rawValue }
            request.jobID = .with { $0.value = jobID.rawValue }
        }) { request, options in
            try await self.stub.getJob(request: request, options: options)
        }
    }

    /// Cancel one job. Always safe per the contract: a cancel on a finished
    /// job returns that finished state and is not an error.
    public func cancelJob(wikiID: WikiID, jobID: JobID) async throws -> WikiAPICancelJobReply {
        try await unary(WikiAPICancelJobRequest.with { request in
            request.wikiID = .with { $0.value = wikiID.rawValue }
            request.jobID = .with { $0.value = jobID.rawValue }
        }) { request, options in
            try await self.stub.cancelJob(request: request, options: options)
        }
    }

    /// Retry one failed job. The contract's Retry rule: this creates a NEW
    /// job whose `retry_of.original_job_id` names the failed job — a
    /// retried import appears as a new queue item, not the same item
    /// re-queued. `submissionID` is the caller's idempotency key for THIS
    /// retry.
    public func retryJob(
        wikiID: WikiID, jobID: JobID, submissionID: SubmissionID
    ) async throws -> WikiAPIRetryJobReply {
        try await unary(WikiAPIRetryJobRequest.with { request in
            request.wikiID = .with { $0.value = wikiID.rawValue }
            request.jobID = .with { $0.value = jobID.rawValue }
            request.submissionID = .with { $0.value = submissionID.rawValue }
        }) { request, options in
            try await self.stub.retryJob(request: request, options: options)
        }
    }

    // MARK: - Internals

    private func unary<Request: Sendable, Reply>(
        _ message: Request,
        call: (ClientRequest<Request>, CallOptions) async throws -> Reply
    ) async throws -> Reply {
        let bearer = try session.sessionBearer()
        var options = CallOptions.defaults
        options.timeout = Deadlines.unary
        options.maxResponseMessageBytes = AppDaemonSessionClient.maxMessageBytes
        do {
            return try await call(
                ClientRequest(
                    message: message,
                    metadata: AppDaemonSessionClient.authorization(bearer)),
                options)
        } catch {
            throw Self.typed(error)
        }
    }

    /// Convert a transport/framework error into the app's typed failure
    /// vocabulary, decoding the contract's single `WikiAPIErrorDetail`
    /// when the peer packed one (D6). Undecodable or unknown details fall
    /// back to the same conservative bare-status mapping the app–daemon
    /// client uses — an unknown family never maps to a guessed one.
    static func typed(_ error: any Error) -> any Error {
        if let rpcError = error as? RPCError {
            return failure(from: rpcError)
        }
        if error is AppDaemonFailure || error is CancellationError {
            return error
        }
        return AppDaemonFailure(
            code: .unavailable, message: "Transport failure: \(error)", retryable: true)
    }

    private static func failure(from rpcError: RPCError) -> AppDaemonFailure {
        // Undecodable status details (older peer, transport-synthesized
        // error) fall through to the conservative bare-status mapping —
        // that fallback IS the documented handling, so try? is the
        // intended control flow here (mirrors
        // AppDaemonFailure.error(from:)).
        // swiftlint:disable:next silent_try_optional
        if let status = try? rpcError.unpackGoogleRPCStatus() {
            for detail in status.details {
                if let any = detail.any,
                   // A detail we cannot unpack (unknown type) is skipped;
                   // the loop continues to the conservative map.
                   // swiftlint:disable:next silent_try_optional
                   let decoded = try? WikiAPIErrorDetail(unpackingAny: any),
                   decoded.version == WikiApiFailure.errorDetailVersion {
                    return failure(detail: decoded, rpcError: rpcError)
                }
            }
        }
        return AppDaemonFailure.error(from: rpcError)
    }

    private static func failure(
        detail: WikiAPIErrorDetail, rpcError: RPCError
    ) -> AppDaemonFailure {
        let instanceID = detail.serverInstanceID.isEmpty ? nil : detail.serverInstanceID
        func failure(
            _ code: AppDaemonFailure.Code, retryable: Bool? = nil
        ) -> AppDaemonFailure {
            AppDaemonFailure(
                code: code,
                message: detail.message.isEmpty ? rpcError.message : detail.message,
                retryable: retryable,
                daemonInstanceID: instanceID)
        }
        switch detail.reason {
        case .wikiNotFound: return failure(.wikiNotFound)
        case .pageNotFound: return failure(.pageNotFound)
        case .sourceNotFound: return failure(.sourceNotFound)
        // Three version-not-found families share this reason on the public
        // wire (source content version, source Markdown version, processed
        // Markdown); the app–daemon vocabulary separates them by typed
        // context this detail does not carry, so the mapping stays
        // conservative instead of guessing one family.
        case .contentNotFound: return failure(.storeUnexpected)
        case .invalidRequest: return failure(.invalidRequest)
        case .unauthenticated: return failure(.unauthenticated)
        case .capabilityMismatch: return failure(.capabilityMismatch)
        case .resyncRequired: return failure(.resyncRequired)
        case .tooLarge: return failure(.resourceExhausted)
        case .deadlineExceeded: return failure(.deadlineExceeded)
        case .unavailable: return failure(.unavailable, retryable: true)
        // The app–daemon vocabulary has no unimplemented code; the bare
        // status fallback maps unknown codes to .unavailable too.
        case .notImplemented: return failure(.unavailable)
        // Uploads/jobs reasons (this client serves reads) and unknown
        // numeric values never map to a guessed family.
        case .unspecified, .permissionDenied, .jobNotFound, .uploadNotFound,
             .submissionConflict, .uploadOffsetMismatch, .uploadNotFinished,
             .uploadExpired, .uploadSizeMismatch, .uploadDigestMismatch,
             .conflictChanged, .actionNotPermitted, .UNRECOGNIZED:
            return failure(.unavailable)
        }
    }
}
#endif
