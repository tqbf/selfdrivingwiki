---
timestamp: 2026-12-28T183000Z
title: The app adopts jobs through wiki.api.v1
branch: feature/single-api-jobs-adoption
status: active
---

# The app adopts jobs through wiki.api.v1

## Progress

The app's import enqueue, cancel, and retry no longer call the app–daemon
`EnqueueItem` / `CancelItem` / `RetryItem` RPCs. They submit, cancel, and
retry JOBS through `wiki.api.v1` (decisions D4/D7 of
`plans/single-application-api.md`), completing the job half of Phase 2's
adoption after the reads (`GetPage`, `ListPages`, `ListWikis`).

- `WikiApiSessionClient` gained `submitJob`, `getJob`, `cancelJob`, and
  `retryJob` over the shared socket transport and session bearer.
- `GRPCQueueCommandClient` (`Sources/WikiCtlCore/DaemonGRPCSession.swift`)
  maps the app's `QueueItemRequest` onto `SubmitJobRequest`: the queue kind
  maps onto the intent arm (extraction → convert, ingestion → ingest), the
  first payload source rides the `source` input arm, and the caller's
  dedupe key rides `SubmissionId` (a fresh ULID for a plain enqueue). The
  accepted job resolves to its queue item through the snapshot's job id,
  and that `QueueItem.ID` is what the proxy returns, so `waitForCompletion`
  and the Activity window keep tracking the same item.
- `CancelItem`-for-the-app is gone: cancel and retry resolve the item's job
  id from the snapshot row and call `CancelJob` / `RetryJob`.
- The queue snapshot row carries an additive `job_id` (field 17, new
  `JobId` wrapper message in the app–daemon schema), decoded into
  `QueueItem.jobID` on the app side.
- Additive `wiki.api.v1` fields (D8, before the first remote release):
  `SubmitJobRequest.import_options` (field 8) carries every payload field
  that affects execution the input/intent arms cannot — `extra_sources`
  (multi-source ingest), `lint` (page-level or whole-wiki lint
  selection, which needs no input arm), `stage_routing` (`backend`,
  `htmlBackend`), `transcription_intent`, `workload_intent`, and
  `recorded_names`. The provider rejects an option that names another
  arm's stage or an unserved routing key (`REASON_INVALID_REQUEST`,
  never a silently dropped field). `chainedItemID` and `acpSessionId`
  are deliberately not carried: no enqueue caller sets them (both are
  daemon-execution record fields the worker writes onto the stored
  payload), and D7 keeps queue-execution plumbing out of the public
  contract.
- Coverage gate: `adoptedRPCs` and `pendingPublicRPCs` are now the same
  six RPCs; `EnqueueItem`, `CancelItem`, and `RetryItem` left
  `productionRPCs`. A source-contract test proves no code under
  `Sources/WikiFS`, `Sources/WikiFSEngine`, or `Sources/WikiCtlCore`
  references the app–daemon queue-item wrapper request types.
- Fixed a latent daemon bug the new retry test exposed:
  `WikiApiJobOperations.productionEngine` routed enqueues through the
  wire-shaped `enqueueItem` handler, which cannot carry the ledger-only
  `retryOfJobID` — so a real-daemon `RetryJob` created its new job
  WITHOUT `retry_of`. The production engine's enqueue seam now runs the
  full `QueueItemRequest` through the daemon's own queue engine
  (`enqueueRequest` closure, wired on both listeners); cancel and retry
  stay on the handler functions. The hosted socket test
  `cancelAndRetryAddressTheItemsJob` proves the retry_of link on the wire.

Behavior notes where the contract differs from the old app–daemon
semantics:

- `RetryJob` creates a NEW job with `retry_of`, so a retried import
  appears as a NEW queue item; the original item keeps its failed state.
  The old `RetryItem` re-queued the same item.
- `RetryJob` permits retry only of a FAILED job; the old queue seam also
  re-queued cancelled items (#635 affordance). A retry affordance on a
  cancelled item now fails with `REASON_ACTION_NOT_PERMITTED`.
- A repeat enqueue with the same dedupe key returns the same job (the
  key maps onto `SubmissionId`), preserving the store's dedupe semantics;
  an enqueue without one gets a fresh `SubmissionId`.
- Cancel and retry of an item that is outside the snapshot (or a
  pre-ledger row without a job id) fail typed instead of falling back to
  the retired RPCs.

## Verification

- `make build` passed (v0.0.0 (1295-c833afc8), ad-hoc).
- `make generate-app-daemon-proto`, `make generate-wiki-api-proto`,
  `make update-wiki-api-proto-baseline` ran; `make check-app-daemon-proto`
  and `make check-wiki-api-proto` both ALL PASSED (additive control green,
  breaking control correctly rejected).
- Core suites: `swift test --filter
  'WikiApiJobSocketTests|WikiAPIContractTests|AppDaemonProtoCoverageTests'`
  — Test run with 47 tests in 3 suites passed. New: four import-option
  carriage/rejection tests on the live socket, the extended contract
  message/enum pins, and the source-contract probes.
- Hosted: `WIKIFS_APP_TESTS=1 swift build --build-tests` passed;
  `GRPCQueueControlSocketTests` — Test run with 9 tests in 1 suite passed,
  including `enqueueCreatesJobAndLinkedItemThroughSubmitJob`,
  `repeatEnqueueWithTheSameDedupeKeyReturnsTheSameItem`, and
  `cancelAndRetryAddressTheItemsJob` against a real socket with the real
  daemon handlers.
- Full `make test`, the remaining hosted queue/speech suites, and the
  serialized socket split ran before the branch was reported; the result
  lines are in the builder report.
