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
            jobID: jobID, target: "01JLEDGERPAGE000000000000", reviewedRevision: "rev-1")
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

        // Surgical v11 shape: drop every v12 artifact and its migration
        // record, so a reopen re-runs v12 against a populated database
        // (same technique as QueueStoreTests.preMigrationRowDecodes...).
        try openRawQueueDatabase(at: url, statements: [
            "DROP TABLE IF EXISTS resolution_receipts;",
            "DROP TABLE IF EXISTS job_attempts;",
            "DROP TABLE IF EXISTS submission_receipts;",
            "DROP TABLE IF EXISTS jobs;",
            "DROP INDEX IF EXISTS idx_queue_items_job_id;",
            "DROP INDEX IF EXISTS idx_jobs_wiki_id;",
            "ALTER TABLE queue_items DROP COLUMN job_id;",
            "DELETE FROM grdb_migrations WHERE identifier = 'v12_job_ledger';",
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
        // queue-level retry mirrors back to QUEUED.
        let ingest = try store.enqueue(QueueItemRequest(
            queue: .ingestion, wikiID: wiki, payload: payload))
        let ingestJobID = try #require(ingest.jobID, "ingestion enqueue must carry a JobID")
        #expect(try store.job(for: ingestJobID)?.intent == .ingest)
        try store.markRunning(id: ingest.id, providerID: ProviderID(rawValue: "worker"))
        try store.markFailed(id: ingest.id, error: "boom")
        #expect(try store.job(for: ingestJobID)?.state == .failed)
        try store.retryItem(id: ingest.id)
        #expect(try store.job(for: ingestJobID)?.state == .queued)

        // Cancel from queued mirrors CANCELLED.
        let cancelled = try store.enqueue(QueueItemRequest(
            queue: .extraction, wikiID: wiki, payload: payload))
        let cancelledJobID = try #require(cancelled.jobID)
        try store.markCancelled(id: cancelled.id)
        #expect(try store.job(for: cancelledJobID)?.state == .cancelled)

        // The halt path's requeue mirrors back to QUEUED.
        let halted = try store.enqueue(QueueItemRequest(
            queue: .extraction, wikiID: wiki, payload: payload))
        let haltedJobID = try #require(halted.jobID)
        try store.markRunning(id: halted.id, providerID: ProviderID(rawValue: "worker"))
        try store.requeue(id: halted.id)
        #expect(try store.job(for: haltedJobID)?.state == .queued)

        // Crash recovery resets running items and mirrors their jobs.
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
