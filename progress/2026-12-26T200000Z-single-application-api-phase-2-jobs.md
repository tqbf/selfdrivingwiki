---
timestamp: 2026-12-26T200000Z
title: One application API Phase 2 — uploads and core job operations on the socket
branch: feature/single-api-wiki-api-jobs-upload
status: implemented
---

# One application API Phase 2 — uploads and core job operations on the socket

## Progress

This slice of Phase 2 of [`plans/single-application-api.md`](../plans/single-application-api.md) serves nine more `wiki.api.v1` operations on the daemon socket: `BeginUpload`, `WriteUpload`, `FinishUpload`, `SubmitJob`, `FindSubmission`, `ListJobs`, `GetJob`, `CancelJob`, and `RetryJob`. Four operations stay `UNIMPLEMENTED`: `ListJobChanges`, `ListJobConflicts`, `ResolveJobConflict`, and `WatchJobs`.

`SubmitJob` is idempotent on caller, wiki, and `SubmissionId`. A replay returns the original job before any input work. A first submission resolves its input to stored sources, then the Phase 1 enqueue path creates the `QUEUED` job and the queue item in one store call, under a deterministic dedupe key, so racing repeats converge on one item. `CancelJob` and `RetryJob` resolve the job to its queue item and drive the cancel and retry seams of the queue. The caller always comes from the authenticated principal, never from the request. A job that another caller submitted answers not found.

Upload sessions follow the contract in `Sources/WikiDaemonGRPC/WikiApiUploadSessions.swift`: idempotent begin by `upload_request_id`, offset writes with replay equality, a finish-time SHA-256 check with discard on mismatch, and expiry that reports an expired upload as expired, not as missing.

## What this slice does not do

- A replay whose command differs from the original returns the same job. The contract requires a submission-conflict reason. The receipts store ids only, so the comparison needs a stored command digest.
- `RetryJob` requeues the same job. The contract defines a retry as a new job with `retry_of`.
- The job state never becomes `CANCELLING`, `AWAITING_INPUT`, or `NEEDS_REVIEW`, because the queue mirroring cannot produce those states yet.
- Production source creation from inline or upload bytes is wired through the app–daemon handlers but is exercised only through store-level seams in tests, not against a live daemon.

## Verification

`WikiApiUploadSocketTests` runs 7 tests: a round trip with a repeat-finish replay, begin idempotency with a metadata mismatch and the size bound, a wrong offset with its typed context, an oversize chunk, a digest mismatch with discard, expiry typing with renewal, and the capability bounds. `WikiApiJobSocketTests` runs 8 tests: submit with a linked item and a `ReadContent` round trip, a duplicate submit with one job, one receipt, and one item, the sealed-upload digest check, `FindSubmission` found and absent, `GetJob` and `ListJobs` state and filter, a cancel mirror, retry transitions and a refusal, and an unknown job.

`swift test --filter 'WikiApiSocketTests|WikiApiJob|WikiApiUpload|JobLedger'` passes 32 tests in 4 suites. `make build` and `make test` pass.
