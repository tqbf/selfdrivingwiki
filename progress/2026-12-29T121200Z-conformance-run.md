---
timestamp: 2026-12-29T121200Z
title: Conformance run — 55 scenarios against the local daemon
branch: feature/conformance-conflicts
status: done
---

# Conformance run — 55 scenarios against the local daemon

## Progress

1. Phase 2 item 5 of `plans/single-application-api.md`: run the contract's
   conformance scenarios against the local daemon.
2. Stage 1 — fan-out, five readers × eleven scenarios. Starting tally over
   55: 8 COVERED, 25 PARTIAL, 17 UNTESTED, 0 FAILING, 5 WAITS-FOR-PHASE-4
   (units 18, 26, 43, 44, 46 — gRPC-Web, browser, proxy). Four scenarios
   where the code contradicted the contract: 16, 35, 54, 51.
3. Stage 2 — five builders, one live-socket suite each, every test titled
   with its unit tag. Behaviour fixes, by branch:
   - `feature/conformance-upload-path` — `dabeba0c` consumes a sealed
     upload at the resolution commit (`consumeSealedBytes`), so
     `REASON_UPLOAD_NOT_FOUND` / `REASON_UPLOAD_EXPIRED` are reachable on
     the resolve path (U54, U55).
   - `feature/conformance-job-lifecycle` — `c99a36b5`: cancel in
     `NEEDS_REVIEW` keeps the review warning instead of a wire no-op (U16).
     A convert-only restart whose conversion is proven committed ends
     `SUCCEEDED` without re-running the conversion (U35, Leg 2 of
     `recoverInterruptedJobs`). `c1112803` (repair round): see item 6.
   - `feature/conformance-restart` — `271df860`: restart recovery returns a
     job whose attempt is proven not committed to `QUEUED` with a fresh
     attempt (Leg 1b, U33). It requeues a committed-resolution republish
     (U47). `0fe3af6d`: record `NEEDS_REVIEW` when an ingestion restart has
     no proven checkpoint (U37). `18e0764a` (repair round): see item 6.
   - `feature/conformance-listing-watch` — `6b6e159c`: size-bound list
     pages and a listing-bound snapshot cursor (U51). `97e19c43`: the watch
     resume floor admits the pre-oldest position. Hub-less `WatchJobs`
     carries its detail.
   - `feature/conformance-conflicts` — `3171c054`: a republish that parks
     re-conflicts records them (new generation, new token) and returns the
     job to `AWAITING_INPUT` (U12, U48, U49). Conflict reviews tolerate a
     deleted page (U50). `54132366`: a resolution whose reviewed main moved
     is refused `REASON_CONFLICT_CHANGED` before any body is read (U52).
4. Integration — the five branches linearized by rebase. Two conflicts
   were resolved by hand: both new recovery legs stayed in
   `recoverInterruptedJobs` (Leg 1b, then Leg 2, then the pre-existing
   worker-less leg). Each suite was appended to both `ci.yml` lines.
5. Stage 3, first pass — independent verification by a different model
   family (authoring zai / GLM, verifier codex). Gates green. Six behaviour
   fixes are proven: with each fix reverted, its covering test fails
   (U16, U33, U35, U51, U52, U54). The assertion audit read every test
   against its contract row and found 41 of 50 units COVERED and 9 PARTIAL
   — the tests were real-path and passed, but asserted less than the row
   requires.
6. Repair round — three builders repaired the nine on their own branches.
   Two repairs needed a behaviour change to the contract:
   - lifecycle — creating the first retry is the original's
     `RETRY`-eligibility transition: a `FAILED` job permits `RETRY` until a
     retry child exists, then serves no permitted actions and refuses a
     fresh retry with `REASON_ACTION_NOT_PERMITTED` after the receipt check
     (U38). The contract defines eligibility only as "`FAILED` with `RETRY`
     permitted". This rule is the operator's to confirm or reject at review.
   - restart — a re-dispatch onto a conflicted workspace whose resolution
     window is committed drives the merge-only republish (U47). The old
     path began a replaced empty workspace and discarded the committed
     resolutions.
   The other seven repairs were test-only. Every restart test that used to
   drive a merge or publication by hand after a restart now lets the
   daemon's dispatch act.
7. Stage 3, re-audit — the same cross-family verifier re-read the nine
   clause by clause. Eight were accepted on the first re-read
   (`c1112803`, `885da9e8`, `18e0764a`, `bfcfde8f`, and the conflicts U11
   test commit). U8 needed two more test-only rounds on the restart branch.
   First, its restart arm had to observe through the real `ListJobChanges`
   RPC rather than store helpers (`8b0dffab`). Then, its interruptions had
   to land while publication is in progress — a sub-arm that restarts
   before any page is written, read as none through the RPC (`61d5d980`) —
   with a mid-write crash documented as unobservable in-process because the
   five pages publish inside one `mutateBatch`. The verifier confirmed the
   transaction boundary in the store and accepted that argument. Final
   verdict: PASS. A doc-comment wording correction followed (`81b64257`).
8. Final tally: 50 have a passing real-path test. Five need gRPC-Web, a
   browser, or a proxy, and wait for that transport.
9. Open contract questions for the operator — resolved on 2026-12-29 by
   `2026-12-29T163000Z-contract-questions-resolved.md` on
   `feature/conformance-contract-questions`:
   - The U38 rule above: one retry per original job. A `FAILED` retry job
     can itself be retried.
   - U49's premise — "identical base, current, and proposed" on a
     re-conflict — is unreachable: the resolve write rebases the proposal's
     base onto main, so recurring texts differ. The token-generation
     observables hold.
   - The U52 drift check guards page targets only:
     `workspace_index_conflicts` records no main identity, so the index
     target relies on the ledger's own token check. `KeepCurrent` skips the
     check on purpose (dropping a proposal is safe however main moved, and
     this keeps U50's deleted-page withdrawal working).
10. Observed once, outside this work: `DaemonTransportRuntimeFactoryTests`
    "shutdown rejects late probe or candidate result"
    (`Tests/WikiFSTests/DaemonTransportRuntimeFactoryTests.swift:197`)
    failed one `make test` run under heavy load. It is a pre-existing race
    test identical to `main`. It passed in the next full `make test` run
    and in three isolated runs on `dbd201a9`.

## Verification

- `make build` — built `build/Self Driving Wiki.app` (debug, v0.0.0
  (1321-dbd201a9), ad-hoc).
- `make test` — Test run with 4916 tests in 518 suites passed, with zero
  recorded issues, on `dbd201a9`. The final top differs from `dbd201a9`
  only by one file in the opt-in `WikiFSAppTests` target and by these
  records, so this result carries over; the default graph excludes that
  target.
- `WIKIFS_APP_TESTS=1 swift build --build-tests` — Build complete!
- The serialized socket split with the full `ci.yml` filter (13 suites),
  two runs — 66 tests in 6 suites and 59 tests in 7 suites passed in each
  run, with `executed=1 started=1` and `started=2 summaries=2`.
- The five conformance suites alone, two runs — Test run with 44 tests in
  5 suites passed in each run.
- The hosted and store suites — 74 tests in 4 suites and 11 tests in 4
  suites passed.
- `make check-app-daemon-proto` — ALL PASSED. `make check-wiki-api-proto`
  — ALL PASSED.
- Failing-if-reverted — for U16, U33, U35, U51, U52 and U54, the covering
  test fails when its fix is reverted (six of six).
- Docs gate — `swift test --filter 'DocumentationContractTests|WikiAPIContractTests'`
  — Test run with 32 tests in 3 suites passed.
