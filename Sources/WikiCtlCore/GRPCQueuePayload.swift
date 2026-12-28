#if os(macOS)
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiFSCore
import WikiFSTypes

public enum GRPCQueuePayload {
    public static func encodeKind(_ kind: QueueKind) -> AppDaemonQueueWorkKind {
        switch kind {
        case .ingestion: .ingestion
        case .transcription: .transcription
        case .extraction: .extraction
        }
    }

    public static func decodeKind(_ kind: AppDaemonQueueWorkKind) throws -> QueueKind {
        switch kind {
        case .ingestion: .ingestion
        case .transcription: .transcription
        case .extraction: .extraction
        case .unspecified, .UNRECOGNIZED:
            throw AppDaemonFailure(code: .invalidRequest, message: "Missing or invalid queue work kind")
        }
    }

    /// The canonical queue lane a lane-control RPC (`PauseQueue` /
    /// `ResumeQueue` / `HaltQueue`) targets. The full work kind names the
    /// extraction lane directly; the legacy transcription value also targets
    /// the extraction lane because the lanes merged (`QueueKind.canonical`).
    public static func decodeLaneKind(_ kind: AppDaemonQueueWorkKind) throws -> QueueKind {
        switch kind {
        case .ingestion: .ingestion
        case .transcription, .extraction: .extraction
        case .unspecified, .UNRECOGNIZED:
            throw AppDaemonFailure(code: .invalidRequest, message: "Missing or invalid queue lane kind")
        }
    }

    public static func encode(_ payload: QueueItemPayload) -> AppDaemonQueueItemPayload {
        .with { wire in
            wire.sourceIds = payload.sourceIDs.map { id in .with { $0.value = id.rawValue } }
            if let routing = payload.stageRouting { wire.stageRouting.entries = routing }
            if let itemID = payload.chainedItemID { wire.chainedItemID.value = itemID.rawValue }
            if let pages = payload.lintPageIDs {
                wire.lintSelection.pageIds = pages.map { id in .with { $0.value = id.rawValue } }
            }
            if let names = payload.recordedNames { wire.recordedNames.entries = names }
            if let session = payload.acpSessionId { wire.acpSessionID.value = session.rawValue }
            if let intent = payload.transcriptionIntent {
                wire.transcriptionIntent = switch intent {
                case .captions: .captions
                case .onDeviceSpeech: .onDeviceSpeech
                }
            }
            if let intent = payload.workloadIntent {
                wire.workloadIntent = switch intent {
                case .importConversion: .importConversion
                case .refreshSource: .refreshSource
                }
            }
        }
    }

    public static func decode(_ wire: AppDaemonQueueItemPayload) throws -> QueueItemPayload {
        let transcription: QueueItemPayload.TranscriptionIntent?
        if wire.hasTranscriptionIntent {
            switch wire.transcriptionIntent {
            case .captions: transcription = .captions
            case .onDeviceSpeech: transcription = .onDeviceSpeech
            case .unspecified, .UNRECOGNIZED:
                throw AppDaemonFailure(code: .invalidRequest, message: "Invalid transcription intent")
            }
        } else { transcription = nil }
        let workload: QueueItemPayload.WorkloadIntent?
        if wire.hasWorkloadIntent {
            switch wire.workloadIntent {
            case .importConversion: workload = .importConversion
            case .refreshSource: workload = .refreshSource
            case .unspecified, .UNRECOGNIZED:
                throw AppDaemonFailure(code: .invalidRequest, message: "Invalid workload intent")
            }
        } else { workload = nil }
        let chainedID = wire.hasChainedItemID
            ? try GRPCStoreMapping.queueItemID(wire.chainedItemID, present: true, operation: "QueueItemPayload")
            : nil
        return try QueueItemPayload(
            sourceIDs: wire.sourceIds.map(GRPCStoreMapping.queueSourceID),
            stageRouting: wire.hasStageRouting ? wire.stageRouting.entries : nil,
            chainedItemID: chainedID,
            lintPageIDs: wire.hasLintSelection ? wire.lintSelection.pageIds.map(GRPCStoreMapping.queueLintPageID) : nil,
            acpSessionId: wire.hasAcpSessionID ? AcpSessionID(rawValue: wire.acpSessionID.value) : nil,
            recordedNames: wire.hasRecordedNames ? wire.recordedNames.entries : nil,
            transcriptionIntent: transcription,
            workloadIntent: workload)
    }
}
#endif
