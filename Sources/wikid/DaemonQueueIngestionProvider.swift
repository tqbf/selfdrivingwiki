import Foundation
import WikiFSCore
#if canImport(WikiFSEngine)
import WikiFSEngine
#endif

#if canImport(WikiFSEngine)

/// The daemon-layer implementation of `QueueIngestionProvider`. Mirrors
/// `AppQueueIngestionProvider` but talks to `GRDBWikiStore` directly — no
/// `WikiStoreModel`, no `FileProviderFacade`, no `SessionLookupBox`.
///
/// Unlike the app's `@MainActor` provider, this type is `@unchecked Sendable`.
/// It hops to the main actor when constructing + reading the `AgentLauncher`
/// (which is `@MainActor`).
final class DaemonQueueIngestionProvider: QueueIngestionProvider {
    private let containerDirectory: URL
    private let storeResolver: @Sendable (WikiID) -> GRDBWikiStore?
    private let launcherFactoryResolver: @Sendable (WikiID) async throws -> LauncherFactory
    private let queueStore: QueueStore
    private let resolveSelectedProvider: @Sendable () -> AgentProvider
    private let resolveProviderConfig: @Sendable () -> AgentProvidersConfig
    private let providerServices: any AgentProviderServices

    init(
        containerDirectory: URL,
        storeResolver: @escaping @Sendable (WikiID) -> GRDBWikiStore?,
        launcherFactoryResolver: @escaping @Sendable (WikiID) async throws -> LauncherFactory,
        queueStore: QueueStore,
        resolveSelectedProvider: @escaping @Sendable () -> AgentProvider,
        resolveProviderConfig: @escaping @Sendable () -> AgentProvidersConfig,
        providerServices: any AgentProviderServices
    ) {
        self.containerDirectory = containerDirectory
        self.storeResolver = storeResolver
        self.launcherFactoryResolver = launcherFactoryResolver
        self.queueStore = queueStore
        self.resolveSelectedProvider = resolveSelectedProvider
        self.resolveProviderConfig = resolveProviderConfig
        self.providerServices = providerServices
    }

    // MARK: - Readiness (#440, extended #635)

    func readiness() async -> String? {
        let config = resolveProviderConfig()
        if config.enabledProviders.isEmpty {
            let msg = "Agent is not available — no enabled agent provider. Re-enable the agent in Settings → Providers to retry."
            DebugLog.ingest("DaemonQueueIngestionProvider.readiness: NO ENABLED PROVIDER (providers=\(config.providers.count))")
            return msg
        }

        guard await providerServices.readiness() else {
            DebugLog.ingest("DaemonQueueIngestionProvider.readiness: provider runtime is unavailable")
            return "Agent provider runtime is unavailable. Try again after daemon startup, or configure an agent provider in Settings → Providers."
        }

        let provider = resolveSelectedProvider()
        let loginShellPath = await PathPreflight.loginShellPATH()
        // Issue #1279 AC.9: resolve FIRST through the shared production
        // resolver (login-shell PATH + the validated Bun locator fallback),
        // then hand the result to the pure message builder through its
        // injected seam.
        let resolved = await ProviderCommandResolver.resolveCommand(
            for: provider,
            searchPath: loginShellPath)
        let message = AgentLauncher.readinessMessage(
            for: provider,
            searchPath: loginShellPath,
            resolveCommand: { _ in resolved })
        if message != nil {
            DebugLog.ingest("DaemonQueueIngestionProvider.readiness: NOT READY provider=\(provider.id) label=\(provider.label)")
        }
        return message
    }

    // MARK: - QueueIngestionProvider

    func readiness(for item: QueueItem) async throws -> String? {
        if item.payload.lintPageIDs == nil, let store = storeResolver(item.wikiID),
           let prior = try store.ingestionWorkspace(for: item.id) {
            switch prior.status {
            case .merged, .conflicted, .merging: return nil
            case .abandoned where prior.attempt >= item.attempt: return nil
            default: break
            }
        }
        return await readiness()
    }

    func runIngestion(
        wikiID: WikiID,
        sourceIDs: [SourceID],
        attemptID: QueueAttemptID,
        onProgress: @escaping @Sendable (String) -> Void,
        onTranscript: (@Sendable (AgentEvent) -> Void)?,
        onUsage: (@Sendable (SessionUsage?) -> Void)?,
        onLiveUsage: (@Sendable (SessionUsage) -> Void)?,
        onLogPaths: (@Sendable (URL?, URL?) -> Void)?,
        onPendingPermission: (@Sendable (PendingPermission?) -> Void)?,
        onReport: (@Sendable (QueueReportMutation) -> Void)?
    ) async throws {
        guard let store = storeResolver(wikiID) else {
            throw QueueIngestionError.spawnFailed("No store for wikiID=\(wikiID.rawValue)")
        }

        guard !sourceIDs.isEmpty else {
            throw QueueIngestionError.noSources
        }

        let queueItemID = attemptID.itemID
        // The CANCELLING close's stop-fact (contract § Cancellation:
        // "CANCELLED once the attempt is provably stopped"). Any failure
        // BEFORE this run's merge commits is durable proof the attempt
        // committed nothing. The flag flips the moment a merge commits —
        // including a resumed prior-merged workspace — so a failure after a
        // commit never writes the stop-fact; there the settle's publication
        // row (or, if its best-effort write failed, no proof at all)
        // decides: SUCCEEDED or NEEDS_REVIEW, never CANCELLED over
        // committed pages.
        var mergeCommitted = false
        defer {
            if !mergeCommitted {
                Self.recordStoppedBeforePublication(
                    queueStore: queueStore, queueItemID: queueItemID)
            }
        }
        let prior = try store.ingestionWorkspace(for: queueItemID)
        if let prior {
            switch prior.status {
            case .merged:
                mergeCommitted = true
                let staged = Dictionary(prior.sources.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
                onReport?(QueueIngestionReporting.stagingMutation(requested: sourceIDs.map { id in
                    (id, staged[id].map { .staged(name: $0) } ?? .bytesUnavailable)
                }))
                try finishIngestion(store: store, staged: prior.sources, sourceIDs: sourceIDs, usage: nil, onReport: onReport)
                return
            case .open:
                break
            case .abandoned where prior.attempt < attemptID.attempt:
                break
            case .conflicted:
                // A re-dispatch meets a conflicted workspace in two states.
                // The committed-resolution republish window (restart row 3's
                // enqueued republish): the resolve flow recorded its receipts
                // and requeued the job, and the crash ate the RPC before the
                // republish entered. The contract republishes WITHOUT a new
                // agent run (§ Conflict resolution: "The server republishes
                // without a new agent run") — driving the same re-merge the
                // resolve flow drives, from the workspace whose proposal
                // carries the resolutions. Re-running the agent here would
                // begin a REPLACED empty workspace and discard the committed
                // resolutions.
                if Self.committedResolutionRepublishReady(
                    store: store, queueStore: queueStore,
                    workspaceID: prior.id, queueItemID: queueItemID) {
                    let outcome: WorkspaceMergeOutcome
                    do {
                        outcome = try store.workspaceRetryMergeRecordingVersions(
                            workspaceID: prior.id)
                    } catch {
                        // A re-merge that parks new conflicts records them
                        // and moves the job to AWAITING_INPUT before the
                        // failure lands — the same hook the first
                        // publication uses.
                        if try store.workspaceSummary(id: prior.id)?.status == .conflicted {
                            Self.recordIngestionConflicts(
                                store: store, queueStore: queueStore,
                                workspaceID: prior.id, queueItemID: queueItemID)
                        }
                        throw error
                    }
                    mergeCommitted = true
                    Self.recordIngestionPublication(
                        store: store, queueStore: queueStore,
                        queueItemID: queueItemID, outcome: outcome)
                    try finishIngestion(
                        store: store, staged: prior.sources, sourceIDs: sourceIDs,
                        usage: nil, onReport: onReport)
                    return
                }
                throw WikiStoreError.unexpected("Resolve the conflicts in ingestion workspace \(prior.id.rawValue) before retrying.")
            case .abandoned, .merging:
                // Restart rows 2/6: this stage started without a proven
                // checkpoint (an abandoned or mid-merge workspace at or after
                // the current attempt cannot be resumed), so the server
                // cannot prove what the interrupted step did. Record the
                // job's NEEDS_REVIEW BEFORE the run fails: the engine's
                // mirror cannot overwrite it (NEEDS_REVIEW → FAILED is not a
                // legal transition), so the ledger composes the recovery
                // verdict with the item's failed settlement. Best-effort: a
                // ledger failure is logged and must not mask the run's error.
                Self.recordNeedsReviewWithoutCheckpoint(
                    queueStore: queueStore, queueItemID: queueItemID)
                throw WikiStoreError.unexpected("Cannot resume ingestion workspace \(prior.id.rawValue) (\(prior.status.rawValue)).")
            }
        }
        DebugLog.ingest("DaemonQueueIngestionProvider.runIngestion: begin count=\(sourceIDs.count)")

        let launcher = try await makeLauncher(wikiID: wikiID)

        let stateMarkdown = try daemonStateMarkdown(from: store)

        var sources: [OperationRequest.StagedSource] = []
        var stagedSources: [GRDBWikiStore.IngestionSource] = []
        var stagingOutcomes: [(id: SourceID, outcome: QueueIngestionReporting.StagingOutcome)] = []
        stagingOutcomes.reserveCapacity(sourceIDs.count)
        let allSources = try store.listSources()
        for sourceID in sourceIDs {
            guard let source = allSources.first(where: { $0.id == sourceID }),
                  let bytes = DebugLog.trying("sourceContent", operation: { try store.sourceContent(id: sourceID) })
            else {
                DebugLog.ingest("DaemonQueueIngestionProvider: skipping \(sourceID.rawValue) — source or bytes missing")
                stagingOutcomes.append((id: sourceID, outcome: .bytesUnavailable))
                continue
            }

            let head = DebugLog.trying("processedMarkdownHead", operation: { try store.processedMarkdownHead(sourceID: source.id) })
            let staged = Self.stagedBytesAndExt(
                for: source,
                originalBytes: bytes,
                processedMarkdownHead: head,
                registeredInputs: store.registeredExtractionInputs)
            if staged.ext == "md" && staged.bytes != bytes {
                DebugLog.extraction("DaemonQueueIngestionProvider: reusing markdown for \(source.filename) (\(head?.origin.rawValue ?? "?"))")
            }

            stagedSources.append(.init(source))
            sources.append(OperationRequest.StagedSource(
                bytes: staged.bytes,
                ext: staged.ext,
                displayPath: ingestSourcePath(for: source),
                name: source.effectiveName,
                sourceID: source.id
            ))
            stagingOutcomes.append((id: sourceID, outcome: .staged(name: source.effectiveName)))
        }

        // Report the ACTUAL staging facts: prepared vs skipped counts come
        // from this collection, never from the request.
        onReport?(QueueIngestionReporting.stagingMutation(requested: stagingOutcomes))

        guard !sources.isEmpty else {
            throw QueueIngestionError.noSources
        }

        DebugLog.ingest("DaemonQueueIngestionProvider: handing off \(sources.count) source(s)")

        let selectedProvider = resolveSelectedProvider()
        let providerLabel = selectedProvider.label
        // The ACTUAL provider selected at launch — never the scheduler's
        // capacity bucket (`default-ingest`).
        onReport?(QueueIngestionReporting.launchMutation(providerID: selectedProvider.id))
        onReport?(QueueIngestionReporting.runningMutation())

        try Task.checkCancellation()
        let workspaceID = try store.beginIngestionWorkspace(for: attemptID, sources: stagedSources, replacing: prior?.id)
        await launcher.run(
            request: .ingest(sources: sources, stateMarkdown: stateMarkdown),
            wikiID: wikiID,
            wikiRoot: "",
            systemPrompt: SystemPrompt.defaultBody,
            wikictlDirectory: HelpersLocation.wikictlDirectory,
            ingestingSourceIDs: Set(sourceIDs),
            workspaceID: workspaceID,
            queueItemID: queueItemID,
            queueStore: queueStore,
            onEvent: onTranscript,
            onLiveUsage: onLiveUsage,
            onPendingPermission: onPendingPermission,
            providerLabel: providerLabel,
            onLock: { },
            onUnlock: { DarwinNotifier.postChange() }
        )
        await launcher.awaitProviderRelease()

        let results = await launcherResults(launcher)
        onUsage?(results.usage)
        onLogPaths?(results.logURL, results.debugURL)
        // Validate FIRST: an unsuccessful agent end leaves the report at its
        // running phase with the job lifecycle carrying the failure — the
        // report never claims a completion that validate rejected.
        let mergeOutcome: WorkspaceMergeOutcome
        do {
            mergeOutcome = try Self.publishIngestion(in: store, workspaceID: workspaceID) {
                try validateLauncherResults(results)
            }
            mergeCommitted = true
        } catch {
            // A publication conflict is not a failure for the JOB: record
            // the conflicts and move the job to AWAITING_INPUT before the
            // queue failure lands (the item keeps today's failed state for
            // the queue UI; the mirror cannot downgrade the job).
            if try store.workspaceSummary(id: workspaceID)?.status == .conflicted {
                Self.recordIngestionConflicts(
                    store: store, queueStore: queueStore, workspaceID: workspaceID,
                    queueItemID: queueItemID)
            }
            throw error
        }
        Self.recordIngestionPublication(
            store: store, queueStore: queueStore, queueItemID: queueItemID,
            outcome: mergeOutcome)
        DarwinNotifier.postChange()
        try finishIngestion(store: store, staged: stagedSources, sourceIDs: sourceIDs, usage: results.usage, onReport: onReport)
    }

    private func finishIngestion(
        store: GRDBWikiStore, staged: [GRDBWikiStore.IngestionSource], sourceIDs: [SourceID],
        usage: SessionUsage?, onReport: (@Sendable (QueueReportMutation) -> Void)?
    ) throws {
        defer { DarwinNotifier.postChange() }
        for source in staged {
            try store.markIngestionSource(source)
        }
        // Snapshot the actual post-run citation evidence into the durable job.
        // A snapshot read failure is logged but does not rewrite the successful
        // agent outcome; nil remains distinguishable from a recorded empty set.
        let outputs: [QueueRecordedOutputPage]?
        do {
            outputs = try store.pagesCitingSources(
                sourceIDs: sourceIDs,
                limit: QueueRecordedOutputLimits.maxRows
            ).map { QueueRecordedOutputPage(pageID: $0.pageID, title: $0.title) }
        } catch {
            DebugLog.store("DaemonQueueIngestionProvider: output snapshot failed: \(error)")
            outputs = nil
        }
        // Per-source ingestion completion is NOT inferred from agent exit or
        // merge success: targets stay `.submitted`; only the run phase closes.
        onReport?(QueueIngestionReporting.agentCompletionMutation(
            operation: .ingest,
            usage: usage,
            outputs: outputs))
    }

    // MARK: - Lint

    func runLint(
        wikiID: WikiID,
        queueItemID: QueueItem.ID,
        onProgress: @escaping @Sendable (String) -> Void,
        onTranscript: (@Sendable (AgentEvent) -> Void)?,
        onUsage: (@Sendable (SessionUsage?) -> Void)?,
        onLiveUsage: (@Sendable (SessionUsage) -> Void)?,
        onLogPaths: (@Sendable (URL?, URL?) -> Void)?,
        onPendingPermission: (@Sendable (PendingPermission?) -> Void)?,
        onReport: (@Sendable (QueueReportMutation) -> Void)?
    ) async throws {
        guard let store = storeResolver(wikiID) else {
            throw QueueIngestionError.spawnFailed("No store for wikiID=\(wikiID.rawValue)")
        }
        let launcher = try await makeLauncher(wikiID: wikiID)

        DebugLog.ingest("DaemonQueueIngestionProvider.runLint: begin wikiID=\(wikiID.rawValue)")

        let stateMarkdown = try daemonStateMarkdown(from: store)
        let selectedProvider = resolveSelectedProvider()
        let providerLabel = selectedProvider.label
        onReport?(QueueIngestionReporting.launchMutation(providerID: selectedProvider.id))
        onReport?(QueueIngestionReporting.runningMutation())

        await runLintAgent(
            request: .lint(stateMarkdown: stateMarkdown),
            launcher: launcher,
            wikiID: wikiID,
            queueItemID: queueItemID,
            providerLabel: providerLabel,
            onTranscript: onTranscript,
            onLiveUsage: onLiveUsage,
            onPendingPermission: onPendingPermission)
        let results = await launcherResults(launcher)
        onUsage?(results.usage)
        onLogPaths?(results.logURL, results.debugURL)
        try validateLauncherResults(results)
        // Whole-wiki scope stays a marker; agent completion carries NO typed
        // page findings — availability is notReported, never zero.
        onReport?(QueueIngestionReporting.agentCompletionMutation(
            operation: .lint,
            usage: results.usage))
    }

    func runLintPages(
        wikiID: WikiID,
        pageIDs: [PageID],
        queueItemID: QueueItem.ID,
        onProgress: @escaping @Sendable (String) -> Void,
        onTranscript: (@Sendable (AgentEvent) -> Void)?,
        onUsage: (@Sendable (SessionUsage?) -> Void)?,
        onLiveUsage: (@Sendable (SessionUsage) -> Void)?,
        onLogPaths: (@Sendable (URL?, URL?) -> Void)?,
        onPendingPermission: (@Sendable (PendingPermission?) -> Void)?,
        onReport: (@Sendable (QueueReportMutation) -> Void)?
    ) async throws {
        guard let store = storeResolver(wikiID) else {
            throw QueueIngestionError.spawnFailed("No store for wikiID=\(wikiID.rawValue)")
        }
        let launcher = try await makeLauncher(wikiID: wikiID)

        DebugLog.ingest("DaemonQueueIngestionProvider.runLintPages: begin wikiID=\(wikiID.rawValue) pages=\(pageIDs.count)")

        let allPages = try store.listPages(sortBy: .lastUpdated)
        let pages: [(id: PageID, title: String)] = pageIDs.compactMap { id in
            guard let s = allPages.first(where: { $0.id == id }) else { return nil }
            return (id: id, title: s.title)
        }
        // The requested IDs stay the report scope even though the agent
        // request joins titles; unresolvable pages are recorded skipped.
        onReport?(QueueIngestionReporting.lintPagesStagingMutation(
            resolved: pages,
            requested: pageIDs))

        let combinedTitle = pages.map(\.title).joined(separator: ", ")
        let stateMarkdown = try daemonStateMarkdown(from: store)
        let selectedProvider = resolveSelectedProvider()
        let providerLabel = selectedProvider.label
        onReport?(QueueIngestionReporting.launchMutation(providerID: selectedProvider.id))
        onReport?(QueueIngestionReporting.runningMutation())

        await runLintAgent(
            request: .lintPage(
                pageTitle: combinedTitle,
                brokenLinks: [],
                stateMarkdown: stateMarkdown),
            launcher: launcher,
            wikiID: wikiID,
            queueItemID: queueItemID,
            providerLabel: providerLabel,
            onTranscript: onTranscript,
            onLiveUsage: onLiveUsage,
            onPendingPermission: onPendingPermission)
        let results = await launcherResults(launcher)
        onUsage?(results.usage)
        onLogPaths?(results.logURL, results.debugURL)
        try validateLauncherResults(results)
        // No typed page findings/checked-page callback exists — completion
        // availability stays notReported (never zero findings).
        onReport?(QueueIngestionReporting.agentCompletionMutation(
            operation: .lint,
            usage: results.usage))
    }

    // MARK: - Private

    private func makeLauncher(wikiID: WikiID) async throws -> AgentLauncher {
        let factory = try await launcherFactoryResolver(wikiID)
        return await MainActor.run {
            let launcher = factory(wikiID: wikiID).launcher
            // Wiki strategies phase 4: the shared production LauncherFactory
            // already wires the store-backed plan-validation resolver; this
            // backstop guarantees the daemon ingest path resolves titles
            // through the daemon's own store for THIS wiki even when a test
            // substitutes the factory. Idempotent with the factory wiring
            // (both use `resolveTitleToID`). An unresolvable store leaves the
            // seam as the factory set it — validation never silently selects
            // a winner.
            if let store = storeResolver(wikiID) {
                launcher.planValidationResolveTitle = { title in
                    try store.resolveTitleToID(title)
                }
            }
            return launcher
        }
    }

    private struct LauncherResults {
        let usage: SessionUsage?
        let logURL: URL?
        let debugURL: URL?
        let exitStatus: Int32?
        /// #1364: the launcher's stated turn-failure fact
        /// (`runTurnFailureFact`) — no failure, one recovered by a later
        /// clean turn end, or one never recovered. NOT the sticky
        /// `runHadTurnFailure`.
        let turnFailure: QueueIngestionTurnFailureFact
        let preflightError: String?
    }

    private func launcherResults(_ launcher: AgentLauncher) async -> LauncherResults {
        await MainActor.run {
            LauncherResults(
                usage: launcher.runTotalUsage,
                logURL: launcher.logFileURL,
                debugURL: launcher.debugFolderURL,
                exitStatus: launcher.exitStatus,
                turnFailure: launcher.runTurnFailureFact,
                preflightError: launcher.preflightError)
        }
    }

    static func publishIngestion(
        in store: GRDBWikiStore, workspaceID: WorkspaceID, validate: () throws -> Void
    ) throws -> WorkspaceMergeOutcome {
        var outcome: WorkspaceMergeOutcome = WorkspaceMergeOutcome(pageCommits: [], indexVersion: nil)
        do {
            try validate()
            try Task.checkCancellation()
            outcome = try store.workspaceMergeRecordingVersions(workspaceID: workspaceID)
        } catch {
            do {
                if Task.isCancelled {
                    try store.discardCancelledIngestion(workspaceID: workspaceID)
                } else {
                    try store.abandonWorkspace(id: workspaceID)
                }
            } catch {
                DebugLog.ingest("Could not abandon workspace \(workspaceID.rawValue): \(error)")
            }
            throw error
        }
        // A clean no-op and a conflict both leave an empty commit set. Keep conflicts for resolution.
        guard try store.workspaceSummary(id: workspaceID)?.status == .merged else {
            throw WikiStoreError.unexpected("Ingestion workspace \(workspaceID.rawValue) did not merge. Check for conflicts.")
        }
        return outcome
    }

    /// The publication hit merge conflicts: a conflict is not (yet) a
    /// failure for the JOB (contract § Conflict resolution). Record the
    /// job's conflicts (texts copied in, review tokens computed) and move
    /// the job to `AWAITING_INPUT` — the job is the record of truth (D7) —
    /// BEFORE the run rethrows and the engine marks the item failed. The
    /// queue item keeps today's failure state for the queue UI; the engine's
    /// mirror cannot downgrade the job (AWAITING_INPUT → FAILED is not a
    /// legal transition), so the ledger stays coherent. Best-effort: a
    /// ledger failure is logged and must not mask the workspace state.
    static func recordIngestionConflicts(
        store: GRDBWikiStore, queueStore: QueueStore, workspaceID: WorkspaceID,
        queueItemID: QueueItem.ID
    ) {
        do {
            guard let job = try queueStore.job(forQueueItemID: queueItemID) else { return }
            let reviews = try store.workspaceConflictReviews(workspaceID: workspaceID)
            let inputs = reviews.map { review in
                QueueStore.JobConflictInput(
                    targetPageID: review.pageID, title: nil, baseText: review.base,
                    currentText: review.main, proposedText: review.proposed)
            }
            guard !inputs.isEmpty else { return }
            _ = try queueStore.recordJobConflicts(
                jobID: job.id, workspaceID: workspaceID, conflicts: inputs)
            _ = try queueStore.setJobState(job.id, to: .awaitingInput)
        } catch {
            DebugLog.ingest(
                "Could not record ingestion conflicts on the job ledger: \(error)")
        }
    }

    /// Record the attempt's durable stop-fact: this run failed BEFORE its
    /// merge committed, so the workspace's staged (or rolled-back) state is
    /// final and nothing was published. The `CANCELLING` settle reads this
    /// fact (``QueueStore.stoppedBeforePublicationOutcome``) to close the
    /// job `CANCELLED` — without it a failed attempt with no publication row
    /// is "without proof" (`NEEDS_REVIEW`), never `CANCELLED` over pages
    /// that may have committed. Idempotent (the attempt row is an upsert).
    /// Best-effort: a ledger failure here must not mask the run's own error.
    static func recordStoppedBeforePublication(
        queueStore: QueueStore, queueItemID: QueueItem.ID
    ) {
        do {
            guard let job = try queueStore.job(forQueueItemID: queueItemID),
                let item = try queueStore.getItem(queueItemID) else {
                return
            }
            try queueStore.recordJobAttempt(
                jobID: job.id, attempt: item.attempt, queueItemID: queueItemID,
                startedAt: nil,
                finishedAt: Int64(Date().timeIntervalSince1970 * 1000),
                outcome: QueueStore.stoppedBeforePublicationOutcome)
        } catch {
            DebugLog.ingest(
                "Could not record the stopped-before-publication fact for \(queueItemID.rawValue): \(error)")
        }
    }

    /// The committed-resolution republish window, as the provider sees it on
    /// a re-dispatch: every conflict review on the workspace is resolved
    /// (the proposal is final) and the ledger agrees (no unresolved
    /// conflict, at least one resolution receipt). Recovery requeued such a
    /// job as a fresh attempt; the provider answers that attempt with the
    /// merge-only republish — no agent run.
    static func committedResolutionRepublishReady(
        store: GRDBWikiStore, queueStore: QueueStore,
        workspaceID: WorkspaceID, queueItemID: QueueItem.ID
    ) -> Bool {
        do {
            guard try store.workspaceConflictReviews(workspaceID: workspaceID).isEmpty else {
                return false
            }
            guard let job = try queueStore.job(forQueueItemID: queueItemID) else {
                return false
            }
            guard try queueStore.jobConflicts(jobID: job.id, status: .unresolved).isEmpty else {
                return false
            }
            let receipts = try queueStore.resolutionReceipts(jobID: job.id)
            return !receipts.isEmpty
        } catch {
            DebugLog.ingest(
                "Could not read the committed-resolution republish window for \(queueItemID.rawValue): \(error)")
            return false
        }
    }

    /// Record the job's `NEEDS_REVIEW` for a stage that started without a
    /// proven checkpoint (restart rows 2/6): the ledger's verdict an
    /// unresumable prior workspace must compose with the item's failed
    /// settlement. `RUNNING → NEEDS_REVIEW` is a legal transition; the
    /// engine's later mirror write (`.failed`) is not legal FROM
    /// `NEEDS_REVIEW` and no-ops, so the verdict survives the settlement.
    /// Best-effort, the same as the other ledger hooks: a failure is logged
    /// and must not mask the run's own error.
    static func recordNeedsReviewWithoutCheckpoint(
        queueStore: QueueStore, queueItemID: QueueItem.ID
    ) {
        do {
            guard let job = try queueStore.job(forQueueItemID: queueItemID) else {
                return
            }
            _ = try queueStore.setJobState(job.id, to: .needsReview)
        } catch {
            DebugLog.ingest(
                "Could not record NEEDS_REVIEW without a proven checkpoint for \(queueItemID.rawValue): \(error)")
        }
    }

    /// A clean publication: record what committed on the job's change log
    /// (contract § Publication — the whole page set; KeepCurrent targets
    /// never appear because they resolve before this path). The page versions
    /// and the index version come from the merge's own commit record
    /// (``WorkspaceMergeOutcome`` — captured inside the merge transaction),
    /// never from a later head read. Best-effort, the same as the conflict
    /// hook.
    static func recordIngestionPublication(
        store: GRDBWikiStore, queueStore: QueueStore, queueItemID: QueueItem.ID,
        outcome: WorkspaceMergeOutcome
    ) {
        do {
            guard let job = try queueStore.job(forQueueItemID: queueItemID),
                  !outcome.pageCommits.isEmpty || outcome.indexVersion != nil else {
                return
            }
            // The merge's committed version IS the page-version id. The
            // ledger's JSON record carries it as a page id string until the
            // ledger grows its own page-version namespace (the raw ULID is
            // the compatibility contract).
            var targets: [JobPublicationTarget] = outcome.pageCommits.map {
                .page(
                    pageID: $0.pageID,
                    versionID: PageID(rawValue: $0.versionID.rawValue))
            }
            if let indexVersion = outcome.indexVersion {
                targets.append(.index(version: indexVersion))
            }
            try queueStore.recordJobPublication(jobID: job.id, changes: targets)
        } catch {
            DebugLog.ingest(
                "Could not record the ingestion publication on the job ledger: \(error)")
        }
    }

    private func validateLauncherResults(_ results: LauncherResults) throws {
        try Self.validateLauncherOutcome(
            exitStatus: results.exitStatus,
            preflightError: results.preflightError,
            turnFailure: results.turnFailure)
    }

    /// The daemon host's seam over the shared #1354 contract
    /// (`QueueIngestionOutcomeValidator`). Static + internal so tests pin
    /// that THIS host routes through the contract without standing up the
    /// full provider.
    static func validateLauncherOutcome(
        exitStatus: Int32?,
        preflightError: String?,
        turnFailure: QueueIngestionTurnFailureFact
    ) throws {
        try QueueIngestionOutcomeValidator.validate(
            exitStatus: exitStatus,
            preflightError: preflightError,
            turnFailure: turnFailure)
    }

    private func runLintAgent(
        request: OperationRequest,
        launcher: AgentLauncher,
        wikiID: WikiID,
        queueItemID: QueueItem.ID,
        providerLabel: String?,
        onTranscript: (@Sendable (AgentEvent) -> Void)?,
        onLiveUsage: (@Sendable (SessionUsage) -> Void)?,
        onPendingPermission: (@Sendable (PendingPermission?) -> Void)?
    ) async {
        await launcher.run(
            request: request,
            wikiID: wikiID,
            wikiRoot: "",
            systemPrompt: SystemPrompt.defaultBody,
            wikictlDirectory: HelpersLocation.wikictlDirectory,
            ingestingSourceIDs: [],
            workspaceID: nil,
            queueItemID: queueItemID,
            queueStore: queueStore,
            onEvent: onTranscript,
            onLiveUsage: onLiveUsage,
            onPendingPermission: onPendingPermission,
            providerLabel: providerLabel,
            onLock: { },
            onUnlock: { DarwinNotifier.postChange() }
        )
        await launcher.awaitProviderRelease()
    }

    private func daemonStateMarkdown(from store: GRDBWikiStore) throws -> String {
        try DaemonWikiState.stateMarkdown(from: store)
    }

    private func ingestSourcePath(for source: SourceSummary) -> String {
        let leaf = FilenameEscaping.byIDSourceFilename(sourceID: source.id, ext: source.ext)
        return "sources/by-id/\(leaf)"
    }

    /// The pure half of the staging decision: what (bytes, ext) should the
    /// staging path hand the agent for this source? Mirrors
    /// `AppQueueIngestionProvider._stagedBytesAndExt` exactly (PR2 §5.6).
    private static func stagedBytesAndExt(
        for source: SourceSummary,
        originalBytes: Data,
        processedMarkdownHead: SourceMarkdownVersion?,
        registeredInputs: RegisteredExtractionInputs
    ) -> (bytes: Data, ext: String) {
        let kind = ContentKind.resolve(
            mimeType: source.mimeType,
            provider: nil,
            ext: source.ext,
            registeredInputs: registeredInputs)
        guard kind.capabilities.hasFileExtractionBackend,
              let head = processedMarkdownHead,
              let markdownBytes = head.content.data(using: .utf8) else {
            return (originalBytes, source.ext)
        }
        return (markdownBytes, "md")
    }
}

#endif
