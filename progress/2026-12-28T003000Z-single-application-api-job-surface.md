---
timestamp: 2026-12-28T003000Z
title: One application API Phase 2 — the rest of the job surface
branch: feature/single-api-job-ops
status: implemented
---

# One application API Phase 2 — the rest of the job surface

## Progress

This slice of Phase 2 of [`plans/single-application-api.md`](../plans/single-application-api.md) serves the last four `wiki.api.v1` operations: `ListJobChanges`, `ListJobConflicts`, `ResolveJobConflict`, and `WatchJobs`. Every operation in the contract is now served on the socket, and `everySchemaOperationIsServed` exercises all 19.

**The change log.** Migration `v13_job_changes` in `Sources/WikiFSCore/Core/QueueStore.swift` adds a change row per job state transition. Every path that writes a job state appends its row in the same transaction, so the log cannot disagree with the job. `ListJobChanges` pages the log by publication row.

**`WatchJobs`.** `WikiApiJobEventHub` in `Sources/WikiDaemonGRPC/WikiApiJobEventHub.swift` fans out change events. Each stream registers under a UUID scoped to the authenticated caller, never under `SessionContext.credentialHex`, so two proxy-admitted callers cannot collide. A subscriber seeds its cursor from the position captured atomically at registration, so a change that arrives right after the stream opens is delivered. A cursor beyond retention fails with the contract's typed reason.

**Conflicts.** Migration `v14_job_conflicts` records each conflict with its target, its base, current, and proposed revisions, and an opaque review token computed from those three texts. When an ingestion publication hits a page or index conflict, the job enters `AWAITING_INPUT` and records its conflicts. The queue item keeps today's behavior. `ResolveJobConflict` runs under one decision gate per job: a receipt replay first, then the state check, then the token recompute, then the same public seam that `wikictl workspace resolve` drives, then the durable receipt keyed by job, target, and reviewed revision. An earlier resolution is superseded. After the last conflict resolves, the job republishes without an agent run and succeeds, or returns to `AWAITING_INPUT` with new tokens. `CancelJob` from `AWAITING_INPUT` writes the cancellation and the superseding in one transaction.

**Two recorded contract deviations are closed.** Submission receipts carry a digest of the recorded command (migration `v15`). A replay with the same key and the same command returns the original job. A replay with a different command fails with the contract's submission-conflict reason. `RetryJob` creates a new job with `retry_of`, permitted only from `FAILED`, and derives the intent from the retried job.

## Known gaps

- `JobChange.page_version` is nil in production. The store surface has no head-version read for a change row.
- The "current absent" page-conflict arm is unreachable today. If it is ever reached, it throws a typed internal error instead of publishing an empty page.
- A job never enters `CANCELLING`. The queue's cancel path does not report in-flight work yet.

## Verification

`JobLedgerTests` passes 15 tests, `WikiApiJobSocketTests` passes 21, and `WikiApiSocketTests` passes 11. The serialized socket split passes 64 tests in 6 suites. The hosted ingestion publication suites pass. `make build`, `make test`, and `WIKIFS_APP_TESTS=1 swift build --build-tests` pass.

An independent review returned REQUEST_CHANGES with one must-fix: `WatchJobs` seeded its cursor from a second hub read instead of the position captured at registration, which could drop a change in the window after the stream opened. That is fixed, with a test for the window. The review's low-severity items are fixed in the same commit: a concurrent-resolution test for the decision gate, the single-transaction cancel, the typed refusal on the unreachable arm, the retry intent in the digest, and a stale comment.
