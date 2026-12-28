#if os(macOS)
import Foundation
import WikiDaemonContract
import WikiDaemonGRPCContract
import WikiFSCore

// The daemon-mediated registry plumbing: ``DaemonRegistryEventFeed`` is the
// registry slice of the daemon's gRPC event hub — it decodes only proto
// `AppDaemonRegistryEvent` frames and answers each with
// ``WikiRegistryClient/reloadFromDisk()`` (the read cache's refresh). The
// former XPC firehose adapter (`DaemonWikiRegistryInvoker` + the JSON
// `deliverEvent` grammar) was removed with the dead XPC workload surface;
// registry lifecycle ops ride the gRPC session
// (`GRPCWikiRegistryInvoker`) and registry events ride the hub stream.

/// Routes daemon registry-event frames into the registry client's read cache.
/// Stateless: one call per delivered event, safe from any actor that hops
/// to the main actor for the client.
public enum DaemonRegistryEventFeed {

    /// The gRPC REGISTRY-family frame: one full `reloadFromDisk` per decoded
    /// event (registry events are self-validating; see the module doc).
    @MainActor
    @discardableResult
    public static func route(
        _ event: AppDaemonRegistryEvent, into registry: WikiRegistryClient
    ) -> DaemonRegistryEvent? {
        let kind: DaemonRegistryEventKind
        switch event.kind {
        case .created: kind = .created
        case .renamed: kind = .renamed
        case .deleted: kind = .deleted
        case .unspecified, .UNRECOGNIZED:
            // The session client's registry adapter already rejects unknown
            // kinds as typed failures; a frame that got here anyway is a
            // protocol bug — drop it after logging (never guess).
            DebugLog.store("DaemonRegistryEventFeed: unknown registry kind \(event.kind.rawValue) — dropped")
            return nil
        }
        registry.reloadFromDisk()
        return DaemonRegistryEvent(
            kind: kind,
            wikiID: event.wikiID.value,
            displayName: event.hasDisplayName ? event.displayName : nil)
    }
}
#endif
