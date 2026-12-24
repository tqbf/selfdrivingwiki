import Foundation
import Testing

/// Classifies the Phase 3 public page-provenance writers. Any future writer in
/// this group must enter the post-commit event seam rather than emit directly.
struct StoreEmissionExhaustivenessTests {
    @Test func pageProvenancePublicMutatorsRouteThroughMutate() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/WikiFSCore/Store/GRDBWikiStore.swift"),
            encoding: .utf8)

        let resolver = source.range(of: "private func resolveWorkspaceConflictLocked(").map { start in
            source[start.lowerBound...].prefix(upTo: source[start.upperBound...]
                .range(of: "\n    public func ")?.lowerBound ?? source.endIndex)
        }

        for signature in [
            "public func createPage(",
            "public func updatePage(",
            "public func appendPageVersion(",
            "public func workspaceWritePage(",
            "public func stageWorkspacePage(",
            "public func beginIngestionWorkspace(",
            "public func markIngestionSource(",
            "public func discardCancelledIngestion(",
            "public func workspaceRefresh(",
            "public func workspaceResolveConflict(",
            "public func resolveWorkspaceConflict(",
            "public func restorePage(",
            "public func revertPage(",
            "public func appendDerivedMarkdown(",
            "public func appendProcessedMarkdown(",
            "public func dedupProcessedMarkdown(",
            "public func appendUserProcessedMarkdown(",
            "public func storeSourceChunks(",
            "public func publishSourceEmbedding(",
            "public func markSourceUpgradeVisited(",
            "public func reconcileEmbeddingModel(",
            "public func reembedSourceIfNeeded(",
        ] {
            guard let start = source.range(of: signature)?.lowerBound else {
                Issue.record("missing classified public mutator \(signature)")
                continue
            }
            let afterSignature = source[start...]
            let end = afterSignature.dropFirst().range(of: "\n    public func ")?.lowerBound
                ?? source.endIndex
            let implementation = source[start..<end]
            // `appendDerivedMarkdown` delegates to its private mutator body
            // (the fetcher markdown result adds `fetchCompletion` writes to
            // the SAME transaction); the private mutator contains the real
            // `mutate(event:_:)` seam, so the delegation preserves the
            // contract.
            let routesThroughMutate = implementation.contains("mutate(")
                || (signature == "public func workspaceWritePage("
                    && implementation.contains("try stageWorkspacePage("))
                || ((signature == "public func workspaceResolveConflict("
                    || signature == "public func resolveWorkspaceConflict(")
                    && implementation.contains("try resolveWorkspaceConflictLocked(")
                    && resolver?.contains("mutate(") == true)
                || implementation.contains("appendDerivedMarkdownInternal(")
                || (signature == "public func reembedSourceIfNeeded("
                    && implementation.contains("runSourceEmbedding(")
                    && source.contains("try self.publishSourceEmbedding(snapshot, chunks: chunks)"))
            #expect(routesThroughMutate, "\(signature) must use mutate")
        }
    }

    /// The chat-attachment mutators (plans/chat-attachment-persistence.md):
    /// the composed create and the set-replacement both route through `mutate`
    /// — one top-level transaction, one post-commit event. The behavioral
    /// exactly-one/zero-event contract lives in
    /// `ChatAttachmentPersistenceTests`.
    @Test func chatAttachmentPublicMutatorsRouteThroughMutate() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/WikiFSCore/Store/GRDBWikiStore.swift"),
            encoding: .utf8)

        for signature in [
            "public func createChat(\n        kind: ChatKind, title: String, attachments: [ChatAttachmentTarget]",
            "public func setChatAttachments(",
        ] {
            guard let start = source.range(of: signature)?.lowerBound else {
                Issue.record("missing classified public mutator \(signature)")
                continue
            }
            let afterSignature = source[start...]
            let end = afterSignature.dropFirst().range(of: "\n    public func ")?.lowerBound
                ?? source.endIndex
            let implementation = source[start..<end]
            #expect(
                implementation.contains("mutate("),
                "\(signature) must use mutate")
        }
    }

    /// The protected deletion (issue #219 hardening) is the one batch mutator:
    /// impact recheck → provenance gate → rewrites → bookmark cleanup → target
    /// deletion, all in ONE `mutateBatch` transaction with post-commit events.
    /// The single-target `deletePage` / `deleteSource` methods are compatibility
    /// forwarders into it — they must NOT open their own `mutate` transaction
    /// (that would split the write and bypass the mandatory bookmark cleanup).
    @Test func protectedDeletionRoutesThroughBatchMutationAndForwardersForward() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/WikiFSCore/Store/GRDBWikiStore.swift"),
            encoding: .utf8)

        // The batch mutator must route through mutateBatch.
        let deleteResourcesStart = try #require(
            source.range(of: "public func deleteResources(")?.lowerBound)
        let deleteResourcesTail = source[deleteResourcesStart...]
        let deleteResourcesEnd = deleteResourcesTail.dropFirst()
            .range(of: "\n    public func ")?.lowerBound ?? source.endIndex
        #expect(
            source[deleteResourcesStart..<deleteResourcesEnd].contains("mutateBatch("),
            "deleteResources must use mutateBatch (one transaction, post-commit events)")

        // The compatibility forwarders must forward, not write directly.
        for signature in [
            "public func deletePage(",
            "public func deleteSource(",
        ] {
            let start = try #require(source.range(of: signature)?.lowerBound)
            let tail = source[start...]
            let end = tail.dropFirst().range(of: "\n    public func ")?.lowerBound
                ?? source.endIndex
            let implementation = source[start..<end]
            #expect(
                implementation.contains("deleteResources("),
                "\(signature) must forward to the protected deleteResources contract")
        }
    }

    @Test func MIMERepairRoutesThroughBatchMutation() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/WikiFSCore/Store/GRDBWikiStore.swift"),
            encoding: .utf8)
        let signature = "public func repairMIME("
        let start = try #require(source.range(of: signature)?.lowerBound)
        let tail = source[start...]
        let end = tail.dropFirst().range(of: "\n    public func ")?.lowerBound ?? source.endIndex
        #expect(source[start..<end].contains("mutateBatch("))
    }

    @Test func chatSelectionPublicMutatorRoutesThroughMutate() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/WikiFSCore/Store/GRDBWikiStore.swift"),
            encoding: .utf8)
        let signature = "public func updateChatModelAndThinkingSelection("
        let start = try #require(source.range(of: signature)?.lowerBound)
        let tail = source[start...]
        let end = tail.dropFirst().range(of: "\n    public func ")?.lowerBound ?? source.endIndex
        #expect(source[start..<end].contains("mutate("))
    }

    /// The strategy CAS save routes through `mutate(event:_:)`: a changed
    /// save emits exactly one `.strategy` event post-commit, an unchanged
    /// save's conditional `nil` emits nothing, and a CAS/validation throw
    /// inside the savepoint rolls back without emitting.
    @Test func wikiStrategySavePublicMutatorRoutesThroughMutate() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/WikiFSCore/Store/GRDBWikiStore.swift"),
            encoding: .utf8)
        let signature = "public func saveWikiStrategy("
        let start = try #require(source.range(of: signature)?.lowerBound)
        let tail = source[start...]
        let end = tail.dropFirst().range(of: "\n    public func ")?.lowerBound ?? source.endIndex
        #expect(source[start..<end].contains("mutate("))
    }

    /// The first-send title write MUST route through `mutate(event:_:)`: the
    /// conditional `false` result emits nothing, `true` emits exactly one
    /// `.chat .updated`, and a missing chat throws inside the savepoint so the
    /// rollback also emits nothing.
    @Test func chatTitleIfEmptyPublicMutatorRoutesThroughMutate() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/WikiFSCore/Store/GRDBWikiStore.swift"),
            encoding: .utf8)
        for signature in [
            "public func setChatTitleIfEmpty(",
            "public func setChatTitleIf(",
        ] {
            let start = try #require(source.range(of: signature)?.lowerBound)
            let tail = source[start...]
            let end = tail.dropFirst().range(of: "\n    public func ")?.lowerBound ?? source.endIndex
            let implementation = source[start..<end]
            #expect(
                implementation.contains("mutate(") || implementation.contains("setChatTitleIf("),
                "\(signature) must route through mutate (directly or via the CAS mutator)")
        }
    }
}
