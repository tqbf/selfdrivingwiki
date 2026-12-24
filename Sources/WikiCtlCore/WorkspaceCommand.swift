import Foundation
import WikiFSCore

/// The `wikictl workspace …` subcommands (W1, PR #312). Managed workspace
/// lifecycle: create, status, abandon, merge. Testable against a temp DB.
public enum WorkspaceCommand {

    /// What a command produced: text to print and whether it COMMITTED a write.
    /// `stderrOutput` carries the zero-results notice (#1230) — the process
    /// layer writes it to stderr so stdout stays byte-identical.
    public struct Result: Equatable {
        public var output: String
        public var didCommit: Bool
        public var stderrOutput: String?

        public init(output: String, didCommit: Bool, stderrOutput: String? = nil) {
            self.output = output
            self.didCommit = didCommit
            self.stderrOutput = stderrOutput
        }
    }

    public enum Action: Equatable {
        case create(name: String?)
        case status(id: WorkspaceID)
        case abandon(id: WorkspaceID)
        case merge(id: WorkspaceID)
        case refresh(id: WorkspaceID)
        case conflicts(id: WorkspaceID, full: Bool = false)
        case resolve(id: WorkspaceID, pageID: PageID?, body: BodySource, revision: String? = nil)
        case retry(id: WorkspaceID)
        case reap(ttl: TimeInterval)
    }

    public enum Failure: Error, CustomStringConvertible {
        case message(String)

        public var description: String {
            switch self {
            case .message(let text): text
            }
        }
    }

    public static func run(_ action: Action, in store: WikiStore) async throws -> Result {
        switch action {
        case .create(let name):
            return try await create(name: name, in: store)
        case .status(let id):
            return try await status(id: id, in: store)
        case .abandon(let id):
            return try await abandon(id: id, in: store)
        case .merge(let id):
            return try await merge(id: id, in: store)
        case .refresh(let id):
            return try await refresh(id: id, in: store)
        case .conflicts(let id, let full):
            return try conflicts(id: id, full: full, in: store)
        case .resolve(let id, let pageID, let body, let revision):
            return try await resolve(id: id, pageID: pageID, body: body, revision: revision, in: store)
        case .retry(let id):
            return try await retry(id: id, in: store)
        case .reap(let ttl):
            return try await reap(ttl: ttl, in: store)
        }
    }

    // MARK: - create

    private static func create(name: String?, in store: WikiStore) async throws -> Result {
        let id = try await store.createWorkspace(name: name, activityID: nil)
        return Result(output: id.rawValue, didCommit: true)
    }

    // MARK: - status

    private static func status(id: WorkspaceID, in store: WikiStore) async throws -> Result {
        guard let ws = try await store.workspaceSummary(id: id) else {
            throw Failure.message("workspace \(id.rawValue) not found")
        }
        var lines = ["\(ws.id)\t\(ws.status.rawValue)\t\(ws.name ?? "")"]
        let refs = try await store.workspaceRefs(workspaceID: id)
        if refs.isEmpty {
            lines.append("(no pages)")
        } else {
            for ref in refs {
                let base = ref.baseVersionID?.rawValue ?? "—"
                let head = ref.versionID?.rawValue.prefix(12) ?? "blob:\(ref.blobHash?.prefix(8) ?? "?")"
                lines.append("  \(ref.ownerID.rawValue)\tbase=\(base.prefix(12))\thead=\(head)\t\(ref.title ?? "")")
            }
        }
        return Result(output: lines.joined(separator: "\n"), didCommit: false)
    }

    // MARK: - abandon

    private static func abandon(id: WorkspaceID, in store: WikiStore) async throws -> Result {
        try await store.abandonWorkspace(id: id)
        return Result(output: "abandoned \(id.rawValue)", didCommit: true)
    }

    // MARK: - merge

    private static func merge(id: WorkspaceID, in store: WikiStore) async throws -> Result {
        try await store.workspaceMerge(workspaceID: id)
        let ws = try await store.workspaceSummary(id: id)
        let status = ws?.status.rawValue ?? "unknown"
        return Result(output: "merge: \(id.rawValue) → \(status)", didCommit: true)
    }

    // MARK: - refresh

    private static func refresh(id: WorkspaceID, in store: WikiStore) async throws -> Result {
        try await store.workspaceRefresh(workspaceID: id)
        let ws = try await store.workspaceSummary(id: id)
        let status = ws?.status.rawValue ?? "unknown"
        return Result(output: "refresh: \(id.rawValue) → \(status)", didCommit: true)
    }

    // MARK: - conflicts

    private static func conflicts(id: WorkspaceID, full: Bool, in store: WikiStore) throws -> Result {
        guard let localStore = store as? GRDBWikiStore else {
            throw Failure.message("workspace conflict inspection requires a local wiki store")
        }
        let conflicts = try localStore.workspaceConflictReviews(workspaceID: id)
        if conflicts.isEmpty {
            // #1230 (axi.md principle 5): the stdout "(no conflicts)" marker
            // predates the zero-results convention and stays byte-identical;
            // the stderr notice adds the workspace scope so an agent piping
            // stdout still sees the definitive empty state.
            return Result(
                output: "(no conflicts)", didCommit: false,
                stderrOutput: ZeroResults.note("workspace conflicts \(id.rawValue)"))
        }
        let reviews = conflicts.map { conflict in
            let target = conflict.pageID?.rawValue ?? "index"
            let header = "\(target)\trevision=\(conflict.revision)"
            guard full else { return header }
            return [
                header,
                inspectionBody("base", conflict.base),
                inspectionBody("main", conflict.main),
                inspectionBody("proposed", conflict.proposed),
            ].joined(separator: "\n")
        }
        return Result(output: reviews.joined(separator: full ? "\n\n" : "\n"), didCommit: false)
    }

    private static func inspectionBody(_ label: String, _ body: String?) -> String {
        guard let body else { return "--- \(label) (missing) ---" }
        return "--- \(label) (\(body.utf8.count) bytes) ---\n\(body)"
    }

    // MARK: - resolve

    private static func resolve(
        id: WorkspaceID, pageID: PageID?, body: BodySource, revision: String?, in store: WikiStore
    ) async throws -> Result {
        guard revision != "", pageID != nil || revision != nil else {
            throw Failure.message("workspace resolve: --revision requires a token and is required with --index")
        }
        // The daemon receives an inline body; the CLI reads the file or stdin.
        let bodyText = try resolveBodySource(body)
        if let revision {
            guard let localStore = store as? GRDBWikiStore else {
                throw Failure.message("revision-checked workspace resolution requires a local wiki store")
            }
            try localStore.resolveWorkspaceConflict(
                workspaceID: id, pageID: pageID, body: bodyText, revision: revision)
        } else if let pageID {
            try await store.workspaceResolveConflict(workspaceID: id, pageID: pageID, body: bodyText)
        }
        let target = pageID?.rawValue ?? "index"
        return Result(output: "resolved \(target) in \(id.rawValue)", didCommit: true)
    }

    // MARK: - retry

    private static func retry(id: WorkspaceID, in store: WikiStore) async throws -> Result {
        try await store.workspaceRetryMerge(workspaceID: id)
        let ws = try await store.workspaceSummary(id: id)
        let status = ws?.status.rawValue ?? "unknown"
        return Result(output: "retry: \(id.rawValue) → \(status)", didCommit: true)
    }

    // MARK: - reap

    private static func reap(ttl: TimeInterval, in store: WikiStore) async throws -> Result {
        let count = try await store.reapStaleWorkspaces(ttl: ttl)
        return Result(output: "reaped \(count) stale workspace(s)", didCommit: count > 0)
    }
}
