import Foundation

// MARK: - Job identifiers

// The job-ledger identifier types (single-application-api, decision D7)
// live in `WikiFSTypes` — the same leaf module as `QueueItemID` — so every
// layer that touches a job id keeps the typed namespace: the WikiFSCore
// ledger records, the daemon's job operations, and the app's
// `wiki.api.v1` session client (which cannot depend on WikiFSCore).

/// Stable identifier for one `JobRecord` — the durable ledger row for one
/// accepted submission's import work (plans/single-application-api.md,
/// decision D7). A queue item is execution detail under a `JobID`.
///
/// Typing it (rather than a bare `String`) means a typo cannot silently cross
/// wire a job id against every other id namespace the daemon carries (queue
/// item ids, page ids, wiki ids). Mirrors the `QueueItemID` template.
public struct JobID: Hashable, Codable, RawRepresentable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }
}

extension JobID: Identifiable {
    public var id: String { rawValue }
}

/// The caller half of a submission's idempotency key — the principal that
/// submitted the job, as the transport boundary resolved it.
public struct CallerID: Hashable, Codable, RawRepresentable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }
}

/// The client-generated half of a submission's idempotency key. The same
/// `(caller, wiki, submission)` key with the same recorded command returns
/// the same job; the key is the durable form of `wiki.api.v1`'s
/// `SubmissionId`.
public struct SubmissionID: Hashable, Codable, RawRepresentable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }
}
