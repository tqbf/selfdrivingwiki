import Foundation
#if canImport(CSQLite)
import CSQLite
#else
import SQLite3
#endif
import Testing
@testable import WikiFSCore

/// Tests for the job ledger of the single-application-api plan (Phase 1,
/// decision D7): the v12 schema, the `JobId` linkage on import queue items,
/// the queue→job state mirroring, and the `SubmitJob` submission receipt.
///
/// Each test opens a real `queue.sqlite` in a unique temp directory,
/// mirroring the `QueueStoreTests` pattern.
@Suite
struct JobLedgerTests {

    // MARK: - Persistence across reopen

    @Test func ledgerWritesSurviveStoreReopen() throws {
        let url = tempDatabaseURL()
        let wiki = WikiID(rawValue: "01JLEDGERREOPENWIKI00000")
        let caller = CallerID(rawValue: "app")
        let submission = SubmissionID(rawValue: "01JLEDGERSUBMISSION0000")

        let first = try QueueStore(databaseURL: url)
        let item = try first.enqueue(QueueItemRequest(
            queue: .extraction, wikiID: wiki,
            payload: QueueItemPayload(sourceIDs: [SourceID(rawValue: "01JLEDGERSOURCE000000")])))
        let jobID = try #require(item.jobID, "import enqueue must carry a JobID")
        let receipt = try first.recordSubmissionReceipt(
            callerID: caller, wikiID: wiki, submissionID: submission, jobID: jobID)
        let attempt = JobAttemptRecord(
            jobID: jobID, attempt: 0, queueItemID: item.id,
            startedAt: 1_000, finishedAt: 2_000, outcome: "published")
        try first.recordJobAttempt(
            jobID: jobID, attempt: attempt.attempt, queueItemID: attempt.queueItemID,
            startedAt: attempt.startedAt, finishedAt: attempt.finishedAt, outcome: attempt.outcome)
        let resolution = try first.recordResolutionReceipt(
            jobID: jobID, target: "01JLEDGERPAGE000000000000", reviewedRevision: "rev-1",
            choiceDigest: "digest-1")
        first.close()

        let reopened = try QueueStore(databaseURL: url)
        defer { reopened.close() }

        let job = try #require(try reopened.job(for: jobID))
        #expect(job.wikiID == wiki)
        #expect(job.state == .queued)
        #expect(job.intent == .convert)
        #expect(try reopened.job(forQueueItemID: item.id) == job)
        #expect(try reopened.jobs(wikiID: wiki).map(\.id) == [jobID])
        #expect(try #require(
            try reopened.submissionReceipt(callerID: caller, wikiID: wiki, submissionID: submission)) == receipt)
        #expect(try reopened.jobAttempts(jobID: jobID) == [attempt])
        #expect(try reopened.resolutionReceipts(jobID: jobID) == [resolution])
    }

    // MARK: - Change log (Phase 2, v13)

    @Test func everyJobStateWriteAppendsChangeRowInSameTransaction() throws {
        let url = tempDatabaseURL()
        let store = try QueueStore(databaseURL: url)
        defer { store.close() }
        let wiki = WikiID(rawValue: "01JCHANGELOGWIKI00000000")
        let item = try store.enqueue(QueueItemRequest(
            queue: .ingestion, wikiID: wiki, payload: QueueItemPayload(sourceIDs: [])))
        let jobID = try #require(item.jobID)

        // The enqueue's creation write already opened the log at QUEUED.
        try store.markRunning(id: item.id, providerID: ProviderID(rawValue: "p"))
        try store.markFailed(id: item.id, error: "boom")

        let changes = try store.jobChanges(jobID: jobID)
        #expect(changes.map(\.state) == [.queued, .running, .failed])
        #expect(changes.map(\.sequence) == [1, 2, 3])
        #expect(changes.allSatisfy { $0.changedAt > 0 })
        // The log agrees with the job row.
        #expect(try store.job(for: jobID)?.state == .failed)
    }

    @Test func changeRowsSurviveStoreReopen() throws {
        let url = tempDatabaseURL()
        let first = try QueueStore(databaseURL: url)
        let wiki = WikiID(rawValue: "01JCHANGELOGREOPEN000000")
        let item = try first.enqueue(QueueItemRequest(
            queue: .extraction, wikiID: wiki, payload: QueueItemPayload(sourceIDs: [])))
        let jobID = try #require(item.jobID)
        try first.markRunning(id: item.id, providerID: ProviderID(rawValue: "p"))
        try first.markCompleted(id: item.id)
        let before = try first.jobChanges(jobID: jobID)
        first.close()

        let reopened = try QueueStore(databaseURL: url)
        defer { reopened.close() }
        #expect(try reopened.jobChanges(jobID: jobID) == before)
        #expect(try reopened.jobChanges(jobID: jobID).map(\.state) ==
            [.queued, .running, .succeeded])
    }

    @Test func publicationDetailRowRecordsCommittedTargets() throws {
        let url = tempDatabaseURL()
        let store = try QueueStore(databaseURL: url)
        defer { store.close() }
        let wiki = WikiID(rawValue: "01JPUBROWWIKI000000000")
        let item = try store.enqueue(QueueItemRequest(
            queue: .ingestion, wikiID: wiki, payload: QueueItemPayload(sourceIDs: [])))
        let jobID = try #require(item.jobID)
        let pageID = PageID(rawValue: "01JPUBPAGE000000000000000")
        try store.recordJobPublication(jobID: jobID, changes: [
            .page(pageID: pageID, versionID: nil), .index(version: 4),
        ])
        let changes = try store.jobChanges(jobID: jobID)
        let detailRow = try #require(changes.last)
        let detail = try JSONDecoder().decode(
            JobPublicationDetail.self, from: Data(detailRow.detail!.utf8))
        #expect(detail.changes == [.page(pageID: pageID, versionID: nil), .index(version: 4)])
    }

    // MARK: - CANCELLING (contract § Cancellation + restart recovery)

    @Test func cancelOfRunningJobRecordsCancellingThenSettlesCancelled() throws {
        let url = tempDatabaseURL()
        let store = try QueueStore(databaseURL: url)
        defer { store.close() }
        let wiki = WikiID(rawValue: "01JCANCELLINGWIKI0000000")
        let item = try store.enqueue(QueueItemRequest(
            queue: .ingestion, wikiID: wiki, payload: QueueItemPayload(sourceIDs: [])))
        let jobID = try #require(item.jobID)
        try store.markRunning(id: item.id, providerID: ProviderID(rawValue: "worker"))

        // The cancel write settles the item AND records CANCELLING on the
        // job in ONE transaction — never CANCELLED while the attempt's
        // worker may still commit.
        try store.markCancelled(id: item.id)
        #expect(try store.getItem(item.id)?.state == .cancelled)
        let cancelling = try #require(try store.job(for: jobID))
        #expect(cancelling.state == .cancelling)

        // The provider's durable stop-fact: the attempt failed BEFORE its
        // merge committed (the ingestion provider records this on every
        // pre-merge failure path).
        try store.recordJobAttempt(
            jobID: jobID, attempt: try #require(try store.getItem(item.id)).attempt,
            queueItemID: item.id, startedAt: nil, finishedAt: nil,
            outcome: QueueStore.stoppedBeforePublicationOutcome)

        // The worker settles without a publication: the attempt is provably
        // stopped AND proven not committed (stop-fact present) → CANCELLED.
        let closed = try #require(
            try store.settleCancellingJob(jobID: jobID, attemptSucceeded: false))
        #expect(closed == .cancelled)
        #expect(try store.job(for: jobID)?.state == .cancelled)
        // The whole lifecycle is in the log, in order, one row per write.
        let changes = try store.jobChanges(jobID: jobID)
        #expect(changes.map(\.state) == [.queued, .running, .cancelling, .cancelled])
        #expect(changes.map(\.sequence) == [1, 2, 3, 4])
        #expect(changes.suffix(2).allSatisfy { $0.detail == nil })
    }

    @Test func cancellingIngestionJobWithoutProofClosesNeedsReview() throws {
        let url = tempDatabaseURL()
        let store = try QueueStore(databaseURL: url)
        defer { store.close() }
        let wiki = WikiID(rawValue: "01JCANCELNRWIKI00000000")
        let item = try store.enqueue(QueueItemRequest(
            queue: .ingestion, wikiID: wiki, payload: QueueItemPayload(sourceIDs: [])))
        let jobID = try #require(item.jobID)
        try store.markRunning(id: item.id, providerID: ProviderID(rawValue: "worker"))
        try store.markCancelled(id: item.id)

        // The worker settled as a failure with NO commit proof: no
        // publication row (the best-effort record can fail after the merge
        // committed) and no stop-fact (the attempt's provider state is
        // unknown to the ledger). "Without proof" is NEEDS_REVIEW — never
        // CANCELLED, which claims "nothing published".
        let closed = try #require(
            try store.settleCancellingJob(jobID: jobID, attemptSucceeded: false))
        #expect(closed == .needsReview)
        #expect(try store.job(for: jobID)?.state == .needsReview)
        // Still one logged transition per write (CANCELLING → NEEDS_REVIEW
        // is a contract transition).
        #expect(try store.jobChanges(jobID: jobID).map(\.state) ==
            [.queued, .running, .cancelling, .needsReview])
    }

    @Test func cancellingConvertJobSettlesCancelledWithoutAStopFact() throws {
        let url = tempDatabaseURL()
        let store = try QueueStore(databaseURL: url)
        defer { store.close() }
        let wiki = WikiID(rawValue: "01JCANCELCVWIKI00000000")
        let item = try store.enqueue(QueueItemRequest(
            queue: .extraction, wikiID: wiki, payload: QueueItemPayload(sourceIDs: [])))
        let jobID = try #require(item.jobID)
        try store.markRunning(id: item.id, providerID: ProviderID(rawValue: "worker"))
        try store.markCancelled(id: item.id)
        // A conversion publishes no pages: any stopped attempt is trivially
        // proven not committed (source and Markdown commit separately and
        // stay readable), so CANCELLED needs no stop-fact.
        let closed = try #require(
            try store.settleCancellingJob(jobID: jobID, attemptSucceeded: false))
        #expect(closed == .cancelled)
        #expect(try store.job(for: jobID)?.state == .cancelled)
    }

    @Test func cancellingJobSettlesSucceededWhenPublicationRowProvesCommit() throws {
        let url = tempDatabaseURL()
        let store = try QueueStore(databaseURL: url)
        defer { store.close() }
        let wiki = WikiID(rawValue: "01JCANCELSEEDWIKI0000000")
        let item = try store.enqueue(QueueItemRequest(
            queue: .ingestion, wikiID: wiki, payload: QueueItemPayload(sourceIDs: [])))
        let jobID = try #require(item.jobID)
        try store.markRunning(id: item.id, providerID: ProviderID(rawValue: "worker"))
        try store.markCancelled(id: item.id)

        // The attempt raced the cancel and the publication committed after
        // it (the worker writes the publication row right after its merge).
        // Even though the worker then failed, the row IS the commit proof.
        let pageID = PageID(rawValue: "01JCANCELSEEDPAGE00000000")
        try store.recordJobPublication(jobID: jobID, changes: [
            .page(pageID: pageID, versionID: PageID(rawValue: "01JCANCELSEEDVER000000")),
            .index(version: 3),
        ])
        let closed = try #require(
            try store.settleCancellingJob(jobID: jobID, attemptSucceeded: false))
        #expect(closed == .succeeded)
        #expect(try store.job(for: jobID)?.state == .succeeded)
    }

    @Test func cancellingJobSettlesSucceededWhenAttemptFinishes() throws {
        let url = tempDatabaseURL()
        let store = try QueueStore(databaseURL: url)
        defer { store.close() }
        let wiki = WikiID(rawValue: "01JCANCELFINWIKI00000000")
        let item = try store.enqueue(QueueItemRequest(
            queue: .extraction, wikiID: wiki, payload: QueueItemPayload(sourceIDs: [])))
        let jobID = try #require(item.jobID)
        try store.markRunning(id: item.id, providerID: ProviderID(rawValue: "worker"))
        try store.markCancelled(id: item.id)
        // A worker that ignored cancellation and finished successfully: the
        // attempt is proven finished (CANCELLING → SUCCEEDED is a contract
        // transition).
        let closed = try #require(
            try store.settleCancellingJob(jobID: jobID, attemptSucceeded: true))
        #expect(closed == .succeeded)
    }

    @Test func settleCancellingJobIsANoOpForJobsNotCancelling() throws {
        let url = tempDatabaseURL()
        let store = try QueueStore(databaseURL: url)
        defer { store.close() }
        let wiki = WikiID(rawValue: "01JCANCELNOOPWIKI000000")
        let item = try store.enqueue(QueueItemRequest(
            queue: .extraction, wikiID: wiki, payload: QueueItemPayload(sourceIDs: [])))
        let jobID = try #require(item.jobID)
        // QUEUED and FAILED jobs are not the settle's business.
        #expect(try store.settleCancellingJob(jobID: jobID, attemptSucceeded: false) == nil)
        try store.markRunning(id: item.id, providerID: ProviderID(rawValue: "worker"))
        try store.markFailed(id: item.id, error: "boom")
        #expect(try store.settleCancellingJob(jobID: jobID, attemptSucceeded: false) == nil)
        #expect(try store.job(for: jobID)?.state == .failed)
    }

    @Test func cancelOfQueuedJobGoesStraightToCancelled() throws {
        let url = tempDatabaseURL()
        let store = try QueueStore(databaseURL: url)
        defer { store.close() }
        let wiki = WikiID(rawValue: "01JCANCELQWIKI000000000")
        let item = try store.enqueue(QueueItemRequest(
            queue: .ingestion, wikiID: wiki, payload: QueueItemPayload(sourceIDs: [])))
        let jobID = try #require(item.jobID)
        // A queued job has no worker: the cancel write ends it CANCELLED
        // with no CANCELLING row in between (contract § Cancellation).
        try store.markCancelled(id: item.id)
        #expect(try store.job(for: jobID)?.state == .cancelled)
        #expect(try store.jobChanges(jobID: jobID).map(\.state) == [.queued, .cancelled])
    }

    @Test func restartRecoveryClosesInterruptedJobsPerContractTable() throws {
        let url = tempDatabaseURL()
        let store = try QueueStore(databaseURL: url)
        defer { store.close() }
        let wiki = WikiID(rawValue: "01JRECOVRWIKI000000000")

        // (a) Cancel recorded, attempt settled AND proven not committed
        // (the provider's stop-fact) → CANCELLED.
        let settled = try store.enqueue(QueueItemRequest(
            queue: .ingestion, wikiID: wiki, payload: QueueItemPayload(sourceIDs: [])))
        let settledJobID = try #require(settled.jobID)
        try store.markRunning(id: settled.id, providerID: ProviderID(rawValue: "worker"))
        try store.markCancelled(id: settled.id)
        try store.recordJobAttempt(
            jobID: settledJobID, attempt: try #require(try store.getItem(settled.id)).attempt,
            queueItemID: settled.id, startedAt: nil, finishedAt: nil,
            outcome: QueueStore.stoppedBeforePublicationOutcome)

        // (b) Publication proven committed before the crash → SUCCEEDED.
        let published = try store.enqueue(QueueItemRequest(
            queue: .ingestion, wikiID: wiki, payload: QueueItemPayload(sourceIDs: [])))
        let publishedJobID = try #require(published.jobID)
        try store.markRunning(id: published.id, providerID: ProviderID(rawValue: "worker"))
        try store.recordJobPublication(jobID: publishedJobID, changes: [
            .page(
                pageID: PageID(rawValue: "01JRECOVRPAGE000000000"),
                versionID: PageID(rawValue: "01JRECOVRVER000000000")),
            .index(version: 9),
        ])
        try store.markCancelled(id: published.id)

        // (c) Attempt unsettled (an item still running behind the recorded
        // cancel — the defensive case) gives no proof → NEEDS_REVIEW.
        let unsettled = try store.enqueue(QueueItemRequest(
            queue: .ingestion, wikiID: wiki, payload: QueueItemPayload(sourceIDs: [])))
        let unsettledJobID = try #require(unsettled.jobID)
        try store.markRunning(id: unsettled.id, providerID: ProviderID(rawValue: "worker"))
        try store.markCancelled(id: unsettled.id)
        // Fixture: put the item back to running to stand in for a crash that
        // left the attempt mid-flight (production's cancel write settles the
        // item with the state; the recovery row must still map this input).
        try openRawQueueDatabase(at: url, statements: [
            "UPDATE queue_items SET state = 'running' WHERE id = '\(unsettled.id.rawValue)';",
        ])

        // (d) Settled attempt with NO proof at all — no publication row (the
        // best-effort record can fail after the merge committed) and no
        // stop-fact — recovers NEEDS_REVIEW, the same verdict the live
        // settle writes for the identical ledger facts. Never CANCELLED
        // over pages that may have committed.
        let unproven = try store.enqueue(QueueItemRequest(
            queue: .ingestion, wikiID: wiki, payload: QueueItemPayload(sourceIDs: [])))
        let unprovenJobID = try #require(unproven.jobID)
        try store.markRunning(id: unproven.id, providerID: ProviderID(rawValue: "worker"))
        try store.markCancelled(id: unproven.id)

        // (e) The crashed resolve republish: a worker-less RUNNING job (its
        // item FAILED under the conflict hook) — no publication row, no
        // proof → NEEDS_REVIEW instead of a permanent zombie. The real
        // hook's order: conflicts recorded and the job AWAITING_INPUT
        // BEFORE the item fails (the mirror cannot downgrade the job).
        let republish = try store.enqueue(QueueItemRequest(
            queue: .ingestion, wikiID: wiki, payload: QueueItemPayload(sourceIDs: [])))
        let republishJobID = try #require(republish.jobID)
        try store.markRunning(id: republish.id, providerID: ProviderID(rawValue: "worker"))
        _ = try store.recordJobConflicts(
            jobID: republishJobID,
            workspaceID: WorkspaceID(rawValue: "01JRECOVRWS00000000000"),
            conflicts: [.init(
                targetPageID: PageID(rawValue: "01JRECOVRPG2000000000"),
                title: nil, baseText: nil, currentText: "c", proposedText: "p")])
        _ = try store.setJobState(republishJobID, to: .awaitingInput)
        try store.markFailed(id: republish.id, error: "conflicts")
        _ = try store.setJobState(republishJobID, to: .queued)
        _ = try store.setJobState(republishJobID, to: .running)

        // (f) The crashed republish whose publication DID land → SUCCEEDED.
        let republished = try store.enqueue(QueueItemRequest(
            queue: .ingestion, wikiID: wiki, payload: QueueItemPayload(sourceIDs: [])))
        let republishedJobID = try #require(republished.jobID)
        try store.markRunning(id: republished.id, providerID: ProviderID(rawValue: "worker"))
        _ = try store.setJobState(republishedJobID, to: .awaitingInput)
        try store.markFailed(id: republished.id, error: "conflicts")
        _ = try store.setJobState(republishedJobID, to: .queued)
        _ = try store.setJobState(republishedJobID, to: .running)
        try store.recordJobPublication(jobID: republishedJobID, changes: [
            .page(
                pageID: PageID(rawValue: "01JRECOVRPG3000000000"),
                versionID: PageID(rawValue: "01JRECOVRV3000000000")),
            .index(version: 11),
        ])

        let closed = try store.recoverInterruptedJobs()
        #expect(closed == 6)
        #expect(try store.job(for: settledJobID)?.state == .cancelled)
        #expect(try store.job(for: publishedJobID)?.state == .succeeded)
        #expect(try store.job(for: unsettledJobID)?.state == .needsReview)
        #expect(try store.job(for: unprovenJobID)?.state == .needsReview)
        #expect(try store.job(for: republishJobID)?.state == .needsReview)
        #expect(try store.job(for: republishedJobID)?.state == .succeeded)
        // The job is never RUNNING again: every job's last recorded state is
        // its recovery outcome, not a reopens-as-RUNNING row.
        for jobID in [settledJobID, publishedJobID, unsettledJobID, unprovenJobID,
                      republishJobID, republishedJobID] {
            let changes = try store.jobChanges(jobID: jobID)
            #expect(changes.last?.state != .running)
            #expect(changes.last?.state != .cancelling)
            #expect(try store.job(for: jobID)?.state == changes.last?.state)
        }
        // Recovery is idempotent: nothing is left to close.
        #expect(try store.recoverInterruptedJobs() == 0)
    }

    @Test func publicationChangeRowCarriesCommittedPageVersionsInCanonicalOrder() throws {
        let url = tempDatabaseURL()
        let store = try QueueStore(databaseURL: url)
        defer { store.close() }
        let wiki = WikiID(rawValue: "01JPUBVERWIKI000000000")
        let item = try store.enqueue(QueueItemRequest(
            queue: .ingestion, wikiID: wiki, payload: QueueItemPayload(sourceIDs: [])))
        let jobID = try #require(item.jobID)
        // Deliberately out of canonical order: the recorded row must sort
        // pages by page id and put the index last.
        let late = PageID(rawValue: "01JPUBVERLATE00000000000")
        let early = PageID(rawValue: "01JPUBVEREARLY0000000000")
        try store.recordJobPublication(jobID: jobID, changes: [
            .index(version: 12),
            .page(pageID: late, versionID: PageID(rawValue: "01JPUBVERLATEVER000000")),
            .page(pageID: early, versionID: PageID(rawValue: "01JPUBVEREARLYVER00000")),
        ])
        let detailRow = try #require(try store.jobChanges(jobID: jobID).last)
        let detail = try JSONDecoder().decode(
            JobPublicationDetail.self, from: Data(try #require(detailRow.detail).utf8))
        #expect(detail.changes == [
            .page(pageID: early, versionID: PageID(rawValue: "01JPUBVEREARLYVER00000")),
            .page(pageID: late, versionID: PageID(rawValue: "01JPUBVERLATEVER000000")),
            .index(version: 12),
        ])
        // Every publication target carries its committed version; the nil
        // versionID stays the non-publication case only (state rows have no
        // detail at all).
        let stateRows = try store.jobChanges(jobID: jobID).filter { $0.detail == nil }
        #expect(stateRows.map(\.state) == [.queued])
    }

    // MARK: - Transition table (Phase 2)

    @Test func mirrorCannotDowngradeAwaitingInputJob() throws {
        let url = tempDatabaseURL()
        let store = try QueueStore(databaseURL: url)
        defer { store.close() }
        let wiki = WikiID(rawValue: "01JMIRRORGUARDWIKI00000")
        let item = try store.enqueue(QueueItemRequest(
            queue: .ingestion, wikiID: wiki, payload: QueueItemPayload(sourceIDs: [])))
        let jobID = try #require(item.jobID)
        try store.markRunning(id: item.id, providerID: ProviderID(rawValue: "p"))

        // The conflict hook's write: RUNNING → AWAITING_INPUT.
        _ = try store.setJobState(jobID, to: .awaitingInput)
        // The engine's item-failure mirror must not downgrade the job.
        try store.markFailed(id: item.id, error: "conflicts")
        #expect(try store.job(for: jobID)?.state == .awaitingInput)
        #expect(item.state == .queued)
        #expect(try store.getItem(item.id)?.state == .failed)

        // AWAITING_INPUT → QUEUED is legal (the requeue), and the failed
        // item's retry also requeues the item.
        _ = try store.setJobState(jobID, to: .queued)
        #expect(try store.job(for: jobID)?.state == .queued)
    }

    @Test func setJobStateRejectsIllegalTransition() throws {
        let url = tempDatabaseURL()
        let store = try QueueStore(databaseURL: url)
        defer { store.close() }
        let wiki = WikiID(rawValue: "01JILLEGALWIKI000000000")
        let item = try store.enqueue(QueueItemRequest(
            queue: .extraction, wikiID: wiki, payload: QueueItemPayload(sourceIDs: [])))
        let jobID = try #require(item.jobID)
        // QUEUED → SUCCEEDED skips RUNNING: illegal.
        #expect(throws: QueueStoreError.self) {
            try store.setJobState(jobID, to: .succeeded)
        }
        // Terminal states never reopen.
        try store.markRunning(id: item.id, providerID: ProviderID(rawValue: "p"))
        try store.markCompleted(id: item.id)
        #expect(throws: QueueStoreError.self) {
            try store.setJobState(jobID, to: .queued)
        }
    }

    // MARK: - Job conflicts (Phase 2, v14)

    @Test func conflictTokenRecomputeAndGenerations() throws {
        let url = tempDatabaseURL()
        let store = try QueueStore(databaseURL: url)
        defer { store.close() }
        let wiki = WikiID(rawValue: "01JCONFLICTWIKI00000000")
        let item = try store.enqueue(QueueItemRequest(
            queue: .ingestion, wikiID: wiki, payload: QueueItemPayload(sourceIDs: [])))
        let jobID = try #require(item.jobID)
        let workspace = WorkspaceID(rawValue: "01JCONFLICTWS00000000000")
        let pageID = PageID(rawValue: "01JCONFLICTPAGE00000000000")

        let first = try store.recordJobConflicts(jobID: jobID, workspaceID: workspace, conflicts: [
            .init(targetPageID: pageID, title: nil, baseText: "b", currentText: "c",
                  proposedText: "p")
        ])
        let firstConflict = try #require(first.first)
        #expect(firstConflict.generation == 1)
        #expect(firstConflict.status == .unresolved)
        // Recomputing from the stored fields reproduces the token.
        #expect(JobConflictToken.recompute(for: firstConflict) == firstConflict.revision)
        // Any change to what the user reviewed breaks the token.
        var altered = firstConflict
        altered = JobConflictRecord(
            jobID: firstConflict.jobID, targetPageID: firstConflict.targetPageID,
            generation: firstConflict.generation, title: firstConflict.title,
            baseText: firstConflict.baseText, currentText: firstConflict.currentText,
            proposedText: "DIFFERENT", revision: firstConflict.revision,
            status: firstConflict.status, workspaceID: firstConflict.workspaceID,
            updatedAt: firstConflict.updatedAt)
        #expect(JobConflictToken.recompute(for: altered) != firstConflict.revision)

        // A recurring conflict with IDENTICAL text still gets a NEW token:
        // the generation rides the token.
        let second = try store.recordJobConflicts(jobID: jobID, workspaceID: workspace, conflicts: [
            .init(targetPageID: pageID, title: nil, baseText: "b", currentText: "c",
                  proposedText: "p")
        ])
        let secondConflict = try #require(second.first)
        #expect(secondConflict.generation == 2)
        #expect(secondConflict.revision != firstConflict.revision)
        // The earlier unresolved instance is superseded.
        let all = try store.jobConflicts(jobID: jobID)
        #expect(all.count == 2)
        #expect(all.first?.status == .superseded)
        #expect(all.last?.status == .unresolved)
        // Only the current instance answers the unresolved read.
        let unresolved = try #require(
            try store.unresolvedJobConflict(jobID: jobID, targetPageID: pageID))
        #expect(unresolved.generation == 2)
        // Index target: NULL page id, its own generation sequence.
        let index = try store.recordJobConflicts(jobID: jobID, workspaceID: workspace, conflicts: [
            .init(targetPageID: nil, title: nil, baseText: nil, currentText: "i",
                  proposedText: "pi")
        ])
        #expect(try #require(index.first).generation == 1)
    }

    @Test func resolutionReceiptRecordsChoiceAndResolvesConflict() throws {
        let url = tempDatabaseURL()
        let store = try QueueStore(databaseURL: url)
        defer { store.close() }
        let wiki = WikiID(rawValue: "01JRESOLVEWIKI000000000")
        let item = try store.enqueue(QueueItemRequest(
            queue: .ingestion, wikiID: wiki, payload: QueueItemPayload(sourceIDs: [])))
        let jobID = try #require(item.jobID)
        let pageID = PageID(rawValue: "01JRESOLVEPAGE00000000000")
        let workspace = WorkspaceID(rawValue: "01JRESOLVEWS00000000000")
        let conflict = try #require(try store.recordJobConflicts(
            jobID: jobID, workspaceID: workspace,
            conflicts: [.init(targetPageID: pageID, title: nil, baseText: nil,
                              currentText: "c", proposedText: "p")]).first)

        // The decision: receipt + resolved status (one write each; the
        // adapter serializes them behind its decision gate).
        _ = try store.recordResolutionReceipt(
            jobID: jobID, target: pageID.rawValue, reviewedRevision: conflict.revision,
            choiceDigest: "choice-a")
        _ = try store.resolveJobConflicts(jobID: jobID, targetPageID: pageID)

        // The receipt is keyed by (job, target, revision) and carries the
        // choice digest a replay compares against.
        let recorded = try #require(try store.resolutionReceipt(
            jobID: jobID, target: pageID.rawValue, reviewedRevision: conflict.revision))
        #expect(recorded.choiceDigest == "choice-a")
        // A different revision has no receipt.
        #expect(try store.resolutionReceipt(
            jobID: jobID, target: pageID.rawValue, reviewedRevision: "other") == nil)
        // The conflict no longer blocks.
        #expect(try store.unresolvedJobConflict(jobID: jobID, targetPageID: pageID) == nil)
        #expect(try store.jobConflicts(jobID: jobID).first?.status == .resolved)
    }

    @Test func supersedeJobConflictsDiscardsProposals() throws {
        let url = tempDatabaseURL()
        let store = try QueueStore(databaseURL: url)
        defer { store.close() }
        let wiki = WikiID(rawValue: "01JCANCELWIKI000000000")
        let item = try store.enqueue(QueueItemRequest(
            queue: .ingestion, wikiID: wiki, payload: QueueItemPayload(sourceIDs: [])))
        let jobID = try #require(item.jobID)
        let workspace = WorkspaceID(rawValue: "01JCANCELWS00000000000")
        _ = try store.recordJobConflicts(jobID: jobID, workspaceID: workspace, conflicts: [
            .init(targetPageID: PageID(rawValue: "01JCANCELPAGE000000000"),
                  title: nil, baseText: nil, currentText: "c", proposedText: "p")
        ])
        // The cancel from AWAITING_INPUT discards the proposals.
        let superseded = try store.supersedeJobConflicts(jobID: jobID)
        #expect(superseded == 1)
        #expect(try store.unresolvedJobConflict(
            jobID: jobID, targetPageID: PageID(rawValue: "01JCANCELPAGE000000000")) == nil)
    }

    @Test func submissionReceiptCarriesCommandDigest() throws {
        let url = tempDatabaseURL()
        let store = try QueueStore(databaseURL: url)
        defer { store.close() }
        let wiki = WikiID(rawValue: "01JDIGESTWIKI000000000")
        let caller = CallerID(rawValue: "app")
        let submission = SubmissionID(rawValue: "01JDIGESTSUBMISSION000")
        let item = try store.enqueue(QueueItemRequest(
            queue: .extraction, wikiID: wiki, payload: QueueItemPayload(sourceIDs: [])))
        let jobID = try #require(item.jobID)
        _ = try store.recordSubmissionReceipt(
            callerID: caller, wikiID: wiki, submissionID: submission, jobID: jobID,
            commandDigest: "digest-x")
        let receipt = try #require(try store.submissionReceipt(
            callerID: caller, wikiID: wiki, submissionID: submission))
        #expect(receipt.commandDigest == "digest-x")
        // A repeat records nothing new: the FIRST digest stays.
        _ = try store.recordSubmissionReceipt(
            callerID: caller, wikiID: wiki, submissionID: submission, jobID: jobID,
            commandDigest: "digest-different")
        let replayReceipt = try #require(try store.submissionReceipt(
            callerID: caller, wikiID: wiki, submissionID: submission))
        #expect(replayReceipt.commandDigest == "digest-x")
    }

    // MARK: - Schema: fresh database and v11 upgrade

    @Test func freshQueueDatabaseHasLedgerSchema() throws {
        let url = tempDatabaseURL()
        let store = try QueueStore(databaseURL: url)
        defer { store.close() }

        try assertLedgerSchemaPresent(at: url)

        // And a fresh enqueue links its job.
        let item = try store.enqueue(QueueItemRequest(
            queue: .extraction, wikiID: WikiID(rawValue: "01JFRESHWIKI000000000000"),
            payload: QueueItemPayload(sourceIDs: [])))
        #expect(item.jobID != nil)
        #expect(try store.job(for: try #require(item.jobID)) != nil)
    }

    @Test func v11QueueDatabaseUpgradesToV12LedgerSchema() throws {
        let url = tempDatabaseURL()
        let wiki = WikiID(rawValue: "01JUPGRADEWIKI00000000000")
        let preUpgrade = try QueueStore(databaseURL: url)
        let legacyItem = try preUpgrade.enqueue(QueueItemRequest(
            queue: .extraction, wikiID: wiki,
            payload: QueueItemPayload(sourceIDs: [])))
        preUpgrade.close()

        // Surgical v11 shape: drop every ledger artifact and its migration
        // records, so a reopen re-runs the whole ledger ladder (v12 … v15)
        // against a populated database (same technique as
        // QueueStoreTests.preMigrationRowDecodes...).
        try openRawQueueDatabase(at: url, statements: [
            "DROP TABLE IF EXISTS job_changes;",
            "DROP TABLE IF EXISTS job_conflicts;",
            "DROP TABLE IF EXISTS resolution_receipts;",
            "DROP TABLE IF EXISTS job_attempts;",
            "DROP TABLE IF EXISTS submission_receipts;",
            "DROP TABLE IF EXISTS jobs;",
            "DROP INDEX IF EXISTS idx_job_conflicts_job_status;",
            "DROP INDEX IF EXISTS idx_queue_items_job_id;",
            "DROP INDEX IF EXISTS idx_jobs_wiki_id;",
            "ALTER TABLE queue_items DROP COLUMN job_id;",
            "DELETE FROM grdb_migrations WHERE identifier IN ('v12_job_ledger', 'v13_job_changes', 'v14_job_conflicts', 'v15_job_retry_and_receipt_digest');",
        ])

        let upgraded = try QueueStore(databaseURL: url)
        defer { upgraded.close() }

        try assertLedgerSchemaPresent(at: url)

        // Rows persisted before the ledger keep their history — the upgrade
        // does not invent jobs for them — while every new enqueue links.
        let decoded = try #require(try upgraded.getItem(legacyItem.id))
        #expect(decoded.jobID == nil)
        let fresh = try upgraded.enqueue(QueueItemRequest(
            queue: .ingestion, wikiID: wiki,
            payload: QueueItemPayload(sourceIDs: [])))
        let freshJobID = try #require(fresh.jobID, "post-upgrade import enqueue must carry a JobID")
        #expect(try upgraded.job(for: freshJobID)?.intent == .ingest)
    }

    /// The ledger tables, the linked column, its index, and the migration
    /// record are all present.
    private func assertLedgerSchemaPresent(at url: URL) throws {
        let tables = try rawTextColumn(at: url, sql: """
        SELECT name FROM sqlite_master WHERE type = 'table'
          AND name IN ('jobs', 'submission_receipts', 'job_attempts', 'resolution_receipts')
        ORDER BY name;
        """)
        #expect(tables == ["job_attempts", "jobs", "resolution_receipts", "submission_receipts"])
        let columns = try rawTextColumn(
            at: url, sql: "SELECT name FROM pragma_table_info('queue_items');")
        #expect(columns.contains("job_id"))
        let indexes = try rawTextColumn(at: url, sql: """
        SELECT name FROM sqlite_master WHERE type = 'index'
          AND name = 'idx_queue_items_job_id';
        """)
        #expect(indexes == ["idx_queue_items_job_id"])
        let migration = try rawTextColumn(
            at: url, sql: "SELECT identifier FROM grdb_migrations WHERE identifier = 'v12_job_ledger';")
        #expect(migration == ["v12_job_ledger"])
    }

    // MARK: - The invariant: import enqueues carry their job, states mirror

    @Test func importEnqueueThroughProductionPathLinksJobAndMirrorsState() throws {
        let store = try QueueStore(databaseURL: tempDatabaseURL())
        defer { store.close() }
        let wiki = WikiID(rawValue: "01JINVARIANTWIKI000000000")
        let payload = QueueItemPayload(sourceIDs: [])

        // THE INVARIANT (plans/single-application-api.md): an import queue
        // item enqueued through the production path carries its JobId.
        // Removing job creation from `enqueue` fails this test.
        let item = try store.enqueue(QueueItemRequest(
            queue: .extraction, wikiID: wiki, payload: payload))
        let jobID = try #require(item.jobID, "import enqueue must carry a JobID")
        let job = try #require(try store.job(for: jobID))
        #expect(job.state == .queued)
        #expect(job.intent == .convert)
        #expect(job.wikiID == wiki)
        #expect(try store.job(forQueueItemID: item.id) == job)
        #expect(try store.jobs(wikiID: wiki).map(\.id) == [jobID])

        // Queue item state transitions mirror onto the job's state.
        try store.markRunning(id: item.id, providerID: ProviderID(rawValue: "worker"))
        #expect(try store.job(for: jobID)?.state == .running)
        try store.markCompleted(id: item.id)
        #expect(try store.job(for: jobID)?.state == .succeeded)

        // Ingestion maps to the ingest intent; failure mirrors, and a
        // queue-level retry requeues the ITEM while the JOB stays FAILED
        // (contract § Transitions: FAILED is terminal; the queue UI's retry
        // is execution detail — the job-side RetryJob creates a NEW job).
        let ingest = try store.enqueue(QueueItemRequest(
            queue: .ingestion, wikiID: wiki, payload: payload))
        let ingestJobID = try #require(ingest.jobID, "ingestion enqueue must carry a JobID")
        #expect(try store.job(for: ingestJobID)?.intent == .ingest)
        try store.markRunning(id: ingest.id, providerID: ProviderID(rawValue: "worker"))
        try store.markFailed(id: ingest.id, error: "boom")
        #expect(try store.job(for: ingestJobID)?.state == .failed)
        try store.retryItem(id: ingest.id)
        #expect(try store.job(for: ingestJobID)?.state == .failed)
        #expect(try store.getItem(ingest.id)?.state == .queued)

        // Cancel from queued mirrors CANCELLED.
        let cancelled = try store.enqueue(QueueItemRequest(
            queue: .extraction, wikiID: wiki, payload: payload))
        let cancelledJobID = try #require(cancelled.jobID)
        try store.markCancelled(id: cancelled.id)
        #expect(try store.job(for: cancelledJobID)?.state == .cancelled)

        // The halt path's requeue requeues the ITEM; the job stays RUNNING
        // (RUNNING → QUEUED is not a contract transition — a fresh attempt
        // is execution detail under the same job).
        let halted = try store.enqueue(QueueItemRequest(
            queue: .extraction, wikiID: wiki, payload: payload))
        let haltedJobID = try #require(halted.jobID)
        try store.markRunning(id: halted.id, providerID: ProviderID(rawValue: "worker"))
        try store.requeue(id: halted.id)
        #expect(try store.job(for: haltedJobID)?.state == .running)
        #expect(try store.getItem(halted.id)?.state == .queued)

        // Crash recovery resets running items; their jobs return to QUEUED
        // through the contract's recovery-only RUNNING → QUEUED transition,
        // logged in the same write.
        let crashed = try store.enqueue(QueueItemRequest(
            queue: .extraction, wikiID: wiki, payload: payload))
        let crashedJobID = try #require(crashed.jobID)
        try store.markRunning(id: crashed.id, providerID: ProviderID(rawValue: "worker"))
        try store.resetRunningToQueued()
        #expect(try store.job(for: crashedJobID)?.state == .queued)
    }

    @Test func jobStateMirrorsQueueItemStateWithProtoRawNames() throws {
        #expect(JobState(.queued) == .queued)
        #expect(JobState(.running) == .running)
        #expect(JobState(.completed) == .succeeded)
        #expect(JobState(.failed) == .failed)
        #expect(JobState(.cancelled) == .cancelled)
        // The raw values are the wiki.api.v1 JobState names
        // (Protocol/wiki-api/proto/wiki/api/v1/job.proto).
        #expect(JobState.queued.rawValue == "QUEUED")
        #expect(JobState.running.rawValue == "RUNNING")
        #expect(JobState.cancelling.rawValue == "CANCELLING")
        #expect(JobState.awaitingInput.rawValue == "AWAITING_INPUT")
        #expect(JobState.needsReview.rawValue == "NEEDS_REVIEW")
        #expect(JobState.succeeded.rawValue == "SUCCEEDED")
        #expect(JobState.failed.rawValue == "FAILED")
        #expect(JobState.cancelled.rawValue == "CANCELLED")
    }

    // MARK: - Submission receipt idempotency

    @Test func duplicateSubmissionReceiptReturnsFirstReceiptWithoutSecondRow() throws {
        let url = tempDatabaseURL()
        let wiki = WikiID(rawValue: "01JDUPEWIKI000000000000")
        let store = try QueueStore(databaseURL: url)
        defer { store.close() }

        let firstItem = try store.enqueue(QueueItemRequest(
            queue: .extraction, wikiID: wiki, payload: QueueItemPayload(sourceIDs: [])))
        let secondItem = try store.enqueue(QueueItemRequest(
            queue: .extraction, wikiID: wiki, payload: QueueItemPayload(sourceIDs: [])))
        let firstJobID = try #require(firstItem.jobID)
        let secondJobID = try #require(secondItem.jobID)

        let caller = CallerID(rawValue: "app")
        let submission = SubmissionID(rawValue: "01JDUPESUBMISSION00000")

        let first = try store.recordSubmissionReceipt(
            callerID: caller, wikiID: wiki, submissionID: submission, jobID: firstJobID)
        // The replay names a different job id entirely — the receipt still
        // returns the FIRST acceptance, not the replay's payload.
        let replay = try store.recordSubmissionReceipt(
            callerID: caller, wikiID: wiki, submissionID: submission, jobID: secondJobID)
        #expect(replay == first)
        #expect(replay.jobID == firstJobID)
        #expect(try rawIntScalar(at: url, sql: "SELECT COUNT(*) FROM submission_receipts;") == 1)

        // A different submission id under the same caller + wiki is a new
        // acceptance, not a replay.
        let other = try store.recordSubmissionReceipt(
            callerID: caller, wikiID: wiki,
            submissionID: SubmissionID(rawValue: "01JDUPESUBMISSION00001"), jobID: secondJobID)
        #expect(other.jobID == secondJobID)
        #expect(try rawIntScalar(at: url, sql: "SELECT COUNT(*) FROM submission_receipts;") == 2)
    }

    // MARK: - Raw SQLite fixtures

    /// A fresh on-disk `queue.sqlite` URL in a unique temp directory.
    private func tempDatabaseURL() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("job-ledger-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("queue.sqlite")
    }

    /// Runs raw SQL statements against the queue database with plain SQLite3
    /// (no migrations, no store) — schema-surgery fixtures.
    private func openRawQueueDatabase(at url: URL, statements: [String]) throws {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else {
            throw QueueStoreError.open("cannot open \(url.path)")
        }
        defer { sqlite3_close(db) }
        for sql in statements {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
                  let stmt
            else {
                throw QueueStoreError.open(
                    "prepare failed: \(String(cString: sqlite3_errmsg(db)))")
            }
            // Step to completion; finalize (the defer) resets the statement —
            // no handle survives this method (repo sqlite-concurrency rule).
            while sqlite3_step(stmt) == SQLITE_ROW {}
            sqlite3_finalize(stmt)
        }
    }

    /// First result column of every row, as text, read through a read-only
    /// SQLite connection (schema assertions against the store's own file).
    private func rawTextColumn(at url: URL, sql: String) throws -> [String] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let db else {
            throw QueueStoreError.open("cannot open \(url.path)")
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
              let stmt
        else {
            throw QueueStoreError.open(
                "prepare failed: \(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(stmt) }
        var values: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cString = sqlite3_column_text(stmt, 0) {
                values.append(String(cString: cString))
            }
        }
        return values
    }

    /// First result column of the first row, as an integer.
    private func rawIntScalar(at url: URL, sql: String) throws -> Int {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let db else {
            throw QueueStoreError.open("cannot open \(url.path)")
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
              let stmt
        else {
            throw QueueStoreError.open(
                "prepare failed: \(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            throw QueueStoreError.open("no row for \(sql)")
        }
        return Int(sqlite3_column_int64(stmt, 0))
    }
}
