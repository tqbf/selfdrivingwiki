#if os(macOS)
import Foundation
import Testing

/// Source contract for the app–daemon wire contract's first slice
/// (AC.3, plans/app-daemon-wire-contract.md): every RPC in the schemas has
/// (a) a handler on the daemon-side provider, (b) a client method in the
/// generated bindings, and (c) coverage in the shared corpus. The fixture
/// manifest and the schemas are the sources of truth; this suite pins the
/// mapping between them so an operation can never exist on one side only.
@Suite("App Daemon proto coverage")
struct AppDaemonProtoCoverageTests {

    static func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/WikiFSTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
    }

    static func protoSource() throws -> String {
        try String(
            contentsOf: AppDaemonProtoCoverageTests.repoRoot()
                .appendingPathComponent("Protocol/app-daemon/proto/wikid/appdaemon/v1/service.proto"),
            encoding: .utf8)
    }

    static func providerSource() throws -> String {
        try String(
            contentsOf: AppDaemonProtoCoverageTests.repoRoot()
                .appendingPathComponent("Sources/WikiDaemonGRPC/AppDaemonServiceProvider.swift"),
            encoding: .utf8)
    }

    static func clientSource() throws -> String {
        try String(
            contentsOf: AppDaemonProtoCoverageTests.repoRoot()
                .appendingPathComponent("Sources/WikiDaemonGRPC/AppDaemonSessionClient.swift"),
            encoding: .utf8)
    }

    static func corpusSource() throws -> String {
        try String(
            contentsOf: AppDaemonProtoCoverageTests.repoRoot()
                .appendingPathComponent("Protocol/app-daemon/fixtures/corpus.json"),
            encoding: .utf8)
    }

    /// The RPC method names declared in the schema, parsed from the
    /// `rpc <Name>(...)` declarations.
    static func schemaRPCs(from source: String) -> [String] {
        source.matches(of: /rpc\s+([A-Za-z][A-Za-z0-9]*)\(/)
            .compactMap { match in
                String(match.output.1)
            }
    }

    /// Production RPCs: a provider handler and a typed client wrapper
    /// exist, and production call sites route them through the gRPC
    /// session. Reconciled against the call sites in Phase 0 of
    /// `plans/single-application-api.md`: the first slice (#1487), the
    /// registry, store, page, search, payload, and queue-command families
    /// (#1490, #1498, #1502, #1504, #1505, #1508, #1509), and the chat
    /// command RPCs the app coordinator wires to gRPC (#1498).
    static let productionRPCs: Set<String> = [
        "AdmitSession", "GetCapabilities", "ListWikis", "SubscribeEvents",
        "CreateWiki", "DeleteWiki", "RenameWiki",
        "GetPage", "ListPages", "UpsertPage",
        "StoreSmall", "StoreList", "StoreBlob", "StoreMutation",
        "BeginPayloadUpload", "AppendPayloadChunk", "CommitPayloadUpload", "ReadPayloadChunk",
        "ResolveStoreOutcome", "GetStoreSessionBootstrap", "GetStoreSinkHandshake",
        "Search", "Autocomplete", "UpgradeSearchIndex",
        "GetQueueSnapshot", "EnqueueItem", "CancelItem", "CancelAllInFlight",
        "RetryItem", "PauseQueue", "ResumeQueue", "HaltQueue", "ReorderItem",
        "HasActiveWork", "LoadQueueTranscript", "LoadQueueActivitySnapshots",
        "LoadQueueReport", "LoadQueueReportSummaries", "GetQueueOwnershipStatus",
        "SubmitChatTurn", "StopChat", "GetChatSessionState", "SetChatConfigOption",
    ]

    /// Schema-only RPCs: schema, generated bindings, and provider slots
    /// exist, but production has no gRPC call site. `OpenStore`,
    /// `CloseStore`, `GetStoreChangeToken`, and `ResolveWiki` have no
    /// client wrapper. `RelinquishQueue` and the six remaining chat RPCs
    /// still route through the XPC workload client.
    static let schemaOnlyRPCs: Set<String> = [
        "OpenStore", "CloseStore", "GetStoreChangeToken", "ResolveWiki",
        "RelinquishQueue",
        "StartChat", "ContinueChat", "SendChatMessage",
        "GetChatDiagnostics", "ResetChatDiagnostics", "ResolveChatPermission",
    ]

    /// First-slice RPCs: the production RPCs with corpus families.
    static let firstSliceRPCs: Set<String> = [
        "AdmitSession", "GetCapabilities", "ListWikis", "SubscribeEvents",
    ]

    /// The starting `pending-public` classification of
    /// `plans/single-application-api.md`. Each tag names the tracking
    /// issue for the move to `wiki.api.v1`.
    static let pendingPublicRPCs: Set<String> = [
        "GetCapabilities", "ListWikis", "GetPage", "ListPages", "ReadPayloadChunk",
        "BeginPayloadUpload", "AppendPayloadChunk", "CommitPayloadUpload",
        "EnqueueItem", "CancelItem", "RetryItem", "SubscribeEvents",
    ]

    /// The api-scope tag carried by the comment line directly above each
    /// `rpc` declaration (decision D5 of `plans/single-application-api.md`).
    /// `tag` is nil when that line carries no tag.
    static func apiScopeTags(from source: String) -> [(rpc: String, tag: String?)] {
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var tags: [(rpc: String, tag: String?)] = []
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("rpc "),
                  let name = trimmed.firstMatch(of: /^rpc\s+([A-Za-z][A-Za-z0-9]*)\(/) else { continue }
            let previous = index > 0
                ? lines[index - 1].trimmingCharacters(in: .whitespaces)
                : ""
            let tag = previous.firstMatch(of: /^\/\/ api-scope: (.+)$/).map { String($0.1) }
            tags.append((rpc: String(name.1), tag: tag))
        }
        return tags
    }

    @Test("every schema RPC is classified and production RPCs have both sides")
    func everyRPCHasBothSides() throws {
        let rpcs = AppDaemonProtoCoverageTests.schemaRPCs(from: try AppDaemonProtoCoverageTests.protoSource())
        #expect(!rpcs.isEmpty)
        let provider = try AppDaemonProtoCoverageTests.providerSource()
        let client = try AppDaemonProtoCoverageTests.clientSource()
        let corpus = try AppDaemonProtoCoverageTests.corpusSource()

        // Exact set equality: no unclassified RPCs, no missing RPCs.
        let rpcSet = Set(rpcs)
        let classified = AppDaemonProtoCoverageTests.productionRPCs
            .union(AppDaemonProtoCoverageTests.schemaOnlyRPCs)
        #expect(
            rpcSet == classified,
            "unclassified schema RPCs: \(rpcSet.symmetricDifference(classified).sorted())")
        #expect(
            AppDaemonProtoCoverageTests.productionRPCs.isDisjoint(
                with: AppDaemonProtoCoverageTests.schemaOnlyRPCs))

        for rpc in rpcs where AppDaemonProtoCoverageTests.productionRPCs.contains(rpc) {
            // Provider handler: lowerCamel func in the service provider.
            let handler = rpc.prefix(1).lowercased() + rpc.dropFirst()
            #expect(
                provider.contains("func \(handler)("),
                "schema RPC \(rpc) has no daemon-side provider handler \(handler)")
            // Client path: the generated stub is reached from the session
            // client (workload wrappers AND the admission handshake).
            #expect(
                client.contains("stub.\(handler)") || rpc == "AdmitSession",
                "client session must route \(rpc) through the typed stub")
        }

        // Corpus family: admission/capabilities ride the live round trip;
        // registry read and events have explicit corpus cases.
        for rpc in rpcs where AppDaemonProtoCoverageTests.firstSliceRPCs.contains(rpc) {
            switch rpc {
            case "ListWikis":
                #expect(corpus.contains("list-wikis-basic"), "ListWikis needs a corpus case")
                #expect(corpus.contains("list-wikis-empty"), "ListWikis needs an empty-reply case")
            case "SubscribeEvents":
                #expect(corpus.contains("event-registry-created"), "events need a corpus case")
                #expect(corpus.contains("event-registry-deleted-no-name"),
                        "events need a presence-absent case")
            case "GetCapabilities", "AdmitSession":
                #expect(corpus.contains("capabilities"), "handshake needs corpus values")
            default:
                Issue.record("unclassified first-slice RPC \(rpc) has no corpus family")
            }
        }
    }

    @Test("every RPC carries one valid api-scope tag (D5)")
    func everyRPCCarriesOneAPIScopeTag() throws {
        let source = try AppDaemonProtoCoverageTests.protoSource()
        let rpcs = AppDaemonProtoCoverageTests.schemaRPCs(from: source)
        #expect(!rpcs.isEmpty)
        let tags = AppDaemonProtoCoverageTests.apiScopeTags(from: source)
        #expect(tags.count == rpcs.count, "one tag entry per declared RPC")

        var taggedAsPendingPublic: Set<String> = []
        for (rpc, tag) in tags {
            guard let tag else {
                Issue.record(
                    "untagged rpc \(rpc): the comment line directly above it must carry `// api-scope: internal` or `// api-scope: pending-public(#<issue>)`")
                continue
            }
            if tag == "internal" { continue }
            guard tag.hasPrefix("pending-public(#"), tag.hasSuffix(")") else {
                Issue.record("unknown api-scope tag value for \(rpc): \(tag)")
                continue
            }
            let issue = tag.dropFirst("pending-public(#".count).dropLast()
            guard !issue.isEmpty, issue.allSatisfy(\.isNumber) else {
                Issue.record("pending-public tag for \(rpc) carries no issue number: \(tag)")
                continue
            }
            taggedAsPendingPublic.insert(rpc)
        }

        // The starting classification of plans/single-application-api.md:
        // the pending-public set is exactly these twelve RPCs. A tag that
        // moves to or from pending-public updates that plan's overlap
        // table and this set together.
        #expect(
            taggedAsPendingPublic == AppDaemonProtoCoverageTests.pendingPublicRPCs,
            "pending-public set drifted from the starting classification: \(taggedAsPendingPublic.symmetricDifference(AppDaemonProtoCoverageTests.pendingPublicRPCs).sorted())")
    }

    @Test("first-slice event families beyond registry are reserved, not served")
    func unservedFamiliesStayReserved() throws {
        let events = try String(
            contentsOf: AppDaemonProtoCoverageTests.repoRoot()
                .appendingPathComponent("Protocol/app-daemon/proto/wikid/appdaemon/v1/events.proto"),
            encoding: .utf8)
        // STORE/QUEUE/CHAT are reserved for the workload migration: the
        // numbers must be reserved now (enum evolution rule), and the
        // provider must reject any family it does not serve.
        #expect(events.contains("reserved 2 to 16"))
        let provider = try AppDaemonProtoCoverageTests.providerSource()
        #expect(provider.contains("guard family == .registry"))
    }

    @Test("error details taxonomy is stable and versioned")
    func errorDetailsAreStable() throws {
        let common = try String(
            contentsOf: AppDaemonProtoCoverageTests.repoRoot()
                .appendingPathComponent("Protocol/app-daemon/proto/wikid/appdaemon/v1/common.proto"),
            encoding: .utf8)
        // Value 0 is the unknown member (enum evolution rule) and every
        // failure family from the contract has a stable code.
        for code in ["CODE_UNSPECIFIED = 0", "INVALID_REQUEST = 1", "UNAUTHENTICATED = 2",
                     "CAPABILITY_MISMATCH = 3", "RESYNC_REQUIRED = 4", "WIKI_NOT_FOUND = 5",
                     "UNAVAILABLE = 6", "RESOURCE_EXHAUSTED = 7", "DEADLINE_EXCEEDED = 8"] {
            #expect(common.contains(code), "stable details code missing: \(code)")
        }
        let wire = try String(
            contentsOf: AppDaemonProtoCoverageTests.repoRoot()
                .appendingPathComponent("Sources/WikiDaemonGRPC/WireErrors.swift"),
            encoding: .utf8)
        #expect(wire.contains("errorDetailsVersion: UInt32 = 2"))
    }
}
#endif
