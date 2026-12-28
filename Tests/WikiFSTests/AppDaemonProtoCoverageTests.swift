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
        source.matches(of: /rpc\s+([A-Za-z][A-Za-z0-9]*)\s*\(/)
            .compactMap { match in
                String(match.output.1)
            }
    }

    /// Production RPCs: a provider handler and a typed client wrapper
    /// exist, and production call sites route them through the gRPC
    /// session. Reconciled against the call sites in Phase 0 of
    /// `plans/single-application-api.md`: the first slice (#1487), the
    /// registry, store, page, search, payload, and queue-command families
    /// (#1490, #1498, #1502, #1504, #1505, #1508, #1509), the chat
    /// command RPCs the app coordinator wires to gRPC (#1498), the
    /// Phase 3 chat move that routed `StartChat`, `ContinueChat`, and
    /// `SendChatMessage` through the coordinator's gRPC session, and the
    /// XPC-gap close that routed `GetChatDiagnostics`,
    /// `ResetChatDiagnostics`, and `ResolveChatPermission` through the
    /// same session once the schema could carry the legacy payloads
    /// (the snapshot envelope bytes + export binding for diagnostics, and
    /// the runtime-derived pending-permission request ID for resolution).
    /// `GetPage`, `ListPages`, and `ListWikis` left this set on
    /// 2026-12-28: their production call sites adopted the `wiki.api.v1`
    /// copies (recorded in ``adoptedRPCs``). `EnqueueItem`, `CancelItem`,
    /// and `RetryItem` left on the same day when the app's import enqueue,
    /// cancel, and retry adopted the `wiki.api.v1` job operations
    /// (decision D7); the queue administration and observation RPCs stay.
    static let productionRPCs: Set<String> = [
        "AdmitSession", "GetCapabilities", "SubscribeEvents",
        "CreateWiki", "DeleteWiki", "RenameWiki",
        "UpsertPage",
        "StoreSmall", "StoreList", "StoreBlob", "StoreMutation",
        "BeginPayloadUpload", "AppendPayloadChunk", "CommitPayloadUpload", "ReadPayloadChunk",
        "ResolveStoreOutcome", "GetStoreSessionBootstrap", "GetStoreSinkHandshake",
        "Search", "Autocomplete", "UpgradeSearchIndex",
        "GetQueueSnapshot", "CancelAllInFlight",
        "PauseQueue", "ResumeQueue", "HaltQueue", "ReorderItem",
        "HasActiveWork", "LoadQueueTranscript", "LoadQueueActivitySnapshots",
        "LoadQueueReport", "LoadQueueReportSummaries", "GetQueueOwnershipStatus",
        "SubmitChatTurn", "StopChat", "GetChatSessionState", "SetChatConfigOption",
        "StartChat", "ContinueChat", "SendChatMessage",
        "GetChatDiagnostics", "ResetChatDiagnostics", "ResolveChatPermission",
    ]

    /// Schema-only RPCs: schema, generated bindings, and provider slots
    /// exist, but production has no gRPC call site. `OpenStore`,
    /// `CloseStore`, `GetStoreChangeToken`, and `ResolveWiki` have no
    /// client wrapper. `RelinquishQueue` has an XPC workload wrapper and
    /// no production gRPC call site.
    static let schemaOnlyRPCs: Set<String> = [
        "OpenStore", "CloseStore", "GetStoreChangeToken", "ResolveWiki",
        "RelinquishQueue",
    ]

    /// Adopted RPCs: app–daemon operations the app no longer calls over
    /// the app–daemon contract because its production call sites use the
    /// `wiki.api.v1` copy (decision D4 of
    /// `plans/single-application-api.md`). An operation enters this set
    /// only when the public copy carries every field the app's decode
    /// needs — the same-model, same-semantics bar — and each entry keeps
    /// its `pending-public` tag until the separate breaking-change process
    /// retires the app–daemon copy (retirement is tracked by the tag's
    /// issue, never by adoption).
    ///
    /// The three reads adopted on 2026-12-28, after the D8 additions gave
    /// the public wire the fields the decode needed (`Page.created_by` /
    /// `last_edited_by` / resolved `version_id`, `PageSummary.created_at`,
    /// `ListPagesRequest.sort_by`, `Wiki.created_at` / `last_used_at` /
    /// `home_page_id`):
    /// - `GetPage` (GRPCStoreTransport.swift): metadata + authorship from
    ///   GetPage, the body pinned through ReadContent's versioned
    ///   reference.
    /// - `ListPages` (GRPCStoreTransport+List.swift): rows with
    ///   `created_at`, sorted by `sort_by`.
    /// - `ListWikis` (DaemonGRPCSession.swift): descriptors with
    ///   timestamps and the home page, MRU order served by the daemon.
    /// The three queue-item operations adopted the same day (decision D7,
    /// the job ledger is the one record for import work):
    /// - `EnqueueItem` (DaemonGRPCSession.swift `GRPCQueueCommandClient`
    ///   `enqueue`): `SubmitJob` accepts the submission (the caller's
    ///   dedupe key rides `SubmissionId`, or a fresh id) and the accepted
    ///   job resolves to its queue item through the snapshot's job id.
    ///   The payload's execution fields ride the additive
    ///   `SubmitJobRequest.import_options` (D8).
    /// - `CancelItem` and `RetryItem` (same file): the item's job id comes
    ///   from the snapshot row, and `CancelJob` / `RetryJob` address the
    ///   job. `RetryJob` creates a NEW job with `retry_of`, so a retried
    ///   import appears as a new queue item.
    /// `ReadPayloadChunk` never adopts: its tag moved to `internal` —
    /// session-scoped staged-payload handles are store plumbing the
    /// public content-reference model does not address.
    static let adoptedRPCs: Set<String> = [
        "GetPage", "ListPages", "ListWikis",
        "EnqueueItem", "CancelItem", "RetryItem",
    ]


    /// First-slice RPCs: the production RPCs with corpus families.
    static let firstSliceRPCs: Set<String> = [
        "AdmitSession", "GetCapabilities", "ListWikis", "SubscribeEvents",
    ]

    /// The app–daemon RPCs whose `wiki.api.v1` counterparts the app is
    /// adopting. Each tag names the tracking issue for the move. An RPC
    /// leaves this set when the app no longer calls the app–daemon copy
    /// and the copy retires (decision D4). `ReadPayloadChunk` left as
    /// internal store plumbing. `GetCapabilities` (the session handshake
    /// that carries the daemon instance binding), the three staged-upload
    /// RPCs (the app's writes are internal store operations), and
    /// `SubscribeEvents` (the app's queue UI needs the full internal event
    /// vocabulary) are internal: `wiki.api.v1` serves their counterparts to
    /// remote clients, and the app never moves off these copies.
    static let pendingPublicRPCs: Set<String> = [
        "ListWikis", "GetPage", "ListPages",
        "EnqueueItem", "CancelItem", "RetryItem",
    ]

    /// The api-scope tag carried by the comment line directly above each
    /// `rpc` declaration (decision D5 of `plans/single-application-api.md`).
    /// `tag` is nil when that line carries no tag; a blank line between the
    /// tag and the rpc breaks the adjacency, so the rpc reads as untagged.
    /// `extraTagLines` is 1 when another `api-scope:` comment sits in the
    /// adjacent comment block, so the gate can reject a second tag.
    static func apiScopeTags(from source: String) -> [(rpc: String, tag: String?, extraTagLines: Int)] {
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var tags: [(rpc: String, tag: String?, extraTagLines: Int)] = []
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("rpc "),
                  let name = trimmed.firstMatch(of: /^rpc\s+([A-Za-z][A-Za-z0-9]*)\s*\(/) else { continue }
            // The contiguous comment block that ends on the line directly
            // above the rpc. A blank line or a non-comment line ends it.
            // Lines above the tag line (if any) carry no second tag.
            var blockHasOtherTagLine = false
            var walk = index - 1
            while walk >= 0, lines[walk].trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                if walk < index - 1,
                   lines[walk].trimmingCharacters(in: .whitespaces).contains("api-scope:") {
                    blockHasOtherTagLine = true
                }
                walk -= 1
            }
            let previous = index > 0
                ? lines[index - 1].trimmingCharacters(in: .whitespaces)
                : ""
            let tag = previous.firstMatch(of: /^\/\/ api-scope: (.+)$/).map { String($0.1) }
            tags.append((rpc: String(name.1), tag: tag, extraTagLines: blockHasOtherTagLine ? 1 : 0))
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
        // Adopted RPCs stay classified: production no longer calls them
        // over the app–daemon contract (the wiki.api.v1 copy serves the
        // app), and their app–daemon copies retire later.
        let rpcSet = Set(rpcs)
        let classified = AppDaemonProtoCoverageTests.productionRPCs
            .union(AppDaemonProtoCoverageTests.schemaOnlyRPCs)
            .union(AppDaemonProtoCoverageTests.adoptedRPCs)
        #expect(
            rpcSet == classified,
            "unclassified schema RPCs: \(rpcSet.symmetricDifference(classified).sorted())")
        #expect(
            AppDaemonProtoCoverageTests.productionRPCs.isDisjoint(
                with: AppDaemonProtoCoverageTests.schemaOnlyRPCs))
        #expect(
            AppDaemonProtoCoverageTests.adoptedRPCs.isDisjoint(
                with: AppDaemonProtoCoverageTests.productionRPCs),
            "an adopted RPC must leave productionRPCs when it enters adoptedRPCs")
        #expect(
            AppDaemonProtoCoverageTests.adoptedRPCs.isDisjoint(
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
        for (rpc, tag, extraTagLines) in tags {
            if extraTagLines > 0 {
                Issue.record(
                    "rpc \(rpc) carries another api-scope comment in its adjacent comment block; D5 allows exactly one tag, on the comment line directly above the rpc")
            }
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
            guard !issue.isEmpty, issue.allSatisfy({ $0.isASCII && $0.isNumber }) else {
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

    @Test("every adopted RPC keeps its pending-public tag (D4/D5)")
    func adoptedRPCsCarryPendingPublicTags() throws {
        let source = try AppDaemonProtoCoverageTests.protoSource()
        let tags = AppDaemonProtoCoverageTests.apiScopeTags(from: source)
        // An untagged rpc maps to "" — the prefix check below rejects it
        // exactly as a nil tag would, naming the rpc either way.
        let tagByRPC = Dictionary(
            uniqueKeysWithValues: tags.map { ($0.rpc, $0.tag ?? "") })
        for rpc in AppDaemonProtoCoverageTests.adoptedRPCs {
            guard let tag = tagByRPC[rpc], tag.hasPrefix("pending-public(#"),
                  tag.hasSuffix(")"),
                  !tag.dropFirst("pending-public(#".count).dropLast().isEmpty
            else {
                Issue.record(
                    "adopted rpc \(rpc) must carry `// api-scope: pending-public(#<issue>)` — retirement is tracked by the tag's issue, never by adoption")
                continue
            }
        }
    }

    /// Source contract for adoption (D4): an adopted RPC's production call
    /// sites route through the `wiki.api.v1` session client, and the
    /// app–daemon wrapper is no longer referenced from the transport or
    /// the registry session. Comment lines are stripped before matching,
    /// so a comment cannot satisfy either probe.
    @Test("adopted RPC call sites route through the wiki.api.v1 session client")
    func adoptedRPCsLeaveTheAppDaemonWrappers() throws {
        func source(_ relativePath: String) throws -> String {
            let raw = try String(
                contentsOf: AppDaemonProtoCoverageTests.repoRoot()
                    .appendingPathComponent(relativePath),
                encoding: .utf8)
            // Drop whole-line comments so prose cannot satisfy a probe.
            return raw
                .split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: "\n")
        }

        func assertAdopted(
            _ rpc: String, forbidden: [(file: String, wrapper: String)],
            routingFile: String
        ) throws {
            for (file, wrapper) in forbidden {
                let body = try source(file)
                #expect(
                    !body.contains(wrapper),
                    "adopted rpc \(rpc) must not call the app–daemon wrapper `\(wrapper)` in \(file) anymore — route through WikiApiSessionClient")
            }
            let routing = try source(routingFile)
            #expect(
                routing.contains("WikiApiSessionClient"),
                "adopted rpc \(rpc) call site must reference WikiApiSessionClient in \(routingFile)")
        }

        // Per-adopted-RPC probes: the app–daemon wrapper call syntax each
        // read used, and the file that must carry the wiki.api.v1 routing.
        for rpc in AppDaemonProtoCoverageTests.adoptedRPCs {
            switch rpc {
            case "GetPage":
                try assertAdopted(
                    rpc,
                    forbidden: [(
                        "Sources/WikiCtlCore/GRPCStoreTransport.swift", "session.getPage("
                    )],
                    routingFile: "Sources/WikiCtlCore/GRPCStoreTransport.swift")
            case "ListPages":
                try assertAdopted(
                    rpc,
                    forbidden: [(
                        "Sources/WikiCtlCore/GRPCStoreTransport+List.swift", "session.listPages("
                    )],
                    routingFile: "Sources/WikiCtlCore/GRPCStoreTransport+List.swift")
            case "ListWikis":
                try assertAdopted(
                    rpc,
                    forbidden: [(
                        "Sources/WikiCtlCore/DaemonGRPCSession.swift", "client.listWikis("
                    )],
                    routingFile: "Sources/WikiCtlCore/DaemonGRPCSession.swift")
            case "EnqueueItem":
                try assertAdopted(
                    rpc,
                    forbidden: [(
                        "Sources/WikiCtlCore/DaemonGRPCSession.swift", "client.enqueue("
                    )],
                    routingFile: "Sources/WikiCtlCore/DaemonGRPCSession.swift")
            case "CancelItem":
                try assertAdopted(
                    rpc,
                    forbidden: [(
                        "Sources/WikiCtlCore/DaemonGRPCSession.swift", "client.cancelItem("
                    )],
                    routingFile: "Sources/WikiCtlCore/DaemonGRPCSession.swift")
            case "RetryItem":
                try assertAdopted(
                    rpc,
                    forbidden: [(
                        "Sources/WikiCtlCore/DaemonGRPCSession.swift", "client.retryItem("
                    )],
                    routingFile: "Sources/WikiCtlCore/DaemonGRPCSession.swift")
            case "ReadPayloadChunk":
                for file in [
                    "Sources/WikiCtlCore/GRPCStoreTransport.swift",
                    "Sources/WikiCtlCore/GRPCStoreTransport+Blob.swift",
                ] {
                    let body = try source(file)
                    #expect(
                        !body.contains("session.readPayloadChunk("),
                        "adopted rpc ReadPayloadChunk must not call the app–daemon wrapper `session.readPayloadChunk(` in \(file)")
                }
                try assertAdopted(
                    rpc,
                    forbidden: [],
                    routingFile: "Sources/WikiCtlCore/GRPCStoreTransport+Blob.swift")
            default:
                Issue.record("adopted rpc \(rpc) has no source-contract probe")
            }
        }
    }

    /// Source contract for the import-work adoption (decision D7 of
    /// `plans/single-application-api.md` — the job ledger is the one record
    /// for import work, and D4's one-way rule means the app submits,
    /// cancels, and retries through `wiki.api.v1`): no code under the app's
    /// source trees calls the app–daemon queue-item client wrappers. The
    /// wrappers are reachable only through their request types
    /// (`AppDaemonEnqueueItemRequest`, `AppDaemonCancelItemRequest`,
    /// `AppDaemonRetryItemRequest`) — the `.with {}` stub-call syntax names
    /// no type — and the per-RPC probes above pin the session-call syntax in
    /// the file that used to route them. `wikictl`'s domain-socket backend
    /// (`DaemonDomainSocketClient`) is out of scope by construction: its
    /// `enqueue`/`cancelItem`/`retryItem` methods speak the daemon's own
    /// domain-socket commands, never the gRPC wrappers.
    @Test("no app caller of the app-daemon queue-item client wrappers")
    func appDaemonQueueItemWrappersHaveNoAppCallers() throws {
        let trees = ["Sources/WikiFS", "Sources/WikiFSEngine", "Sources/WikiCtlCore"]
        let forbidden = [
            "AppDaemonEnqueueItemRequest", "AppDaemonCancelItemRequest",
            "AppDaemonRetryItemRequest",
        ]
        let root = AppDaemonProtoCoverageTests.repoRoot()
        for tree in trees {
            let directory = root.appendingPathComponent(tree)
            guard FileManager.default.fileExists(atPath: directory.path) else {
                Issue.record("app source tree \(tree) is missing")
                continue
            }
            let enumerator = FileManager.default.enumerator(
                at: directory, includingPropertiesForKeys: nil)
            while let element = enumerator?.nextObject() as? URL {
                guard element.pathExtension == "swift" else { continue }
                let raw = try String(contentsOf: element, encoding: .utf8)
                // Drop whole-line comments so prose cannot satisfy a probe.
                let body = raw
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                    .joined(separator: "\n")
                for marker in forbidden {
                    #expect(
                        !body.contains(marker),
                        "\(tree)/\(element.lastPathComponent) references the app–daemon queue-item wrapper type `\(marker)` — the app's import enqueue, cancel, and retry route through wiki.api.v1 (B1)")
                }
            }
        }
    }

    @Test("apiScopeTags parses the D5 grammar, including its failure shapes")
    func apiScopeTagGrammarCases() throws {
        let source = """
        syntax = "proto3";

        service Example {
          // api-scope: internal
          rpc Internal(Req) returns (Rep);

          // api-scope: pending-public(#1528)
          rpc Pending(Req) returns (Rep);

          rpc Untagged(Req) returns (Rep);

          // api-scope: public
          rpc UnknownValue(Req) returns (Rep);

          // api-scope: pending-public(#)
          rpc NoIssueNumber(Req) returns (Rep);

          // api-scope: pending-public(#12Ⅻ)
          rpc NonASCIIIssue(Req) returns (Rep);

          // api-scope: internal
          // api-scope: pending-public(#1528)
          rpc Duplicated(Req) returns (Rep);

          // api-scope: internal

          rpc DetachedByBlankLine(Req) returns (Rep);

          // api-scope: pending-public(#1528)
          rpc SpacedDeclaration (Req) returns (Rep);
        }
        """
        let tags = AppDaemonProtoCoverageTests.apiScopeTags(from: source)
        #expect(tags.count == 9, "one entry per declared rpc, including spaced declarations")
        let byName = Dictionary(uniqueKeysWithValues: tags.map { ($0.rpc, $0) })

        #expect(byName["Internal"]?.tag == "internal")
        #expect(byName["Internal"]?.extraTagLines == 0)
        #expect(byName["Pending"]?.tag == "pending-public(#1528)")
        #expect(byName["Untagged"]?.tag == nil)
        #expect(byName["UnknownValue"]?.tag == "public", "the parser reports the value; the gate rejects it")
        #expect(byName["NoIssueNumber"]?.tag == "pending-public(#)")
        #expect(byName["NonASCIIIssue"]?.tag == "pending-public(#12Ⅻ)")
        #expect(byName["Duplicated"]?.extraTagLines == 1, "a second api-scope line in the block is flagged")
        #expect(byName["DetachedByBlankLine"]?.tag == nil, "a blank line breaks D5 adjacency")
        #expect(byName["SpacedDeclaration"]?.tag == "pending-public(#1528)", "legal spacing before the parenthesis still parses")
    }

    @Test("event families: registry, store, queue, chat are served; the rest stay reserved")
    func unservedFamiliesStayReserved() throws {
        let events = try String(
            contentsOf: AppDaemonProtoCoverageTests.repoRoot()
                .appendingPathComponent("Protocol/app-daemon/proto/wikid/appdaemon/v1/events.proto"),
            encoding: .utf8)
        // QUEUE and CHAT joined REGISTRY and STORE as served families
        // (numbers outside the reserved range); everything beyond the four
        // served families stays reserved and unserved: the numbers must be
        // reserved now (enum evolution rule), and the provider must reject
        // any family it does not serve.
        #expect(events.contains("EVENT_FAMILY_QUEUE = 18"))
        #expect(events.contains("EVENT_FAMILY_CHAT = 19"))
        #expect(events.contains("reserved 2 to 16"))
        #expect(events.contains("reserved 20 to 50"))
        let provider = try AppDaemonProtoCoverageTests.providerSource()
        #expect(provider.contains("hubServedFamilies"))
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
