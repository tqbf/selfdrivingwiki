#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiDaemonGRPC
import WikiDaemonGRPCContract
import WikiAPIContract
import WikiFSCore
import WikiFSEngine

/// The app-side gRPC session over the XPC-admitted endpoint.
///
/// Composition (plans/app-daemon-wire-contract.md): one XPC connection →
/// one admission (endpoint + bootstrap) → one gRPC session client. The
/// bootstrap exchange and capabilities check happen at session start; a
/// failed handshake leaves the session closed and the caller on XPC. On XPC
/// interruption the app closes this session and reconnects from a fresh
/// baseline — the daemon revoked the old session when the connection died.
///
/// This is the registry family's typed adapter. Later families add their
/// own adapters against the same session client; none of them go through
/// `RemoteWikiStoreTransport.call`.
// `client` is written once at the end of start() and read-only after; the
// class is used from the app's session bootstrap path (single caller).
// swiftlint:disable:next unchecked_sendable
public final class DaemonGRPCSession: @unchecked Sendable {

    /// Why a session could not start. Typed: callers branch, never parse.
    public enum StartFailure: Error, Equatable, Sendable {
        /// The daemon answered `endpointAvailable == false` (listener not
        /// serving). XPC remains the route.
        case endpointUnavailable
        /// The XPC admission call failed (daemon unreachable / unexpected
        /// reply).
        case admissionFailed
        /// The gRPC bootstrap or capabilities gate failed. Carries the typed
        /// contract failure when it came from the wire.
        case bootstrapFailed(AppDaemonFailure?)
    }

    /// The XPC connection backing admission (and revocation signaling).
    private let connection: WikiDaemonConnection
    /// The gRPC session client (nil until admitted + bootstrapped).
    private var client: AppDaemonSessionClient?

    public init(connection: WikiDaemonConnection) {
        self.connection = connection
    }

    /// Admit + bootstrap. Throws ``StartFailure`` — typed, never a string
    /// match. On success the session is ready for workload calls.
    public func start() async throws {
        client = try await Self.bootstrap(connection: connection)
    }

    /// Returns the bootstrapped client for typed workload adapters to share.
    /// The caller owns its lifetime and closes it when the XPC session ends.
    public static func bootstrap(
        connection: WikiDaemonConnection
    ) async throws(StartFailure) -> AppDaemonSessionClient {
        let admissionReply: DaemonGRPCAdmissionReply
        do {
            admissionReply = try await connection.grpcAdmission()
        } catch {
            throw StartFailure.admissionFailed
        }
        guard admissionReply.endpointAvailable,
              let socketPath = admissionReply.socketPath,
              let bootstrap = admissionReply.bootstrapCredentialHex,
              let instanceID = admissionReply.daemonInstanceID else {
            throw StartFailure.endpointUnavailable
        }
        let validFor = admissionReply.bootstrapValidForSeconds ?? 30
        let admission = AppDaemonAdmission(
            socketPath: socketPath,
            bootstrapCredentialHex: bootstrap,
            daemonInstanceID: instanceID,
            expiresAt: Date().addingTimeInterval(validFor))
        do {
            let sessionClient = try AppDaemonSessionClient(admission: admission)
            do {
                try await sessionClient.bootstrap()
                return sessionClient
            } catch {
                sessionClient.close()
                throw error
            }
        } catch {
            throw StartFailure.bootstrapFailed(error as? AppDaemonFailure)
        }
    }

    /// The wiki registry, MRU-ordered — typed domain values. Adopted read
    /// (D4): the listing serves through `wiki.api.v1` `ListWikis`, which
    /// carries the same registry data the app–daemon copy served (MRU
    /// order included, the daemon serves it); the registry mutations stay
    /// on their own invoker sessions, so mutation-then-read consistency
    /// is unchanged (each read opens the registry fresh).
    public func listWikis() async throws -> [WikiDescriptor] {
        guard let client else {
            throw StartFailure.bootstrapFailed(nil)
        }
        let reply = try await WikiApiSessionClient(session: client).listWikis()
        return try reply.wikis.map(GRPCRegistryWireMapping.descriptor)
    }

    /// Live registry events. Ends or fails typed (resyncRequired on
    /// overflow/epoch); the caller re-lists (``listWikis``) and
    /// re-subscribes. Cancel by cancelling the consumer task.
    public func subscribeRegistryEvents()
        -> AsyncThrowingStream<AppDaemonRegistryEvent, Error>
    {
        guard let client else {
            return AsyncThrowingStream { $0.finish(throwing: StartFailure.bootstrapFailed(nil)) }
        }
        return client.subscribeRegistryEvents()
    }

    /// Close the session client-side (XPC interruption, app shutdown). The
    /// daemon revokes server-side when the XPC connection dies.
    public func close() {
        client?.close()
        client = nil
    }

    deinit {
        close()
    }
}

/// Reads queue ownership without exposing protobuf state to the app.
public struct GRPCQueueOwnershipClient: Sendable {
    private let session: AppDaemonSessionClient

    public init(session: AppDaemonSessionClient) {
        self.session = session
    }

    public func servingEpoch() async throws -> QueueOwnershipEpoch? {
        let reply = try await session.getQueueOwnershipStatus()
        guard reply.hasOwnership, reply.ownership.hasEpoch else {
            throw AppDaemonFailure(code: .invalidRequest, message: "Missing queue ownership epoch")
        }
        switch reply.ownership.hostState {
        case .serving:
            return QueueOwnershipEpoch(rawValue: reply.ownership.epoch.value)
        case .relinquishing, .relinquished, .shutdownBlocked:
            return nil
        case .unspecified, .UNRECOGNIZED:
            throw AppDaemonFailure(code: .invalidRequest, message: "Unknown queue host state")
        }
    }
}

public struct GRPCQueueCommandClient: Sendable {
    private let session: GRPCQueueSession

    public init(
        session: AppDaemonSessionClient,
        bootstrap: (@Sendable () async throws -> AppDaemonSessionClient)? = nil
    ) {
        self.init(session: GRPCQueueSession(client: session, bootstrap: bootstrap))
    }

    public init(session: GRPCQueueSession) {
        self.session = session
    }

    public func enqueue(_ request: QueueItemRequest) async throws -> QueueItem.ID {
        let reply = try await session.call { client in
            try await client.enqueue(.with {
                $0.wikiID.value = request.wikiID.rawValue
                $0.workKind = GRPCQueuePayload.encodeKind(request.queue)
                $0.itemPayload = GRPCQueuePayload.encode(request.payload)
                if let dedupe = request.dedupeKey { $0.dedupeKey = dedupe.rawValue }
            })
        }
        guard reply.hasItemID, !reply.itemID.value.isEmpty else {
            throw AppDaemonFailure(code: .unavailable, message: "EnqueueItem reply is missing the item ID")
        }
        return QueueItemID(rawValue: reply.itemID.value)
    }

    public func loadAllActivitySnapshots() async throws -> [QueueItem.ID: QueueEngine.ActivitySnapshot] {
        let reply = try await session.call { client in try await client.loadQueueActivitySnapshots() }
        var snapshots: [QueueItem.ID: QueueEngine.ActivitySnapshot] = [:]
        for row in reply.rows {
            let id = try GRPCStoreMapping.queueItemID(row.itemID, present: row.hasItemID, operation: "LoadQueueActivitySnapshots")
            snapshots[id] = .init(
                usage: row.hasUsage ? GRPCSessionUsage.decode(row.usage) : nil,
                logURL: row.hasLogURL ? URL(string: row.logURL) : nil,
                debugURL: row.hasDebugURL ? URL(string: row.debugURL) : nil,
                progressLog: row.progressLog)
        }
        return snapshots
    }

    public func loadTranscript(for itemID: QueueItem.ID) async throws -> [ChatTranscriptItem] {
        let reply = try await session.call { client in try await client.loadQueueTranscript(.with { $0.itemID.value = itemID.rawValue }) }
        guard reply.items.count == reply.rows.count else {
            throw AppDaemonFailure(code: .unavailable, message: "Queue transcript reply is missing typed items")
        }
        return try reply.items.map(GRPCTranscript.decode)
    }

    public func loadQueueReport(for id: QueueItem.ID) async throws -> QueueReportLoadResult {
        let reply = try await session.call { client in try await client.loadQueueReport(.with { $0.itemID.value = id.rawValue }) }
        switch reply.outcome {
        case .loaded(let report): return .loaded(try GRPCQueueReport.decode(report))
        case .notReported: return .notReported
        case .unavailable(let value) where value.hasReason: return .unavailable(reason: value.reason)
        default: throw AppDaemonFailure(code: .unavailable, message: "Invalid queue report outcome")
        }
    }

    public func loadQueueReportSummaries(for ids: [QueueItem.ID]) async throws -> QueueReportSummariesResult {
        let reply = try await session.call { client in
            try await client.loadQueueReportSummaries(.with {
                $0.itemIds = ids.map { id in .with { $0.value = id.rawValue } }
            })
        }
        if reply.hasUnavailableReason { return .unavailable(reason: reply.unavailableReason) }
        var summaries: [QueueItem.ID: QueueReportSummary] = [:]
        for row in reply.summaries {
            let summary = try GRPCQueueReport.decode(row)
            guard summaries.updateValue(summary, forKey: summary.itemID) == nil else {
                throw AppDaemonFailure(code: .unavailable, message: "Duplicate queue report summary")
            }
        }
        return .loaded(summaries)
    }

    public func snapshot() async throws -> QueueSnapshot {
        let reply = try await session.call { client in try await client.queueSnapshot() }
        let invalid = AppDaemonFailure(code: .unavailable, message: "Invalid queue snapshot reply")
        var snapshot = QueueSnapshot()
        for lane in reply.runStates {
            let kind = try GRPCQueuePayload.decodeKind(lane.kind)
            switch lane.state {
            case .running: snapshot.runStates[kind] = .running
            case .paused: snapshot.runStates[kind] = .paused
            case .unspecified, .UNRECOGNIZED: throw invalid
            }
        }
        for (provider, count) in reply.providerCounts {
            guard let count = Int(exactly: count) else { throw invalid }
            snapshot.providerCounts[ProviderID(rawValue: provider)] = count
        }
        snapshot.activeIngestionWikis = Set(reply.activeIngestionWikis.map { WikiID(rawValue: $0.value) })
        for row in reply.rows.sorted(by: { $0.order < $1.order }) {
            guard row.hasItemPayload, row.hasOrderingKey, row.hasItemID, row.hasWikiID,
                  row.hasEnqueuedAt, let attempt = Int(exactly: row.attempt) else { throw invalid }
            let state: QueueItemState
            switch row.state {
            case .queued: state = .queued
            case .running: state = .running
            case .completed: state = .completed
            case .failed: state = .failed
            case .cancelled: state = .cancelled
            case .unspecified, .UNRECOGNIZED: throw invalid
            }
            func milliseconds(_ seconds: Int64, _ nanos: Int32) throws -> Int64 {
                let (base, overflow) = seconds.multipliedReportingOverflow(by: 1_000)
                let (value, additionOverflow) = base.addingReportingOverflow(Int64(nanos) / 1_000_000)
                guard !overflow, !additionOverflow, (0..<1_000_000_000).contains(nanos) else { throw invalid }
                return value
            }
            let item = try QueueItem(
                id: QueueItemID(rawValue: row.itemID.value),
                queue: GRPCQueuePayload.decodeKind(row.workKind),
                wikiID: WikiID(rawValue: row.wikiID.value),
                payload: GRPCQueuePayload.decode(row.itemPayload), state: state,
                orderingKey: row.orderingKey,
                providerID: row.hasProviderID ? ProviderID(rawValue: row.providerID) : nil,
                attempt: attempt, error: row.hasFailureSummary ? row.failureSummary : nil,
                createdAt: milliseconds(row.enqueuedAt.seconds, row.enqueuedAt.nanos),
                startedAt: row.hasStartedAt ? milliseconds(row.startedAt.seconds, row.startedAt.nanos) : nil,
                finishedAt: row.hasFinishedAt ? milliseconds(row.finishedAt.seconds, row.finishedAt.nanos) : nil,
                admissionReason: row.hasAdmissionReason ? row.admissionReason : nil,
                admissionCheckedAt: row.hasAdmissionCheckedAt ? milliseconds(row.admissionCheckedAt.seconds, row.admissionCheckedAt.nanos) : nil)
            if state == .queued || state == .running { snapshot.activeItems.append(item) }
            else { snapshot.recentItems.append(item) }
        }
        return snapshot
    }

    private func workKind(_ queue: QueueKind) -> AppDaemonQueueWorkKind {
        GRPCQueuePayload.encodeKind(queue)
    }

    public func pause(_ queue: QueueKind) async throws {
        try await session.call { client in try await client.pauseQueue(.with { $0.kind = workKind(queue) }) }
    }

    public func resume(_ queue: QueueKind) async throws {
        try await session.call { client in try await client.resumeQueue(.with { $0.kind = workKind(queue) }) }
    }

    @discardableResult
    public func halt(_ queue: QueueKind) async throws -> Int {
        let reply = try await session.call { client in
            try await client.haltQueue(.with { $0.kind = workKind(queue) })
        }
        guard let count = Int(exactly: reply.halted) else {
            throw AppDaemonFailure(code: .unavailable, message: "HaltQueue reply count is out of range")
        }
        return count
    }

    /// App-wide cancel: every running item in every lane and wiki. The
    /// request carries no wiki id, which the wire defines as app-wide scope.
    public func cancelAllInFlight() async throws -> Int {
        let reply = try await session.call { client in try await client.cancelAllInFlight(.init()) }
        guard let count = Int(exactly: reply.cancelled) else {
            throw AppDaemonFailure(code: .unavailable, message: "CancelAllInFlight reply count is out of range")
        }
        return count
    }

    public func hasActiveWork(for wikiID: WikiID) async throws -> Bool {
        try await session.call { client in try await client.hasActiveWork(.with { $0.wikiID.value = wikiID.rawValue }) }
    }

    public func reorderItem(id: QueueItem.ID, beforeItemID: QueueItem.ID?) async throws {
        try await session.call { client in
            try await client.reorderItem(.with {
                $0.itemID.value = id.rawValue
                if let beforeItemID { $0.beforeItemID.value = beforeItemID.rawValue }
            })
        }
    }

    public func cancelItem(_ id: QueueItem.ID) async throws {
        try await session.call { client in try await client.cancelItem(.with { $0.itemID.value = id.rawValue }) }
    }

    public func retryItem(_ id: QueueItem.ID) async throws {
        try await session.call { client in try await client.retryItem(.with { $0.itemID.value = id.rawValue }) }
    }
}

/// The client-side wire↔domain registry mapping. Mirrors the daemon-side
/// mapping in `GRPCRegistryMapping` (wikid) — same fields, both directions
/// covered by the interop fixtures. The `wiki.api.v1` arm decodes the
/// adopted `ListWikis` reply, which carries the same fields the app–daemon
/// descriptor carries (timestamps and home page since the D8 additions).
enum GRPCRegistryWireMapping {
    static func descriptor(_ value: WikiAPIWiki) throws -> WikiDescriptor {
        let rawID = value.wikiID.value
        guard !rawID.isEmpty else {
            throw AppDaemonFailure(
                code: .invalidRequest, message: "WikiDescriptor has no usable id")
        }
        guard value.hasCreatedAt, value.hasLastUsedAt else {
            throw AppDaemonFailure(
                code: .invalidRequest, message: "WikiDescriptor is missing timestamps")
        }
        return WikiDescriptor(
            id: WikiID(rawValue: rawID),
            displayName: value.displayName,
            createdAt: value.createdAt.date,
            lastUsedAt: value.lastUsedAt.date,
            homePageID: value.hasHomePageID
                ? PageID(rawValue: value.homePageID.value)
                : nil)
    }
    static func descriptor(_ value: AppDaemonWikiDescriptor) throws -> WikiDescriptor {
        let rawID = value.id.value
        guard !rawID.isEmpty else {
            throw AppDaemonFailure(
                code: .invalidRequest, message: "WikiDescriptor has no usable id")
        }
        guard value.hasCreatedAt, value.hasLastUsedAt else {
            throw AppDaemonFailure(
                code: .invalidRequest, message: "WikiDescriptor is missing timestamps")
        }
        return WikiDescriptor(
            id: WikiID(rawValue: rawID),
            displayName: value.displayName,
            createdAt: value.createdAt.date,
            lastUsedAt: value.lastUsedAt.date,
            homePageID: value.hasHomePageID
                ? PageID(rawValue: value.homePageID.value)
                : nil)
    }
}
#endif
