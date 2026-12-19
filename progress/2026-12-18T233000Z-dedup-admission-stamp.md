---
timestamp: 2026-12-18T233000Z
title: Require admission stamp for dedup-markdown operation
branch: fix/wikictl-dedup-admission-stamp
status: in-progress
---

# Require admission stamp for dedup-markdown operation

## Progress

- The first live dry-run of #1515's `wikictl source dedup-markdown` failed against the real daemon: "dedupProcessedMarkdown is a mutation and requires an admission stamp" (`requireStamp`, DaemonStoreCommandExecutor.swift:1060). The op shipped stampless; store-level and dispatch tests passed because they bypass the daemon's admission gate. Lesson recorded: a new wire op needs a LIVE smoke — the admission gate is exactly the layer in-repo tests do not exercise.
- Fix follows the vacuum-family precedent (vacuumActivities/Blobs/PageVersions — maintenance ops with --dry-run that still `requireStamp` and echo `DaemonMutationOutcome(stamp:status:)` in the reply): the wire DTO carries `stamp` on the request and `outcome` on the reply; proto + regenerated bindings add both fields; the daemon requires the stamp and echoes the committed outcome; the gRPC request/reply mappers carry both; the client acquires a stamp via the existing `mutationStamp()` seam and validates `requireCommittedOutcome` on the reply — including the --dry-run path, matching vacuum; the domain-socket small-payload path forwards the stamp and maps the outcome.
- The `dedupReplyMapsEveryField` test now covers the outcome/stamp fields; a new dispatch-level test pins both directions: a stampless dedup request is rejected with "requires an admission stamp" and a stamped one succeeds against the real in-process daemon.

## Verification

- Parent-run gates on the final tree: `make build` ✓, `make test` ✓ (full suite), `make check-app-daemon-proto` ✓ (breaking check compatible), opt-in `dedupReplyMapsEveryField` ✓.
- The coding agent's sandbox could not run build/test gates: macOS rotated the Metal toolchain cryptex (v27.3.47.0.YhlLz0 → UWwJ2r) mid-session and stale build caches referenced the dead mount. Parent cleared `.build` and re-ran all gates on the fresh caches; two compile-level issues the agent could not see were caught and fixed in parent review (missing `outcome` at the domain-socket reply construction; a `Data`-vs-`String` stamp requestID comparison in the new test).

## Known limits

- The live dry-run audit of the affected sources is still pending on this fix shipping (merge → rebuild → relaunch → `wikictl source dedup-markdown --dry-run`).
