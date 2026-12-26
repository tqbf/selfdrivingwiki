#if os(macOS)
import Foundation
import GRPCCore
import WikiAPIContract
import WikiAPIGRPC

// The upload seams of `wiki.api.v1` (contract § Uploads). The provider owns
// the declared bounds and failure typing; the seam owns the staged bytes.
// The default factory wires ``WikiApiUploadSessions``, whose semantics ARE
// the contract's — so the socket mount and the application-server mount (D3)
// share one implementation, and tests can drive the real one.

extension WikiApiServiceProvider {

    public struct Uploads: Sendable {
        public struct BeginCommand: Sendable {
            public let caller: JobCaller
            public let wikiID: String
            public let uploadRequestID: String
            public let displayName: String
            public let mediaType: String
            public let totalBytes: UInt64

            public init(
                caller: JobCaller, wikiID: String, uploadRequestID: String,
                displayName: String, mediaType: String, totalBytes: UInt64
            ) {
                self.caller = caller
                self.wikiID = wikiID
                self.uploadRequestID = uploadRequestID
                self.displayName = displayName
                self.mediaType = mediaType
                self.totalBytes = totalBytes
            }
        }

        public struct BeginResult: Sendable {
            public let uploadID: String
            public let expiresAt: Date
            public let maxChunkBytes: UInt32

            public init(uploadID: String, expiresAt: Date, maxChunkBytes: UInt32) {
                self.uploadID = uploadID
                self.expiresAt = expiresAt
                self.maxChunkBytes = maxChunkBytes
            }
        }

        public struct WriteCommand: Sendable {
            public let caller: JobCaller
            public let wikiID: String
            public let uploadID: String
            public let offset: UInt64
            /// Empty data is a status read, never a byte append.
            public let data: Data

            public init(
                caller: JobCaller, wikiID: String, uploadID: String,
                offset: UInt64, data: Data
            ) {
                self.caller = caller
                self.wikiID = wikiID
                self.uploadID = uploadID
                self.offset = offset
                self.data = data
            }
        }

        public struct WriteResult: Sendable {
            public let committedOffset: UInt64
            public let totalBytes: UInt64
            public let expiresAt: Date

            public init(committedOffset: UInt64, totalBytes: UInt64, expiresAt: Date) {
                self.committedOffset = committedOffset
                self.totalBytes = totalBytes
                self.expiresAt = expiresAt
            }
        }

        public struct FinishCommand: Sendable {
            public let caller: JobCaller
            public let wikiID: String
            public let uploadID: String
            /// The SHA-256 of the whole content, 32 bytes.
            public let sha256: Data

            public init(
                caller: JobCaller, wikiID: String, uploadID: String, sha256: Data
            ) {
                self.caller = caller
                self.wikiID = wikiID
                self.uploadID = uploadID
                self.sha256 = sha256
            }
        }

        public struct FinishResult: Sendable {
            public let uploadID: String
            public let totalBytes: UInt64
            public let sha256: Data
            public let expiresAt: Date

            public init(
                uploadID: String, totalBytes: UInt64, sha256: Data, expiresAt: Date
            ) {
                self.uploadID = uploadID
                self.totalBytes = totalBytes
                self.sha256 = sha256
                self.expiresAt = expiresAt
            }
        }

        public var begin:
            @Sendable (DaemonSessionStore.SessionContext, BeginCommand) async throws
                -> BeginResult
        public var write:
            @Sendable (DaemonSessionStore.SessionContext, WriteCommand) async throws
                -> WriteResult
        public var finish:
            @Sendable (DaemonSessionStore.SessionContext, FinishCommand) async throws
                -> FinishResult

        public init(
            begin: @escaping @Sendable (DaemonSessionStore.SessionContext, BeginCommand) async throws
                -> BeginResult,
            write: @escaping @Sendable (DaemonSessionStore.SessionContext, WriteCommand) async throws
                -> WriteResult,
            finish: @escaping @Sendable (DaemonSessionStore.SessionContext, FinishCommand) async throws
                -> FinishResult
        ) {
            self.begin = begin
            self.write = write
            self.finish = finish
        }

        /// The unwired default (the mount failed to supply a store).
        public static func unwired(_ operation: String) -> Uploads {
            let failure = WikiApiFailure(
                code: .unavailable, reason: .unavailable,
                message: "\(operation) is not wired", retryable: true)
            return Uploads(
                begin: { _, _ in throw failure },
                write: { _, _ in throw failure },
                finish: { _, _ in throw failure })
        }

        /// Wire the seam to a real ``WikiApiUploadSessions`` — the shared
        /// implementation the socket mount and the application-server mount
        /// both use (D3).
        public static func sessions(_ sessions: WikiApiUploadSessions) -> Uploads {
            Uploads(
                begin: { _, command in
                    let result = try sessions.begin(
                        caller: command.caller.login, wikiID: command.wikiID,
                        uploadRequestID: command.uploadRequestID,
                        displayName: command.displayName, mediaType: command.mediaType,
                        totalBytes: command.totalBytes)
                    return BeginResult(
                        uploadID: result.uploadID, expiresAt: result.expiresAt,
                        maxChunkBytes: result.maxChunkBytes)
                },
                write: { _, command in
                    let result = try sessions.write(
                        caller: command.caller.login, wikiID: command.wikiID,
                        uploadID: command.uploadID, offset: command.offset,
                        data: command.data)
                    return WriteResult(
                        committedOffset: result.committedOffset,
                        totalBytes: result.totalBytes, expiresAt: result.expiresAt)
                },
                finish: { _, command in
                    let result = try sessions.finish(
                        caller: command.caller.login, wikiID: command.wikiID,
                        uploadID: command.uploadID, sha256: command.sha256)
                    return FinishResult(
                        uploadID: result.uploadID, totalBytes: result.totalBytes,
                        sha256: result.sha256, expiresAt: result.expiresAt)
                })
        }
    }
}
#endif
