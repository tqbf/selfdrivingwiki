---
timestamp: 2026-12-29T000500Z
title: The job ledger records CANCELLING and the committed page versions
branch: feature/single-api-job-ledger-gaps
status: complete
---

# The job ledger records CANCELLING and the committed page versions

## Progress

Two `wiki.api.v1` job-ledger gaps closed on the single-application-api
branch, per `plans/application-protocol-v1.md`.

**`CANCELLING` is written.** `QueueStore.markCancelled` reads the item's
pre-cancel state inside its transaction and mirrors the job accordingly:
`CANCELLED` for a `QUEUED` job, `CANCELLING` for a `RUNNING` one — state
plus change row in one write, through the contract transition table. The
queue engine then closes a `CANCELLING` job at the worker's settlement
point (`QueueEngine.handleWorkerFinished` →
`QueueStore.settleCancellingJob`), where the attempt is provably stopped:
`SUCCEEDED` when the attempt finished or a publication change row proves
the publication committed, `CANCELLED` when it stopped with no
publication record. `QueueEngine.start` runs
`QueueStore.recoverInterruptedJobs` next to the RUNNING reset for the
restart row: `CANCELLED`, proven-committed `SUCCEEDED`, `NEEDS_REVIEW`
without proof; the job is never `RUNNING` again. `CancelJob` on a job
already `CANCELLING` refuses with the contract's typed
`ACTION_NOT_PERMITTED` (permitted actions: none).

One corner is stated rather than solved: a merge that committed while its
publication-row write ALSO failed and the worker then threw would close
`CANCELLED` without the row's proof. That needs two independent ledger
failures; the close write goes through the same ledger, so in that world
the state stays `CANCELLING` for the restart recovery.

**Publication change rows carry the committed page versions.**
`GRDBWikiStore` now captures the publication's own commit record inside
the merge transaction: `WorkspaceMergeOutcome` names each merged page's
committed version (fast-forward commits the staged workspace version; a
diff3 merge or a created page commits the merge-minted version) plus the
wiki-index version the merge wrote. The ingestion path
(`recordIngestionPublication`) and the resolve republish
(`WikiApiJobOperations.recordPublication`) record targets from that
outcome; the later-head-read `mainIndexVersion` seam is gone.
`ListJobChanges` serves the versions. Known pre-existing deviation,
unchanged: a KeepCurrent resolution commits the kept text as its resolve
version, so such a target appears with the version that actually
committed rather than being absent as the contract's row describes.

`plans/single-application-api.md` states neither gap, so it is unchanged.

**Boost round 1 review fixes.** Four commits closed the reviewer's
findings: a cancel landing in the resolve republish's window (job forced
RUNNING over a FAILED item) no longer drives the un-cancellable seam and
throw out of CancelJob — it returns the job as it is (`25355b2e`); the
`CANCELLING` settle now decides on proof — publication row → SUCCEEDED,
convert intent or the provider's durable stop-fact → CANCELLED, and
otherwise NEEDS_REVIEW without proof, because the best-effort
publication row can fail after a merge commits (`bf5d2aa3`, with the
stop-fact recorded by the provider on every pre-merge failure); a
KeepCurrent resolution now WITHDRAWS the proposal
(`GRDBWikiStore.workspaceWithdrawConflict`) so the republish commits no
version and the target is absent, matching the contract's Publication
row (`2facab5b`); and the worker settlement's CANCELLING close is proven
by a real QueueEngine test (`b820eee8`). Deferred: the restart row's
"ingestion is marked complete" needs a daemon-level cross-store recovery
seam the ledger does not have.

**Boost round 2 review fixes.** Restart recovery now closes on the SAME
proof ladder the live settle uses — a settled attempt with no
publication row and no stop-fact recovers `NEEDS_REVIEW`, never
`CANCELLED` over pages that may have committed — and a new leg reclaims
worker-less `QUEUED`/`RUNNING` jobs (the crashed resolve republish's
forced-RUNNING window): proven committed → `SUCCEEDED`, otherwise
`NEEDS_REVIEW` without proof (`recoverInterruptedJobs`). The stale
"known deviation" comment on the publication record is corrected —
KeepCurrent withdraws the proposal and is absent, as the contract row
states. Deferred from round 1: the "ingestion is marked complete" seam.

## Verification

- `make build` — passes (BUILD_EXIT=0).
- `make test` — passes, 4907 tests in 518 suites (exit 0).
- Serialized socket split with the full CI filter
  (`WikiApiSocketTests|WikiApiUploadSocketTests|WikiApiJobSocketTests|
  WikiApiAuthorizationTests|ApplicationServerProxyTests|
  WikiApiSessionClientTests|AppDaemonEventFamiliesTests|
  GRPCQueueControlSocketTests`) — passes, 64 tests in 6 suites.
- `WIKIFS_APP_TESTS=1 swift build --build-tests` — passes.
- `make check-app-daemon-proto` / `make check-wiki-api-proto` — ALL
  PASSED.
- CI's interop command (peer built, `AppDaemonAdmissionTests` +
  `AppDaemonRustInteropTests`) — passes, 12 tests.
- `JobLedgerTests` — 22/22, including the CANCELLING record, the three
  settled outcomes, the queued straight-cancel, restart recovery per the
  table, and the canonical publication-row order.
- `WorkspaceMergeCompletenessTests` — 7/7, including the commit record
  for all three merge arms plus the index (run locally; CI's parallel
  core run skips this suite by name, pre-existing).
- Socket suite — the two new tests (running-job CANCELLING + typed
  refusal + settle; publication-committed settle with versions in
  `ListJobChanges`) pass in the serialized split.

Boost round 1 re-verification (after the four fix commits): `make
build` passes (BUILD_EXIT=0); `make test` passes, 4912 tests in 518
suites; the serialized socket split passes, 65 tests in 6 suites;
`JobLedgerTests` 24/24 (settle ladder: stop-fact → CANCELLED, no proof →
NEEDS_REVIEW, convert → CANCELLED); `WorkspaceMergeCompletenessTests`
8/8 (withdrawn target absent, head unchanged); the engine settle-hook
test passes; swiftlint clean on every commit.

Boost round 2 re-verification: `make build` passes (BUILD_EXIT=0);
`make test` passes, 4912 tests in 518 suites; `JobLedgerTests` 24/24
including the six-input recovery table (stop-fact CANCELLED, proven-
committed SUCCEEDED, unsettled and unproven NEEDS_REVIEW, crashed
republish zombie NEEDS_REVIEW, republished-crash SUCCEEDED) and
recovery idempotence; swiftlint clean on every commit.
