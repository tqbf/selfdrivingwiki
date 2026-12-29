#if os(macOS)
import CryptoKit
import Foundation
import SwiftProtobuf
import WikiDaemonContract
import WikiDaemonGRPCContract

extension GRPCStoreMapping {
    public static func getPageReply(
        _ result: Data, readBody: (DaemonPayloadHandle) throws -> Data
    ) throws -> AppDaemonGetPageReply {
        try getPageReplyWithHeadVersion(result, readBody: readBody).reply
    }

    /// `getPageReply` plus the head version id the ONE store read resolved
    /// (carried on the reply DTO). `GetPage` publishes the metadata and that
    /// id together — both from the same snapshot — so consumers pin the body
    /// read with the pair and never re-read the head afterwards. nil = the
    /// page has no versions (the documented absence signal).
    public static func getPageReplyWithHeadVersion(
        _ result: Data, readBody: (DaemonPayloadHandle) throws -> Data
    ) throws -> (reply: AppDaemonGetPageReply, headVersionID: String?) {
        let dto: DaemonGetPageReply
        do {
            dto = try JSONDecoder().decode(DaemonGetPageReply.self, from: result)
        } catch {
            throw AppDaemonFailure(code: .storeUnexpected, message: "Could not decode GetPage reply")
        }
        let bytes = try readBody(dto.body)
        guard bytes.count == dto.bodyByteCount, bytes.count == dto.body.declaredByteCount,
              AppDaemonSessionClient.hex(Array(SHA256.hash(data: bytes))) == dto.body.sha256Hex,
              let body = String(data: bytes, encoding: .utf8) else {
            throw AppDaemonFailure(code: .storeUnexpected, message: "Invalid staged page body")
        }
        let reply: AppDaemonGetPageReply = .with {
            $0.page = .with {
                $0.pageID.value = dto.page.id
                $0.title = dto.page.title
                $0.body = body
                $0.slug = dto.page.slug
                $0.version = Int64(dto.page.version)
                if let author = dto.page.createdBy { $0.createdBy = author }
                if let editor = dto.page.lastEditedBy { $0.lastEditedBy = editor }
                $0.bodyHandle.id = Data(dto.body.id.utf8)
                $0.createdAt = Google_Protobuf_Timestamp(date: dto.page.createdAt)
                $0.updatedAt = Google_Protobuf_Timestamp(date: dto.page.updatedAt)
            }
        }
        return (reply, dto.headVersionID)
    }

    public static func listPagesReply(_ result: Data) throws -> AppDaemonListPagesReply {
        let dto: DaemonListPagesReply
        do {
            dto = try JSONDecoder().decode(DaemonListPagesReply.self, from: result)
        } catch {
            throw AppDaemonFailure(code: .storeUnexpected, message: "Could not decode ListPages reply")
        }
        return .with {
            $0.pages = dto.pages.map { page in
                .with {
                    $0.pageID.value = page.id
                    $0.title = page.title
                    $0.createdAt = Google_Protobuf_Timestamp(date: page.createdAt)
                    $0.updatedAt = Google_Protobuf_Timestamp(date: page.updatedAt)
                }
            }
            if let token = dto.cursor.pageToken { $0.nextPageToken = token }
        }
    }

    public static func upsertPageReply(_ result: Data) throws -> AppDaemonUpsertPageReply {
        let dto: DaemonUpsertPageReply
        do {
            dto = try JSONDecoder().decode(DaemonUpsertPageReply.self, from: result)
        } catch {
            throw AppDaemonFailure(code: .storeUnexpected, message: "Could not decode UpsertPage reply")
        }
        return .with {
            $0.pageID.value = dto.result.id
            $0.outcome = .with {
                $0.stamp.requestID = Data(dto.outcome.stamp.requestID.utf8)
                $0.stamp.expectedEpoch = dto.outcome.stamp.expectedEpoch
                switch dto.outcome.status {
                case .committed: $0.status = .committed
                case .joined: $0.status = .joined
                case .outcomeUnknown: $0.status = .outcomeUnknown
                }
            }
            $0.didCreate = dto.result.didCreate
            if let event = dto.event { $0.event = blobEvent(event) }
        }
    }
}
#endif
