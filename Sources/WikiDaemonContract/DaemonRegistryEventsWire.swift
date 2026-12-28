#if os(macOS)
import Foundation

// Phase 3 slice 2 (plans/daemon-only-access.md 3.2): the REGISTRY EVENT
// payload for one daemon-side `wikis.json` mutation (create / rename /
// delete + the legacy v0 import landing). The payload carries
// `{kind, wikiID, displayName?}`.
//
// The JSON firehose envelope that used to push these over the XPC reverse
// channel (`wikid.registry-event.v1` on `deliverEvent`) was removed with the
// dead XPC workload surface; registry events now ride the daemon's gRPC
// event hub (the REGISTRY family on `SubscribeEvents`).
//
// No watermark machinery: a registry event is self-validating — the client
// answers it by re-reading the whole `wikis.json` (its cache refresh), so a
// dropped or duplicated event costs one missed or idempotent reload, and
// reconciliation needs no sequence. Registry changes landing before a
// client's subscription are covered by the client's bootstrap read (and the
// reload after every lifecycle reply), not by replay.

// MARK: - Registry change event (one event per registry mutation)

/// What happened to the registry row. `created` and `renamed` carry the
/// display name; `deleted` does not (the row is gone).
public enum DaemonRegistryEventKind: String, Codable, Sendable {
    /// A wiki row was added (daemon create, legacy v0 import landing).
    case created
    /// A wiki row's display name changed. Identity (the ULID) never changes.
    case renamed
    /// A wiki row was removed (daemon delete).
    case deleted
}

/// The daemon-stamped registry change payload.
public struct DaemonRegistryEvent: Codable, Equatable, Sendable {
    public let kind: DaemonRegistryEventKind
    /// The wiki the mutation touched (raw WikiID ULID string).
    public let wikiID: String
    /// The display name after the mutation (`created`/`renamed`); `nil` for
    /// `deleted`. Informational — the authoritative name is the file the
    /// client re-reads.
    public let displayName: String?

    public init(
        kind: DaemonRegistryEventKind, wikiID: String, displayName: String?
    ) {
        self.kind = kind
        self.wikiID = wikiID
        self.displayName = displayName
    }
}
#endif
