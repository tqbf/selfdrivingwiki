---
timestamp: 2026-12-29T163000Z
title: Contract questions resolved
branch: feature/conformance-contract-questions
status: done
---

# Contract questions resolved

## Progress

The operator decided three open contract questions on 2026-12-29. This
branch resolves all three on top of the five-branch conformance stack.

- U38 — one retry per original job. The contract now states the rule under
  `### Retry`. The code already behaved this way: a FAILED job permits
  RETRY until a retry child exists, the first retry ends the original's
  eligibility, a fresh retry of the original is
  REASON_ACTION_NOT_PERMITTED after the receipt check, and a FAILED retry
  job can itself be retried.
- U49 — the conflict token is generation-derived. A ledger-level test
  parks two generations for one target with identical texts and proves
  the tokens differ. Rule 8 now also states that a resolution rebases the
  proposal's base onto main, so identical text does not recur through the
  resolve path, and the generation alone makes the token new.
- U52 — the drift refusal now covers the index target. Schema version 62
  adds `main_index_version` to `workspace_index_conflicts`. The merge arm
  records main's index version when it parks an index conflict. The
  resolution precheck refuses an index resolution whose recorded version
  no longer matches main's index version, fail closed (only NULL equals
  NULL), before any body is read. KeepCurrent stays exempt for every
  target kind, which keeps the deleted-target withdrawal working.

Schema version note: the ladder stood at 61 before this branch (the
AGENTS.md schema note still says 59 and is stale). This branch adds the
61 → 62 rung, moves the head to 62, and updates the fresh schema.

## Verification

- make build: ✓ built build/Self Driving Wiki.app (debug, v0.0.0
  (1328-2edfd304), ad-hoc)
- make test: Test run with 4917 tests in 518 suites passed after
  224.243 seconds; exit 0, "✓ tests pass"
- WIKIFS_APP_TESTS=1 swift build --build-tests: Build complete! (13.64 sec)
- Serialized socket split (full ci.yml filter, 13 suites): exit 0;
  Test run with 66 tests in 6 suites passed after 1.096 seconds;
  Test run with 62 tests in 7 suites passed after 3.605 seconds;
  "✓ opt-in execution and run-summary gates passed"
- WorkspaceMergeCompletenessTests + WorkspaceConflictReviewTests:
  Test run with 11 tests in 2 suites passed after 0.058 seconds
- swift test --filter 'DocumentationContractTests|WikiAPIContractTests':
  Test run with 32 tests in 3 suites passed after 0.452 seconds
- make check-wiki-api-proto: == check-wiki-api-proto: ALL PASSED
- make check-app-daemon-proto: == check-app-daemon-proto: ALL PASSED
