---
timestamp: 2026-12-26T183000Z
title: One application API Phase 1 — the job ledger for import work
branch: feature/single-api-job-ledger
status: implemented
---

# One application API Phase 1 — the job ledger for import work

## Progress

Phase 1 of [`plans/single-application-api.md`](../plans/single-application-api.md) adds the job and submission ledger to the queue store. Decision D7 makes the ledger the durable record of the daemon for import work. A queue item is execution detail under a `JobId`.

Migration `v12_job_ledger` in `Sources/WikiFSCore/Core/QueueStore.swift` adds a nullable, indexed `job_id` column on `queue_items` and four tables: `jobs`, `submission_receipts`, `job_attempts`, and `resolution_receipts`. A submission receipt is keyed by caller, wiki, and `SubmissionId`. An attempt is keyed by job and attempt number. A resolution receipt is keyed by job, target, and reviewed revision. The ledger carries no foreign keys into `queue_items`.

`Sources/WikiFSCore/Core/JobLedger.swift` defines `JobID`, `CallerID`, `SubmissionID`, and `JobState`, whose raw values are the `wiki.api.v1` `JobState` names. `QueueItem` gains an optional `jobID`, which decodes as `nil` for rows persisted before the migration.

Every enqueue creates a `QUEUED` job in the same transaction as the queue item and stores its id on the item. Every queue state transition writes the matching job state. Both live queue kinds are import work today. The `AWAITING_INPUT` conflict behavior waits for the `wiki.api.v1` job operations.

The queue administration and observation RPCs already run on gRPC in production (the Phase 0 reconciliation), so Phase 1 item 3 needed no code.

## Verification

`swift test --filter JobLedger` passes 6 tests: the ledger survives a store reopen, a fresh database has the schema, a v11 database upgrades to v12, an import enqueue through the production path links a job and mirrors state, `JobState` carries the proto raw names, and a duplicate submission receipt returns the first receipt with no second row. `make build` and `make test` pass.
