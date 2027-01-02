---
timestamp: 2027-01-02T174500Z
title: Retire the last stable opt-in failures
branch: bugfix/ghost-link-and-audit-tests
status: complete
---

# Retire the last stable opt-in failures

## Progress

This branch closes the triage of the stable failures in the local opt-in
test tier. Every one was a stale test; none was a product bug.

- `GhostLinkResolutionTests`: PR #1484 made link resolution read from a
  loaded projection. The tests created the ghost-link target and asserted
  immediately. They now await `bootstrapFromStore()`, raced against a
  5-second timeout in a throwing task group, before they assert. The suite
  is serialized and time-limited.
- `SourceDetailRendererArchitectureAuditTests`: the refresh guard in
  `SourceDetailView` became an async guard in #1484. The audit now checks
  the current shape: the `guard !isEditing else { return }` must precede
  the refresh `Task`, which precedes `await refreshRendererPresentation()`.
  The invariant is unchanged: a source-list refresh must not recompute
  renderer presentation from an active editor buffer.
- `QueueControlXPCSourceContractTests`: PR #1542 moved the completion
  wait off the XPC workload client onto the queue engine proxy. The
  contract now audits `GRPCQueueEngineProxy.swift`: the
  `waitForCompletion(of:)` event-stream wait must exist, and the affected
  path must contain exactly one wait call. The invariant is unchanged:
  one completion wait on the path.

With PR #1572 (blob scheme handler and chat ordering), this branch retires
all 13 stable failures the triage identified. One more test from the
original list, `syncUpdatesUseConsecutiveSequencesAndIgnoreLastActivityOnlyCompatibilityRefresh`,
passes in isolation and only fails in the full parallel tier, so it joins
the churn bucket rather than the stable set.

## Verification

- `make build` passed.
- `WIKIFS_APP_TESTS=1 swift test --filter GhostLinkResolutionTests` passed
  (5 tests).
- `WIKIFS_APP_TESTS=1 swift test --filter SourceDetailRendererArchitectureAuditTests`
  passed (6 tests).
- `WIKIFS_APP_TESTS=1 swift test --filter QueueControlXPCSourceContractTests`
  passed (2 tests).
- `make test` passed.
- No production code changed.
