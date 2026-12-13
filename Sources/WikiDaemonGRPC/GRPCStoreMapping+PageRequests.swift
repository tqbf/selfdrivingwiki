#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiDaemonGRPCContract

extension GRPCStoreMapping {
    public static func getPageRequest(_ request: AppDaemonGetPageRequest) throws -> (wikiID: String, payload: Data) {
        let wikiID = try stagingWikiID(request.wikiID, present: request.hasWikiID)
        let id = try dedicatedPageID(request.pageID, present: request.hasPageID)
        return (wikiID, try encodeLegacyRequest(DaemonGetPageRequest(id: id)))
    }

    public static func listPagesRequest(_ request: AppDaemonListPagesRequest) throws -> (wikiID: String, payload: Data) {
        let wikiID = try stagingWikiID(request.wikiID, present: request.hasWikiID)
        let sort: DaemonPageSortOrder
        switch request.sortOrder {
        case .unspecified, .updatedAt: sort = .lastUpdated
        case .title: sort = .titleAZ
        case .createdAt: sort = .newestFirst
        case .UNRECOGNIZED:
            throw AppDaemonFailure(code: .invalidRequest, message: "Unknown page sort order")
        }
        // The legacy executor uses a fixed encoded-byte budget. Its only
        // pagination input is the optional pageToken beside the list DTO.
        let dto = DaemonListPagesRequest(sortBy: sort)
        let payload = ListPagesPayload(
            sortBy: dto.sortBy, pageToken: request.hasContinuationToken ? request.continuationToken : nil)
        return (wikiID, try encodeLegacyRequest(payload))
    }

    public static func upsertPageRequest(
        _ request: AppDaemonUpsertPageRequest, requestID: String, epoch: UInt64,
        resolveBody: (String) throws -> DaemonPayloadHandle,
        stageBody: (Data) throws -> DaemonPayloadHandle
    ) throws -> (wikiID: String, stamp: DaemonMutationStamp, payload: Data) {
        let wikiID = try stagingWikiID(request.wikiID, present: request.hasWikiID)
        let requestID = request.hasStamp ? String(decoding: request.stamp.requestID, as: UTF8.self) : requestID
        let epoch = request.hasStamp ? request.stamp.expectedEpoch : epoch
        guard isCanonicalMutationRequestID(wikiID), isCanonicalMutationRequestID(requestID) else {
            throw AppDaemonFailure(code: .invalidRequest, message: "Invalid upsert wiki or request ID")
        }
        var target = request.hasTarget ? try dedicatedPageID(request.target, present: true) : nil
        let expectation: DaemonPageWriteExpectation
        switch request.expectation {
        case .unrestricted?: expectation = .unrestricted
        case .expectedAbsent?: expectation = .expectedAbsence
        case .expectedHead(let head)?:
            let id = try dedicatedPageID(head.pageID, present: head.hasPageID)
            guard (target == nil || target == id), isCanonicalMutationRequestID(head.expectedVersionID) else {
                throw AppDaemonFailure(code: .invalidRequest, message: "Invalid expected page head")
            }
            target = id
            expectation = .expectedHead(versionID: head.expectedVersionID)
        case nil:
            throw AppDaemonFailure(code: .invalidRequest, message: "UpsertPage carries no expectation")
        }
        guard String(data: request.body, encoding: .utf8) != nil else {
            throw AppDaemonFailure(code: .invalidRequest, message: "Page body must be UTF-8")
        }
        let body: DaemonPayloadHandle?
        if request.hasBodyHandle {
            guard request.body.isEmpty,
                  let handleID = String(data: request.bodyHandle.id, encoding: .utf8), !handleID.isEmpty else {
                throw AppDaemonFailure(code: .invalidRequest, message: "Invalid or ambiguous page body handle")
            }
            body = try resolveBody(handleID)
        } else {
            body = request.body.isEmpty ? nil : try stageBody(request.body)
        }
        let dto = DaemonUpsertPageRequest(
            pageID: target, title: request.title, rawBody: body, expectation: expectation,
            author: request.author.isEmpty ? nil : request.author,
            provenance: try request.provenance.map(blobPageSource))
        return (wikiID, DaemonMutationStamp(requestID: requestID, expectedEpoch: epoch), try encodeLegacyRequest(dto))
    }

    private static func dedicatedPageID(_ id: AppDaemonPageId, present: Bool) throws -> String {
        guard present, isCanonicalMutationRequestID(id.value) else {
            throw AppDaemonFailure(code: .invalidRequest, message: "Missing or invalid page ID")
        }
        return id.value
    }

    private struct ListPagesPayload: Encodable {
        let sortBy: DaemonPageSortOrder
        let pageToken: String?
    }
}
#endif
