import Foundation
import WikiFSCore

/// Daemon-only, per-chat redacted ring. The actor serializes observations from
/// controller lifecycles and the XPC boundary, preserving their causal order.
actor DaemonChatDiagnostics {
    private struct StoredRecord: Sendable {
        let event: ChatDiagnosticEventEnvelope
        let byteCount: Int
    }

    private enum Bucket: Hashable {
        case chat(ChatDiagnosticCorrelation.Value)
        case process
    }

    private var identity = ChatDiagnosticProcessIdentity(source: .daemon)
    private var fingerprintKey = ChatDiagnosticFingerprintKey()
    private var sequence: UInt64 = 0
    private var recordsByBucket: [Bucket: [StoredRecord]] = [:]
    private var droppedRecordsByBucket: [Bucket: Int] = [:]
    private var droppedBytesByBucket: [Bucket: Int] = [:]
    /// The export the daemon handed out most recently and has not seen an
    /// acknowledgement for. The reset echoes this binding, so a stale
    /// acknowledgement cannot rotate a newer ring.
    private var outstandingExport: OutstandingExport?

    private struct OutstandingExport: Sendable {
        let processIdentity: String
        let exportReference: String
    }

    func record(
        stage: ChatDiagnosticStage,
        outcome: ChatDiagnosticOutcome,
        correlation: ChatDiagnosticCorrelation = .init(),
        detail: String? = nil,
        content: String? = nil
    ) {
        sequence &+= 1
        let populated = correlationWithFingerprint(correlation, content: content)
        let bucket = populated.chat.map(Bucket.chat) ?? .process
        let key = coalescingKey(stage: stage, correlation: populated)
        let didCoalesce = key.map { key in
            recordsByBucket[bucket, default: []].contains {
                coalescingKey(for: $0.event) == key
            }
        } ?? false
        let event = ChatDiagnosticEventEnvelope(
            process: identity,
            sequence: .init(sequence),
            stage: stage,
            payload: .init(correlation: populated, detail: detail),
            outcome: didCoalesce ? .coalesced : outcome
        )
        append(event, bucket: bucket)
        emit(event)
    }

    func snapshot(chat: ChatDiagnosticCorrelation.Value?) -> ChatDiagnosticSnapshotEnvelope {
        let bucket = chat.map(Bucket.chat)
        let records = bucket.map { recordsByBucket[$0] ?? [] } ?? recordsByBucket.values.flatMap { $0 }
        let droppedRecords = bucket.map { droppedRecordsByBucket[$0] ?? 0 } ?? droppedRecordsByBucket.values.reduce(0, +)
        let droppedBytes = bucket.map { droppedBytesByBucket[$0] ?? 0 } ?? droppedBytesByBucket.values.reduce(0, +)
        return ChatDiagnosticSnapshotEnvelope(
            process: identity,
            events: records.map(\.event),
            droppedRecordCount: droppedRecords,
            droppedByteCount: droppedBytes,
            summary: ["retention": "daemon-redacted-ring"]
        )
    }

    /// The snapshot an export hands to the app, plus the fresh binding the
    /// acknowledgement must echo. The binding exists so a reset can be
    /// proven to acknowledge THIS export: the ring identity rotates on every
    /// reset, so a stale binding can never match a newer ring. Rotation of
    /// the fingerprint epoch matches the legacy boundary's export behavior —
    /// the epoch retires while the ring stays available for a retry.
    func exportSnapshot(
        chat: ChatDiagnosticCorrelation.Value?
    ) -> (snapshot: ChatDiagnosticSnapshotEnvelope, processIdentity: String, exportReference: String) {
        let snapshot = self.snapshot(chat: chat)
        rotateFingerprintKeyPreservingRecords()
        let reference = UUID().uuidString
        let processIdentity = snapshot.process.instanceID.uuidString
        outstandingExport = OutstandingExport(processIdentity: processIdentity, exportReference: reference)
        return (snapshot, processIdentity, reference)
    }

    /// Drain the ring only when the acknowledgement echoes the outstanding
    /// export's binding. A mismatch — or an acknowledgement for an export
    /// the daemon never served — is a typed rejection, never a silent drain.
    func resetAcknowledging(processIdentity: String, exportReference: String) throws {
        guard let outstanding = outstandingExport else {
            throw DaemonChatDiagnosticResetBindingError.noOutstandingExport
        }
        guard outstanding.processIdentity == processIdentity,
              outstanding.exportReference == exportReference else {
            throw DaemonChatDiagnosticResetBindingError.bindingMismatch
        }
        resetAfterSuccessfulExport()
    }

    func resetAfterSuccessfulExport() {
        identity = ChatDiagnosticProcessIdentity(source: .daemon)
        fingerprintKey = ChatDiagnosticFingerprintKey()
        sequence = 0
        recordsByBucket.removeAll()
        droppedRecordsByBucket.removeAll()
        droppedBytesByBucket.removeAll()
        // The acknowledged (or legacy-drained) export is consumed; its echo
        // can never drain anything again.
        outstandingExport = nil
    }

    /// Retires content-fingerprint material after a snapshot is handed to the
    /// export path while retaining the ring until a reset acknowledgement.
    func rotateFingerprintKeyPreservingRecords() {
        fingerprintKey = ChatDiagnosticFingerprintKey()
    }

    func versionFailureSnapshot() -> ChatDiagnosticSnapshotEnvelope {
        sequence &+= 1
        let event = ChatDiagnosticEventEnvelope(
            process: identity,
            sequence: .init(sequence),
            stage: .syncAcceptance,
            payload: .init(detail: "diagnostic-request-version"),
            outcome: .versionFailure
        )
        return ChatDiagnosticSnapshotEnvelope(process: identity, events: [event])
    }

    private func correlationWithFingerprint(_ correlation: ChatDiagnosticCorrelation, content: String?) -> ChatDiagnosticCorrelation {
        ChatDiagnosticCorrelation(
            chat: correlation.chat,
            generation: correlation.generation,
            updateSequence: correlation.updateSequence,
            turn: correlation.turn,
            durableItem: correlation.durableItem,
            displayRow: correlation.displayRow,
            tool: correlation.tool,
            cursor: correlation.cursor,
            rendererRevision: correlation.rendererRevision,
            eventKind: correlation.eventKind,
            content: content.map { fingerprintKey.fingerprint(for: $0) } ?? correlation.content
        )
    }

    private func append(_ event: ChatDiagnosticEventEnvelope, bucket: Bucket) {
        let encoded: Data
        do { encoded = try JSONEncoder().encode(event) }
        catch {
            DebugLog.store("daemon chat diagnostic event encoding failed: \(error)")
            return
        }
        var records = recordsByBucket[bucket, default: []]
        if let key = coalescingKey(for: event),
           let index = records.lastIndex(where: { coalescingKey(for: $0.event) == key }) {
            records.remove(at: index)
        }
        records.append(.init(event: event, byteCount: encoded.count))
        var bytes = records.reduce(0) { $0 + $1.byteCount }
        while records.count > ChatDiagnosticPolicyDaemon.maximumRecordsPerChat || bytes > ChatDiagnosticPolicyDaemon.maximumBytesPerChat {
            let removed = records.removeFirst()
            bytes -= removed.byteCount
            droppedRecordsByBucket[bucket, default: 0] += 1
            droppedBytesByBucket[bucket, default: 0] += removed.byteCount
        }
        recordsByBucket[bucket] = records
    }

    private func shouldCoalesce(_ event: ChatDiagnosticEventEnvelope) -> Bool {
        shouldCoalesce(stage: event.stage, correlation: event.payload.correlation)
    }

    private func shouldCoalesce(stage: ChatDiagnosticStage, correlation: ChatDiagnosticCorrelation) -> Bool {
        switch stage {
        // These stages are emitted once for each runtime transcript update.
        // The durable item is the stable stream identity that lets interleaved
        // receipt, reduction, and persistence observations coalesce safely.
        case .providerReceipt, .providerTranslation, .reduction, .persistence:
            return correlation.updateSequence != nil || correlation.durableItem != nil
        default:
            return false
        }
    }

    private func coalescingKey(for event: ChatDiagnosticEventEnvelope) -> String? {
        coalescingKey(stage: event.stage, correlation: event.payload.correlation)
    }

    private func coalescingKey(stage: ChatDiagnosticStage, correlation: ChatDiagnosticCorrelation) -> String? {
        guard shouldCoalesce(stage: stage, correlation: correlation) else { return nil }
        let subject = correlation.durableItem?.rawValue ?? correlation.turn?.rawValue
        // An item or turn identifies the high-frequency provider stream; keep
        // only its newest update. Without that identity, retain the revision
        // boundary so unrelated daemon observations cannot collapse together.
        let revision = subject == nil ? correlation.updateSequence.map { String($0.rawValue) } ?? "" : "item"
        return [stage.rawValue, correlation.chat?.rawValue ?? "", subject ?? "", revision].joined(separator: "|")
    }

    private func emit(_ event: ChatDiagnosticEventEnvelope) {
        DebugLog.chatDiagnostics(
            "daemon chat diagnostic stage=\(event.stage.rawValue) outcome=\(event.outcome.rawValue) sequence=\(event.sequence.rawValue)",
            verbose: event.outcome != .failed
        )
    }
}

/// Why a bound reset acknowledgement was rejected.
enum DaemonChatDiagnosticResetBindingError: Error {
    /// The daemon has not served an export for this acknowledgement to close.
    case noOutstandingExport
    /// The acknowledgement echoes an older export; draining would rotate a
    /// newer ring.
    case bindingMismatch
}

private enum ChatDiagnosticPolicyDaemon {
    static let maximumRecordsPerChat = 256
    static let maximumBytesPerChat = 256 * 1_024
}
