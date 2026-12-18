import Foundation
import WikiFSCore

/// The `wikictl source …` subcommands, executed against an already-opened
/// `WikiStore`. Split from process concerns (arg parsing, stdin, the Darwin
/// post, opening the DB) so the whole command surface is unit-testable against
/// a temp DB.
///
/// Unlike `PageCommand` whose output is always a `String`, `SourceCommand` can
/// emit raw bytes (`source cat` for binary/PDF sources). Its `Result` carries a
/// `Payload` enum: `.text(String)` (for `list`, `export`'s printed path) or
/// `.bytes(Data)` (for `cat`). `main` writes `.text` via `print` and `.bytes`
/// via `FileHandle.standardOutput.write`.
public enum SourceCommand {

    /// What a command produced. Reads never commit; `didCommit` is always false.
    public struct Result: Equatable, Sendable {
        public var payload: Payload
        public var didCommit: Bool
        public var stderrOutput: String?

        public init(payload: Payload, didCommit: Bool, stderrOutput: String? = nil) {
            self.payload = payload
            self.didCommit = didCommit
            self.stderrOutput = stderrOutput
        }

        public enum Payload: Equatable, Sendable {
            case text(String)
            case bytes(Data)
        }
    }

    /// How a file is selected for `cat` / `export`.
    public enum Selector: Equatable, Sendable {
        case id(SourceID)
        case name(String)
    }

    public enum Action: Equatable {
        case addURL(String, allowDuplicateURL: Bool)
        /// Add raw source bytes from a body-file path or `-` for stdin.
        case addFile(path: String, name: String?)
        case list(json: Bool)
        case cat(Selector, markdown: Bool)
        case export(Selector, out: String?, markdown: Bool)
        /// Replace the processed-markdown HEAD with compare-and-swap:
        /// `expectedHead` is the `head_version_id` the caller read (REQUIRED
        /// on the CLI — a blind rewrite is not offered). Exit 3 on conflict.
        case dedupMarkdown(Selector, dryRun: Bool)
        case editMarkdown(Selector, content: BodySource, expectedHead: SourceMarkdownVersionID)
        case rename(Selector, to: String)
        case search(query: String, limit: Int)
        case setActive(Selector, versionID: SourceMarkdownVersionID)
        case info(Selector)
        case okfInspect(versionID: SourceMarkdownVersionID, json: Bool)
        case okfStatus(versionID: SourceMarkdownVersionID, status: OKFConceptStatus?)
        case okfFreshness(versionID: SourceMarkdownVersionID, input: OKFFreshnessInput)
        case okfVerify(versionID: SourceMarkdownVersionID, input: OKFVerificationInput)
        case okfCorrect(versionID: SourceMarkdownVersionID, input: OKFCorrectionInput)
        case refresh(Selector)
    }

    public enum Failure: Error, CustomStringConvertible {
        case message(String)

        public var description: String {
            switch self {
            case .message(let text): text
            }
        }
    }

    /// Run one action against `store`. `cwd` is the directory for `export`'s
    /// default output path (injected for testability). READ actions never
    /// commit (`didCommit == false`); the mutating actions — `addFile`,
    /// `editMarkdown`, `rename`, `setActive`, and the `okf` status/verify/
    /// correct operations — DO commit (`didCommit == true`), and `main` posts
    /// the Darwin notification on `didCommit`.
    ///
    /// `bm25Leg` is the pre-resolved Tantivy BM25 leg for the `.search` action
    /// (#637). Post-#634 this is the SOLE BM25 leg (FTS5 was dropped); `nil`
    /// (the default) means no BM25 results — only the cosine semantic leg runs.
    /// Caller-resolved via `CLITantivyLegResolver.resolveSourceLeg(...)`
    /// in `wikictl`'s `execute()`.
    public static func run(
        _ action: Action,
        in store: WikiStore,
        cwd: String,
        bm25Leg: [SourceSummary]? = nil
    ) async throws -> Result {
        switch action {
        case .addURL:
            throw Failure.message("source add --url requires async execution")
        case .addFile(let path, let name):
            return try await addFile(path: path, name: name, in: store)
        case .list(let json):
            return try await list(in: store, json: json)
        case .cat(let selector, let markdown):
            return try await cat(selector, markdown: markdown, in: store)
        case .export(let selector, let out, let markdown):
            return try await export(selector, out: out, markdown: markdown, in: store, cwd: cwd)
        case .dedupMarkdown(let selector, let dryRun):
            let id = try await resolve(selector, in: store)
            let report = try await store.dedupProcessedMarkdown(sourceID: id, dryRun: dryRun)
            let heading = dryRun ? "Dry run" : "Processed Markdown"
            var lines = ["\(heading): \(report.beforeVersionCount) → \(report.afterVersionCount) versions; \(report.collapsedCount) \(dryRun ? "would be removed" : "removed"); head \(report.keptHeadVersionID.rawValue)"]
            if dryRun {
                for run in report.runs {
                    let dropped = run.droppedVersionIDs.map(\.rawValue).joined(separator: ", ")
                    lines.append("Keep \(run.keptVersionID.rawValue); drop \(run.droppedVersionIDs.count): \(dropped)")
                }
            }
            return Result(payload: .text(lines.joined(separator: "\n")), didCommit: !dryRun && report.collapsedCount > 0)
        case .editMarkdown(let selector, let contentSource, let expectedHead):
            let content = try resolveBodySource(contentSource)
            return try await editMarkdown(selector, content: content, expectedHead: expectedHead, in: store)
        case .rename(let selector, let to):
            return try await rename(selector, to: to, in: store)
        case .search(let query, let limit):
            return try await search(query: query, limit: limit, bm25Leg: bm25Leg, in: store)
        case .setActive(let selector, let versionID):
            return try await setActive(selector, versionID: versionID, in: store)
        case .info(let selector):
            return try await info(selector, in: store)
        case .okfInspect(let versionID, let json):
            guard let projection = try await store.sourceMarkdownOKFMetadata(
                versionID: versionID, includeCorrected: true) else {
                throw Failure.message("source Markdown version not found: \(versionID.rawValue)")
            }
            return Result(
                payload: .text(try OKFCommandSupport.format(
                    ownerID: projection.sourceID.rawValue,
                    versionID: versionID.rawValue,
                    metadata: projection.metadata, json: json)),
                didCommit: false)
        case .okfStatus(let versionID, let status):
            try await store.setSourceMarkdownOKFStatus(versionID: versionID, status: status)
            return Result(payload: .text(status.map { "status\t\($0.rawValue)" } ?? "status\tunset"), didCommit: true)
        case .okfFreshness(let versionID, let input):
            try await store.setSourceMarkdownOKFFreshness(versionID: versionID, policy: try input.policy)
            return Result(payload: .text("freshness\tupdated"), didCommit: true)
        case .okfVerify(let versionID, let input):
            let id = try await store.recordSourceMarkdownOKFVerification(
                versionID: versionID, verifier: input.verifier,
                verifiedAt: input.verifiedAt, basis: input.basis,
                freshnessPolicy: try input.freshness?.policy)
            return Result(payload: .text("verification_id\t\(id.rawValue)"), didCommit: true)
        case .okfCorrect(let versionID, let input):
            try await store.correctSourceMarkdownOKFVerification(
                versionID: versionID, verificationID: input.verificationID,
                correctingVerifier: input.verifier, correctedAt: input.correctedAt,
                reason: input.reason)
            return Result(payload: .text("corrected\t\(input.verificationID.rawValue)"), didCommit: true)
        case .refresh:
            // Refresh is async-only — routed via `runRefresh` from `main.swift`.
            // This case is unreachable through the sync `run` path.
            throw Failure.message("source refresh requires async execution")
        }
    }

    /// Add a website source from a URL for non-interactive callers. The URL
    /// identity check happens before materialization so a duplicate performs no
    /// network request unless the caller explicitly supplies --allow-duplicate.
    public static func runAddURL(
        _ rawInput: String,
        allowDuplicateURL: Bool,
        in store: WikiStore,
        fetcher: any URLFetchService.URLResourceFetcher
    ) async throws -> Result {
        guard let identity = URLFetchService.urlIdentity(rawInput) else {
            throw Failure.message("invalid URL: \(rawInput)")
        }
        if !allowDuplicateURL, let existing = try await store.sourceMatchingURLIdentity(identity) {
            throw Failure.message(
                "URL already added as \(existing.effectiveName) (\(existing.id.rawValue)); use --allow-duplicate to add another source")
        }
        let (material, _) = try await WebsiteMaterializer(rawInput: rawInput, fetcher: fetcher)
            .materializeWithPlan()
        let summary = try await store.addSource(
            filename: material.filename,
            data: material.data,
            detectionHints: material.detectionHints,
            ingestMetadata: material.ingestMetadata,
            provenance: material.provenance,
            role: .primary, originalPath: nil, activityID: nil,
            resolvedDisplayName: nil)
        return Result(
            payload: .text("Added \(summary.effectiveName) (\(summary.id.rawValue))."),
            didCommit: true)
    }

    /// Reads the raw source bytes for `source add`: `-` reads stdin to EOF,
    /// anything else is a file path. Internal (not private) so the Phase 4
    /// daemon-routing seam can resolve the bytes CLI-side — the daemon has no
    /// caller stdin.
    static func readSourceData(_ path: String) async throws -> Data {
        if path == "-" {
            return FileHandle.standardInput.readDataToEndOfFile()
        }
        return try Data(contentsOf: URL(fileURLWithPath: path))
    }

    private static func addFile(path: String, name: String?, in store: WikiStore) async throws -> Result {
        let data = try await readSourceData(path)
        return try await addFile(path: path, name: name, data: data, in: store)
    }

    /// Public (not internal) because the Phase 4 daemon path executes this
    /// exact seam server-side: the CLI resolves the bytes (file/stdin) and
    /// sends them; the daemon runs the same add against its store.
    public static func addFile(
        path: String,
        name: String?,
        data: Data,
        in store: WikiStore
    ) async throws -> Result {
        let filename: String
        if let name {
            filename = name
        } else {
            filename = URL(fileURLWithPath: path).lastPathComponent
        }
        guard !filename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure.message("source add: --name must not be empty")
        }

        let summary = try await store.addSource(
            filename: filename,
            data: data,
            detectionHints: ContentTypeDetectionHints(filename: filename),
            ingestMetadata: nil,
            provenance: SourceProvenance(agentName: "wikictl", activityKind: "import", plan: path == "-" ? "stdin" : path),
            role: .primary,
            originalPath: path == "-" ? nil : path,
            activityID: nil,
            resolvedDisplayName: nil)
        return Result(
            payload: .text("Added \(summary.effectiveName) (\(summary.id.rawValue))."),
            didCommit: true)
    }

    // MARK: - list

    private static func list(in store: WikiStore, json: Bool) async throws -> Result {
        let summaries = try await store.listSources()
        // #1230 (axi.md principle 5): a zero-row run says so on stderr while
        // stdout keeps its exact bytes (empty TSV, empty JSON-lines stream).
        let emptyNote = summaries.isEmpty ? ZeroResults.note("source list") : nil
        if json {
            // Sort by id (ULID = ingest order) to match indexes/sources.jsonl.
            let sorted = summaries.sorted { $0.id.rawValue < $1.id.rawValue }
            let rows = sorted.map { summary in
                IndexGenerators.SourceIndexRow(
                    id: summary.id.rawValue,
                    filename: summary.filename,
                    ext: summary.ext,
                    mime: summary.mimeType,
                    byteSize: summary.byteSize,
                    createdAt: summary.createdAt,
                    updatedAt: summary.updatedAt,
                    version: summary.version,
                    displayName: summary.displayName
                    // hasMarkdown defaults to false — the authoritative
                    // sources.jsonl (on the mount) carries that field; the
                    // WikiStore protocol's listSources() doesn't expose it.
                )
            }
            let data = IndexGenerators.sourcesJSONL(sources: rows)
            return Result(
                payload: .text(String(decoding: data, as: UTF8.self)),
                didCommit: false,
                stderrOutput: emptyNote
            )
        }
        // TSV: id <tab> name <tab> size <tab> mime, one file per line.
        // `name` is the display name when set, falling back to filename —
        // matching sourcesJSONL and how sources are labeled app-wide, so the
        // agent sees the same name it should use in [[source:Name]] citations.
        let lines = summaries.map { summary in
            let mime = summary.mimeType ?? ""
            let name = summary.effectiveName
            return "\(summary.id.rawValue)\t\(name)\t\(summary.byteSize)\t\(mime)"
        }
        return Result(
            payload: .text(lines.joined(separator: "\n")),
            didCommit: false,
            stderrOutput: emptyNote
        )
    }

    // MARK: - cat

    private static func cat(
        _ selector: Selector, markdown: Bool, in store: WikiStore
    ) async throws -> Result {
        let id = try await resolve(selector, in: store)
        if markdown, let head = try await store.processedMarkdownHead(sourceID: id) {
            // --markdown: print the extracted markdown HEAD instead of raw bytes.
            // Falls through to the raw-bytes path below when no markdown chain exists. (#553)
            return Result(payload: .text(head.content), didCommit: false)
        }
        let data: Data
        do {
            data = try await store.sourceContent(id: id)
        } catch {
            throw Failure.message("file not found: \(id.rawValue)")
        }
        return Result(payload: .bytes(data), didCommit: false)
    }

    // MARK: - export

    private static func export(
        _ selector: Selector,
        out: String?,
        markdown: Bool,
        in store: WikiStore,
        cwd: String
    ) async throws -> Result {
        let id = try await resolve(selector, in: store)

        // --markdown: export the extracted markdown HEAD as a .md sibling
        // instead of the raw blob. Falls back to raw bytes when no markdown
        // chain exists. (#553)
        if markdown, let head = try await store.processedMarkdownHead(sourceID: id) {
            let path: String
            if let out {
                path = out
            } else {
                // Default to .md so the exported file is immediately usable.
                let summaries = try await store.listSources()
                let baseName = summaries.first(where: { $0.id == id })?.ext ?? ""
                let leaf = baseName.isEmpty
                    ? "file-\(id.rawValue).md"
                    : "file-\(id.rawValue).\(baseName).md"
                path = "\(cwd)/\(leaf)"
            }
            try Data(head.content.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
            return Result(payload: .text(path), didCommit: false)
        }

        let data: Data
        do {
            data = try await store.sourceContent(id: id)
        } catch {
            throw Failure.message("file not found: \(id.rawValue)")
        }

        let path: String
        if let out {
            path = out
        } else {
            // Derive ext from the file's stored metadata to build the default name.
            let summaries = try await store.listSources()
            let ext = summaries.first(where: { $0.id == id })?.ext ?? ""
            let leaf = ext.isEmpty
                ? "file-\(id.rawValue)"
                : "file-\(id.rawValue).\(ext)"
            path = "\(cwd)/\(leaf)"
        }

        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        return Result(payload: .text(path), didCommit: false)
    }

    // MARK: - Selector resolution

    private static func resolve(_ selector: Selector, in store: WikiStore) async throws -> SourceID {
        switch selector {
        case .id(let id):
            return id
        case .name(let name):
            let summaries = try await store.listSources()
            // Match by display name first (display_name ?? filename), then
            // fall back to filename — mirrors `WikiStore.resolveSourceByName` and
            // how `source list` labels sources, so the agent can use the name it
            // just saw. (#554)
            let byDisplay = summaries.filter { $0.effectiveName == name }
            if byDisplay.count == 1 { return byDisplay[0].id }
            let byFilename = summaries.filter { $0.filename == name }
            if byFilename.count == 1 { return byFilename[0].id }
            let candidates = byDisplay.isEmpty ? byFilename : byDisplay
            switch candidates.count {
            case 0:
                throw Failure.message("no source named \(name.debugDescription)")
            default:
                let ids = candidates.map { $0.id.rawValue }.sorted().joined(separator: ", ")
                throw Failure.message(
                    "multiple sources named \(name.debugDescription) — resolve with --id: \(ids)"
                )
            }
        }
    }

    // MARK: - edit-markdown

    /// Replace the processed-markdown HEAD with compare-and-swap. The
    /// `expectedHead` id is REQUIRED (the parser enforces it) and the write
    /// goes ONLY through `appendUserProcessedMarkdown`, whose single
    /// transaction verifies the chain's active head still equals it: on
    /// mismatch it throws `SourceMarkdownConflictError` before any write (the
    /// CLI maps that to exit 3). Errors when no markdown chain exists yet
    /// (extract first). Commits — the caller posts the Darwin notification on
    /// `didCommit`.
    private static func editMarkdown(
        _ selector: Selector, content: String, expectedHead: SourceMarkdownVersionID,
        in store: WikiStore
    ) async throws -> Result {
        let id = try await resolve(selector, in: store)
        guard try await store.hasProcessedMarkdown(sourceID: id) else {
            throw Failure.message("no processed markdown for this source — extract it first, then edit")
        }
        try await store.appendUserProcessedMarkdown(sourceID: id, content: content, expectedHead: expectedHead)
        // #1228: report the new head (the same `head_version_id: ` stderr
        // convention as `page get`/`page add`) so the next edit needs no read.
        let head = try await store.processedMarkdownHead(sourceID: id)
        return Result(payload: .text(""), didCommit: true, stderrOutput: markdownHeadDiagnostic(head))
    }

    // MARK: - rename

    /// Rename a source's display name and rewrite `[[source:<old>…]]` links in
    /// every page that references it. Commits — the caller posts the Darwin
    /// notification on `didCommit`.
    private static func rename(_ selector: Selector, to newName: String, in store: WikiStore) async throws -> Result {
        let id = try await resolve(selector, in: store)
        try await store.renameSource(id: id, to: newName)
        return Result(payload: .text("Renamed source to \"\(newName)\"."), didCommit: true)
    }

    // MARK: - search

    /// Semantic source search (cosine ranking, LIKE fallback). Prints one
    /// `id<TAB>name` line per result, most relevant first — mirroring
    /// `PageCommand.search`. `name` is the display name, falling back to the
    /// filename (mirrors how sources are surfaced elsewhere). Read-only.
    private static func search(
        query: String, limit: Int, bm25Leg: [SourceSummary]?, in store: WikiStore
    ) async throws -> Result {
        let results = try await store.searchSimilarSources(query: query, limit: limit, bm25Leg: bm25Leg)
        let output: String = results.map { summary in
            // `effectiveName` falls back to filename on nil OR empty display_name,
            // matching how sources are labeled app-wide (sidebar/file-provider).
            let name = summary.effectiveName.replacingOccurrences(of: "\t", with: " ")
            return "\(summary.id.rawValue)\t\(name)"
        }.joined(separator: "\n")
        // #1230 (axi.md principle 5): name the query in the zero-results
        // notice so "0 results" states what matched nothing. stdout is
        // byte-identical in both cases.
        return Result(
            payload: .text(output), didCommit: false,
            stderrOutput: results.isEmpty
                ? ZeroResults.note("source search \(query.debugDescription)") : nil)
    }

    // MARK: - set-active

    /// Nominate an existing processed-markdown version as the active HEAD for a
    /// source (UPSERT the `source-derived` ref). Errors when the source has no
    /// markdown chain or the version doesn't belong to it. Commits — the caller
    /// posts the Darwin notification on `didCommit`.
    private static func setActive(
        _ selector: Selector, versionID: SourceMarkdownVersionID, in store: WikiStore
    ) async throws -> Result {
        let id = try await resolve(selector, in: store)
        guard try await store.hasProcessedMarkdown(sourceID: id) else {
            throw Failure.message("no processed markdown for this source")
        }
        try await store.setActiveMarkdown(sourceID: id, to: versionID)
        // #1228: report the nominated head (the actual active version after
        // the ref upsert), not just the requested id.
        let head = try await store.processedMarkdownHead(sourceID: id)
        return Result(
            payload: .text("Set active markdown to \(versionID.rawValue)."),
            didCommit: true,
            stderrOutput: markdownHeadDiagnostic(head))
    }

    /// #1228: the `head_version_id: <id>` stderr line, mirroring `page get`'s
    /// convention so agents thread follow-up writes the same way in both
    /// families. nil when no head exists (the caller already guarded).
    private static func markdownHeadDiagnostic(_ version: SourceMarkdownVersion?) -> String? {
        guard let version else { return nil }
        return "head_version_id: \(version.id.rawValue)\n"
    }

    // MARK: - info

    /// Print identity (filename, display name, mime, size) and origin provenance
    /// (provider agent, plan/URL, external identity, fetched-at) for a source.
    /// Also prints `head_version_id` when a processed-markdown chain exists —
    /// the documented read an agent performs before a CAS
    /// `source edit-markdown --expect-head <id>` write (mirrors how `page get`
    /// exposes the page head). Read-only.
    private static func info(_ selector: Selector, in store: WikiStore) async throws -> Result {
        let id = try await resolve(selector, in: store)
        let summaries = try await store.listSources()
        guard let summary = summaries.first(where: { $0.id == id }) else {
            throw Failure.message("source not found: \(id.rawValue)")
        }
        var lines: [String] = []
        lines.append("id\t\(summary.id.rawValue)")
        lines.append("filename\t\(summary.filename)")
        let display = summary.effectiveName
        lines.append("display\t\(display.isEmpty ? summary.filename : display)")
        lines.append("mime\t\(summary.mimeType ?? "")")
        lines.append("size\t\(summary.byteSize)")
        // The active processed-markdown head, when a chain exists — the id an
        // agent passes to `source edit-markdown --expect-head`.
        if let head = try await store.processedMarkdownHead(sourceID: id) {
            lines.append("head_version_id\t\(head.id.rawValue)")
        }
        if let origin = try await store.sourceOrigin(sourceID: id) {
            lines.append("provider\t\(origin.agentName)")
            lines.append("activity\t\(origin.activityKind)")
            if let plan = origin.plan { lines.append("plan\t\(plan)") }
            if let extID = origin.externalIdentity { lines.append("external_identity\t\(extID)") }
            if let extRef = origin.externalRef, extRef != origin.externalIdentity {
                lines.append("external_ref\t\(extRef)")
            }
            let date = ISO8601DateFormatter().string(from: origin.fetchedAt)
            lines.append("fetched_at\t\(date)")
        }
        return Result(payload: .text(lines.joined(separator: "\n")), didCommit: false)
    }

    // MARK: - refresh

    /// Re-fetch a source via its provider, appending a new version instead of
    /// overwriting. Unlike the other SourceCommand actions (all sync), this
    /// needs async network I/O, so it has its own async entry point. `main`
    /// bridges it to the sync `execute` context via a semaphore.
    ///
    /// wikictl is a CLI process (no `@MainActor`), so the store write happens
    /// directly after the off-main materialize — the Phase-0 `@MainActor`
    /// invariant applies to the APP process, not wikictl. RSS podcast
    /// (`audio/podcast`) sources are queue-routed: `materialize(origin:)`
    /// throws `.transcriptQueueRequired`, whose message names the app's
    /// extraction queue (a feed source HAS a URL — the direct re-fetch path
    /// just no longer exists). Only website sources are refreshable from the
    /// CLI. Commits — the caller posts the Darwin notification on
    /// `didCommit`.
    public static func runRefresh(
        _ selector: Selector,
        in store: WikiStore,
        fetcher: any URLFetchService.URLResourceFetcher
    ) async throws -> Result {
        let id = try await resolve(selector, in: store)
        guard let origin = try await store.sourceOrigin(sourceID: id) else {
            throw Failure.message("source has no origin provenance: \(id.rawValue)")
        }
        let service = SourceRefreshService(fetcher: fetcher)
        let material = try await service.materialize(origin: origin)
        try await persistRefreshMaterial(material, sourceID: id, in: store)
        return Result(
            payload: .text("Refreshed \(origin.displayLabel) source."),
            didCommit: true)
    }

    /// Persist the result of a completed source refresh. This stays separate
    /// from materialization so command tests can verify the typed write seam
    /// without starting a network fetch.
    static func persistRefreshMaterial(
        _ material: SourceRefreshService.RefreshMaterial,
        sourceID: SourceID,
        in store: WikiStore
    ) async throws {
        switch material {
        case .contentVersion(let data, let detectionHints, let prov):
            _ = try await store.appendContentVersion(
                sourceID: sourceID,
                data: data,
                detectionHints: detectionHints,
                provenance: prov)
        case .derivedMarkdown(let content):
            try await store.appendDerivedMarkdown(
                sourceID: sourceID, content: content, origin: .transcript,
                producer: .tool(.transcript), providerID: nil, modelID: nil,
                toolVersion: nil, sourceVersionID: nil, note: nil)
        }
    }
}
