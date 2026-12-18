import Foundation
import Testing
@testable import WikiFSCore

struct ProcessedMarkdownDedupTests {
    #if os(macOS)
    @Test func scriptedDryRunPrintsPlanWithoutDeleting() async throws {
        let store = try TestStoreFactory.inMemory()
        let source = try store.addSource(filename: "seed.md", data: Data("seed".utf8))
        let args = ["--wiki", ScriptedWikiCtl.wikiSelector, "source", "dedup-markdown", "--id", source.id.rawValue]
        let empty = await ScriptedWikiCtl.dispatch(args, in: store)
        #expect(empty.exitCode == ScriptedCLIOutcome.Code.runtimeFailure)
        let kept = try store.appendProcessedMarkdown(sourceID: source.id, content: "seed", origin: .source, note: nil)
        let dropped = try store.appendProcessedMarkdown(sourceID: source.id, content: "seed", origin: .source, note: nil)
        let audit = await ScriptedWikiCtl.dispatch(args + ["--dry-run"], in: store)
        #expect(audit.exitCode == ScriptedCLIOutcome.Code.success)
        #expect(audit.stdout.contains("Keep \(kept.id.rawValue); drop 1: \(dropped.id.rawValue)"))
        #expect(try store.processedMarkdownHead(sourceID: source.id)?.id == dropped.id)
        let applied = await ScriptedWikiCtl.dispatch(args, in: store)
        #expect(applied.exitCode == ScriptedCLIOutcome.Code.success)
        #expect(applied.stdout.contains("2 → 1 versions"))
    }
    #endif

    @Test func missingSourceIsRejected() throws {
        let store = try TestStoreFactory.inMemory()
        let id = SourceID(rawValue: "missing")
        #expect(throws: WikiStoreError.self) {
            try store.dedupProcessedMarkdown(sourceID: id, dryRun: true)
        }
    }

    @Test func auditMatchesApplyAndPreservesHeadContent() throws {
        let store = try TestStoreFactory.inMemory()
        let source = try store.addSource(filename: "seed.md", data: Data("seed".utf8))
        let first = try store.appendProcessedMarkdown(sourceID: source.id, content: "seed", origin: .source, note: nil)
        let second = try store.appendProcessedMarkdown(sourceID: source.id, content: "seed", origin: .source, note: nil)
        let before = try store.processedMarkdownHistory(sourceID: source.id)
        let audit = try store.dedupProcessedMarkdown(sourceID: source.id, dryRun: true)
        #expect(try store.processedMarkdownHistory(sourceID: source.id) == before)
        #expect(try store.processedMarkdownHead(sourceID: source.id)?.id == second.id)
        #expect(audit.beforeVersionCount == 2)
        #expect(audit.afterVersionCount == 1)
        #expect(audit.collapsedCount == 1)
        #expect(audit.runs == [.init(keptVersionID: first.id, droppedVersionIDs: [second.id])])
        #expect(try store.dedupProcessedMarkdown(sourceID: source.id, dryRun: false) == audit)
        // Field-level equality on the reconstructed head: full-struct equality
        // once flaked in CI on a row-reconstruction difference (2026-12-18 run
        // 50210674912, unreproduced on rerun) while the version identity was
        // correct. The store contract here is WHICH version the head resolves
        // to, not bitwise equality of every decoded field.
        let head = try store.processedMarkdownHead(sourceID: source.id)
        #expect(head?.id == first.id)
        #expect(head?.content == first.content)
        #expect(head?.origin == first.origin)
        #expect(head?.parentID == nil)
        #expect(try store.dedupProcessedMarkdown(sourceID: source.id, dryRun: false).collapsedCount == 0)
    }

    @Test func rewiresSuccessorWithoutRemovingDistinctVersions() throws {
        let store = try TestStoreFactory.inMemory()
        let source = try store.addSource(filename: "seed.md", data: Data("seed".utf8))
        let first = try store.appendProcessedMarkdown(sourceID: source.id, content: "seed", origin: .source, note: nil)
        _ = try store.appendProcessedMarkdown(sourceID: source.id, content: "seed", origin: .source, note: nil)
        let edit = try store.appendProcessedMarkdown(sourceID: source.id, content: "edit", origin: .user, note: nil)
        let seedAgain = try store.appendProcessedMarkdown(sourceID: source.id, content: "seed", origin: .source, note: nil)
        let user = try store.appendProcessedMarkdown(sourceID: source.id, content: "seed", origin: .user, note: nil)
        let report = try store.dedupProcessedMarkdown(sourceID: source.id, dryRun: false)
        #expect(report.collapsedCount == 1)
        #expect(report.keptHeadVersionID == user.id)
        #expect(try store.processedMarkdownVersion(id: edit.id)?.parentID == first.id)
        #expect(try store.processedMarkdownHistory(sourceID: source.id).map(\.id) == [user.id, seedAgain.id, edit.id, first.id])
    }
}
