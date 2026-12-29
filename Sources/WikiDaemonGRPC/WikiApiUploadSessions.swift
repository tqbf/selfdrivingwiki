#if os(macOS)
import CryptoKit
import Foundation
import WikiFSTypes

/// The `wiki.api.v1` upload sessions (contract § Uploads,
/// plans/application-protocol-v1.md): a temporary, offset-based staging area
/// for one input, owned by one caller and one wiki. The semantics are the
/// contract's, not the app–daemon staged-payload store's: the digest is
/// verified at `FinishUpload` (not declared at begin), writes carry an
/// offset with replay detection, and a repeat `BeginUpload` under the same
/// `upload_request_id` and metadata returns the same unexpired upload.
///
/// State lives in memory (the daemon's staged-payload discipline); a daemon
/// restart discards unsealed uploads, and the contract's expiry answers
/// `REASON_UPLOAD_NOT_FOUND` for them afterwards. Records sweep inside the
/// same serial block that serves every operation — an unsealed upload
/// expires after ``uploadIdleExpiry`` of no writes, a sealed upload
/// ``sealedTTL`` after sealing.
///
/// `@unchecked Sendable` like `DaemonPayloadStagingStore`: every public
/// method enters the serial state queue exactly once (DispatchQueue.sync is
/// not reentrant — expiry sweeping runs INSIDE the same block, never nested).
// swiftlint:disable:next unchecked_sendable
public final class WikiApiUploadSessions: @unchecked Sendable {

    /// The contract's v1 defaults (plans/application-protocol-v1.md § Bounds
    /// and defaults). The provider advertises them through GetCapabilities.
    public static let uploadIdleExpiry: TimeInterval = 900
    public static let sealedTTL: TimeInterval = 600

    private struct Session {
        let id: String
        let caller: String
        let wikiID: String
        let requestID: String
        let displayName: String
        let mediaType: String
        let totalBytes: UInt64
        var bytes: Data
        /// Nil while writing; the verified hex digest once sealed.
        var sealedSHA256Hex: String?
        var expiresAt: Date
        var lastActivity: Date
    }

    private var sessions: [String: Session] = [:]
    /// The `upload_request_id` index per (caller, wiki) — the idempotency
    /// lookup of `BeginUpload`.
    private var byRequestID: [String: String] = [:]
    private let state = DispatchQueue(
        label: "com.selfdrivingwiki.wikid.wiki-api-upload-sessions")

    /// Injectable for tests (the default reads the wall clock and generates
    /// real ULIDs via the WikiFSTypes ULID, imported transitively).
    private let clock: @Sendable () -> Date
    private let makeID: @Sendable () -> String

    public init(
        clock: @escaping @Sendable () -> Date = { Date() },
        makeID: @escaping @Sendable () -> String = { ULID.generate() }
    ) {
        self.clock = clock
        self.makeID = makeID
    }

    // MARK: - Begin

    /// Begin (or resume) one upload. A repeat with the same
    /// `upload_request_id` and the same metadata returns the same unexpired
    /// upload; different metadata is `REASON_INVALID_REQUEST`. After the
    /// upload expires, the same `upload_request_id` creates a new upload.
    public func begin(
        caller: String, wikiID: String, uploadRequestID: String,
        displayName: String, mediaType: String, totalBytes: UInt64
    ) throws -> (uploadID: String, expiresAt: Date, maxChunkBytes: UInt32) {
        let now = clock()
        return try state.sync {
            // Sweep FIRST: after an upload expires or is discarded, the same
            // upload_request_id creates a new upload, so the index must not
            // answer with expired records.
            sweepExpiredLocked(now: now)
            let key = Self.requestKey(caller: caller, wikiID: wikiID, requestID: uploadRequestID)
            if let existingID = byRequestID[key], let existing = sessions[existingID] {
                guard existing.displayName == displayName,
                      existing.mediaType == mediaType,
                      existing.totalBytes == totalBytes else {
                    throw Self.metadataMismatch(uploadRequestID)
                }
                return (existing.id, existing.expiresAt, Self.maxChunkBytes)
            }
            let id = makeID()
            sessions[id] = Session(
                id: id, caller: caller, wikiID: wikiID, requestID: uploadRequestID,
                displayName: displayName, mediaType: mediaType, totalBytes: totalBytes,
                bytes: Data(), sealedSHA256Hex: nil,
                expiresAt: now.addingTimeInterval(Self.uploadIdleExpiry),
                lastActivity: now)
            byRequestID[key] = id
            return (id, now.addingTimeInterval(Self.uploadIdleExpiry), Self.maxChunkBytes)
        }
    }

    // MARK: - Write

    public struct WriteOutcome: Sendable {
        public let committedOffset: UInt64
        public let totalBytes: UInt64
        public let expiresAt: Date
    }

    /// Append `data` at `offset`. Empty `data` is a status read (`offset`
    /// ignored). A write whose whole byte range lies inside the committed
    /// prefix with equal bytes is a replay and succeeds; any other
    /// non-appending offset is `REASON_UPLOAD_OFFSET_MISMATCH` carrying
    /// `committed_offset`. A write that would pass `total_bytes` is
    /// `REASON_UPLOAD_SIZE_MISMATCH`.
    public func write(
        caller: String, wikiID: String, uploadID: String,
        offset: UInt64, data: Data
    ) throws -> WriteOutcome {
        let now = clock()
        return try state.sync {
            var session = try resolvedSession(
                caller: caller, wikiID: wikiID, id: uploadID, now: now)
            let status = WriteOutcome(
                committedOffset: UInt64(session.bytes.count),
                totalBytes: session.totalBytes,
                expiresAt: session.expiresAt)
            if data.isEmpty {
                // Status read: the offset is ignored, sealed included.
                return status
            }
            if session.sealedSHA256Hex != nil {
                // After sealing, a non-empty write is an invalid request.
                throw Self.sealedWrite(uploadID)
            }
            let committed = UInt64(session.bytes.count)
            if offset == committed {
                guard committed &+ UInt64(data.count) <= session.totalBytes else {
                    throw Self.sizeMismatch(
                        "the write would pass the upload's total \(session.totalBytes)")
                }
                session.bytes.append(data)
                session.lastActivity = now
                session.expiresAt = now.addingTimeInterval(Self.uploadIdleExpiry)
                sessions[uploadID] = session
                return WriteOutcome(
                    committedOffset: UInt64(session.bytes.count),
                    totalBytes: session.totalBytes,
                    expiresAt: session.expiresAt)
            }
            if offset < committed {
                // Replay: the whole range must lie inside the committed
                // prefix with byte-equal content; anything else is an
                // offset mismatch naming the committed offset.
                let start = Int(offset)
                let end = Int(offset &+ UInt64(data.count))
                if end <= session.bytes.count,
                   session.bytes.subdata(in: start ..< end) == data {
                    return status
                }
                throw Self.offsetMismatch(committed: committed)
            }
            throw Self.offsetMismatch(committed: committed)
        }
    }

    // MARK: - Finish

    public struct SealOutcome: Sendable {
        public let uploadID: String
        public let totalBytes: UInt64
        public let sha256: Data
        public let expiresAt: Date
    }

    /// Seal the upload: require the committed prefix to cover
    /// `total_bytes`, then verify the SHA-256. A digest mismatch discards
    /// the upload. A repeat with the same digest returns the same reply;
    /// a repeat with a different digest fails without discarding the
    /// sealed upload (it is already sealed — the mismatch is the caller's
    /// error, not a reason to destroy a good upload).
    public func finish(
        caller: String, wikiID: String, uploadID: String, sha256: Data
    ) throws -> SealOutcome {
        let now = clock()
        return try state.sync {
            var session = try resolvedSession(
                caller: caller, wikiID: wikiID, id: uploadID, now: now)
            guard UInt64(session.bytes.count) == session.totalBytes else {
                throw Self.sizeMismatch(
                    "committed \(session.bytes.count) of \(session.totalBytes) bytes")
            }
            let digest = SHA256.hash(data: session.bytes)
                .map { String(format: "%02x", $0) }.joined()
            let requested = sha256.map { String(format: "%02x", $0) }.joined()
            if let sealed = session.sealedSHA256Hex {
                guard sealed == requested else {
                    throw Self.digestMismatch(uploadID)
                }
                return SealOutcome(
                    uploadID: session.id, totalBytes: session.totalBytes,
                    sha256: sha256, expiresAt: session.expiresAt)
            }
            guard digest == requested else {
                // The contract: a digest mismatch discards the upload.
                discardLocked(session)
                throw Self.digestMismatch(uploadID)
            }
            session.sealedSHA256Hex = digest
            session.expiresAt = now.addingTimeInterval(Self.sealedTTL)
            sessions[uploadID] = session
            return SealOutcome(
                uploadID: session.id, totalBytes: session.totalBytes,
                sha256: sha256, expiresAt: session.expiresAt)
        }
    }

    // MARK: - Sealed bytes (job input)

    /// The verified bytes of one sealed upload — the SubmitJob input arm's
    /// read. Unknown, foreign, unsealed, or expired uploads throw the same
    /// typed failures the upload RPCs use; an unsealed upload is
    /// `REASON_UPLOAD_NOT_FINISHED`.
    public func sealedBytes(
        caller: String, wikiID: String, uploadID: String
    ) throws -> (bytes: Data, sha256: Data) {
        let now = clock()
        return try state.sync {
            let session = try resolvedSession(
                caller: caller, wikiID: wikiID, id: uploadID, now: now)
            guard let sealed = session.sealedSHA256Hex else {
                throw WikiApiFailure(
                    code: .failedPrecondition, reason: .uploadNotFinished,
                    message: "Upload \(uploadID) is not sealed")
            }
            return (session.bytes, Data(Array<UInt8>(hex: sealed)))
        }
    }

    // MARK: - Resolution-body consumption

    /// Consume one sealed upload as a conflict-resolution body (contract
    /// § Flow and guarantees rule 7): same caller and wiki, sealed,
    /// unexpired, digest matching, and not already consumed — one sealed
    /// upload backs exactly one resolution. Every check runs BEFORE the
    /// consume, so a losing resolution (wrong digest, unsealed, expired)
    /// consumes nothing; a successful consume discards the record, so every
    /// later read of the upload — a second resolution or a submission
    /// (§ Uploads: usable "until a conflict resolution consumes it") —
    /// answers `REASON_UPLOAD_NOT_FOUND`, an expired one
    /// `REASON_UPLOAD_EXPIRED` (§ Outcomes).
    public func consumeSealedBytes(
        caller: String, wikiID: String, uploadID: String, expectedSHA256: Data
    ) throws -> (bytes: Data, sha256: Data) {
        let now = clock()
        return try state.sync {
            let session = try resolvedSession(
                caller: caller, wikiID: wikiID, id: uploadID, now: now)
            guard let sealed = session.sealedSHA256Hex else {
                throw WikiApiFailure(
                    code: .failedPrecondition, reason: .uploadNotFinished,
                    message: "Upload \(uploadID) is not sealed")
            }
            let requested = expectedSHA256.map { String(format: "%02x", $0) }.joined()
            guard sealed == requested else {
                throw Self.digestMismatch(uploadID)
            }
            // The commit's consume: the upload ceases to exist for every
            // later use.
            discardLocked(session)
            return (session.bytes, Data(Array<UInt8>(hex: sealed)))
        }
    }

    // MARK: - Internals

    /// Resolve the caller-and-wiki-owned session for one id, throwing the
    /// contract's typed failures: an upload of another caller or wiki is
    /// `REASON_UPLOAD_NOT_FOUND` (the probing rule, never a permission
    /// error), an expired upload `REASON_UPLOAD_EXPIRED` (and it is
    /// discarded here, before the general sweep could erase the evidence).
    private func resolvedSession(
        caller: String, wikiID: String, id: String, now: Date
    ) throws -> Session {
        guard let session = sessions[id] else {
            throw Self.uploadNotFound(id)
        }
        guard session.caller == caller, session.wikiID == wikiID else {
            throw Self.uploadNotFound(id)
        }
        if session.expiresAt <= now {
            discardLocked(session)
            throw Self.expired(id)
        }
        return session
    }

    private func discardLocked(_ session: Session) {
        sessions[session.id] = nil
        let key = Self.requestKey(
            caller: session.caller, wikiID: session.wikiID, requestID: session.requestID)
        if byRequestID[key] == session.id { byRequestID[key] = nil }
    }

    /// Expire records inside the caller's serial block. Unsealed uploads
    /// expire after idle time; sealed uploads expire at their fixed seal
    /// time, whether or not a job has accepted them (the contract's rule —
    /// an accepted job owns its bytes durably through the ledger path, so
    /// expiry never reaches it).
    private func sweepExpiredLocked(now: Date) {
        for session in sessions.values where session.expiresAt <= now {
            discardLocked(session)
        }
    }

    private static func requestKey(caller: String, wikiID: String, requestID: String) -> String {
        "\(caller)\u{1F}\(wikiID)\u{1F}\(requestID)"
    }

    private static let maxChunkBytes: UInt32 = 1024 * 1024

    // MARK: Typed failures (one WikiAPIErrorDetail each, D6)

    static func uploadNotFound(_ id: String) -> WikiApiFailure {
        .notFound(reason: .uploadNotFound, message: "No upload \(id) for this caller and wiki")
    }

    static func expired(_ id: String) -> WikiApiFailure {
        WikiApiFailure(
            code: .failedPrecondition, reason: .uploadExpired,
            message: "Upload \(id) has expired")
    }

    static func offsetMismatch(committed: UInt64) -> WikiApiFailure {
        WikiApiFailure(
            code: .failedPrecondition, reason: .uploadOffsetMismatch,
            message: "Write offset does not match the committed prefix",
            context: .uploadOffset(committedOffset: committed))
    }

    static func sizeMismatch(_ why: String) -> WikiApiFailure {
        WikiApiFailure(
            code: .failedPrecondition, reason: .uploadSizeMismatch,
            message: "Upload size mismatch: \(why)")
    }

    static func digestMismatch(_ id: String) -> WikiApiFailure {
        WikiApiFailure(
            code: .failedPrecondition, reason: .uploadDigestMismatch,
            message: "The SHA-256 does not match the stored bytes of upload \(id)")
    }

    static func sealedWrite(_ id: String) -> WikiApiFailure {
        WikiApiFailure(
            code: .invalidArgument, reason: .invalidRequest,
            message: "Upload \(id) is sealed; writes are no longer accepted")
    }

    static func metadataMismatch(_ requestID: String) -> WikiApiFailure {
        WikiApiFailure(
            code: .invalidArgument, reason: .invalidRequest,
            message: "upload_request_id \(requestID) names an upload with different metadata")
    }
}

/// Hex helpers for the 32-byte SHA-256 boundary values.
extension Array where Element == UInt8 {
    init(hex: String) {
        self.init()
        var index = hex.startIndex
        while index < hex.endIndex, let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex) {
            guard let byte = UInt8(hex[index ..< next], radix: 16) else { break }
            append(byte)
            index = next
        }
    }
}
#endif
