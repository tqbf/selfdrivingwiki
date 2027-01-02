---
timestamp: 2027-01-01T224500Z
title: swiftpm-testing-helper crash triage
branch: bugfix/swiftpm-helper-crash-traps
status: complete
---

# swiftpm-testing-helper crash triage

## Progress

The opt-in test tier (`WIKIFS_APP_TESTS=1`) lost test runs on this machine.
Each crash of `swiftpm-testing-helper` ends a test run before it writes a run
summary, so the run-summary gate (#1422) saw fewer summaries than started
runs. The gate worked as designed. The crash reports told four different
stories.

1. 2026-12-27: a trap inside
   `JobLedgerTests.publicationDetailRowRecordsCommittedTargets`. The test
   body trapped and killed the helper. Not fixed here. The site needs the
   same hardening as fix 2 below.
2. 2026-12-29: `Array._checkSubscript` inside
   `WikiApiConformanceUploadTests.oneSealedUploadBacksOneResolution`. The
   test used `#expect(conflicts.count == 1)` and then indexed `conflicts[0]`.
   `#expect` records a failure but does not stop the test, so the subscript
   trapped on an empty array.
3. 2026-12-31: an assertion inside
   `CheckedContinuation.resume(throwing:)` under
   `RawHTTPClient.connect(timeout:)` in `GRPCWebListenerTests`. The static
   reading found no double-resume path: the `OnceFlag` guard is locked and
   the `withTimeout` task group is correct. Fifteen repeated runs of the
   suite (165 test executions) did not reproduce it. No fix. The crash
   report and the stack stay recorded here for the next occurrence.
4. 2027-01-01: `BUG IN CLIENT OF LIBDISPATCH: Release of an inactive object`
   in `SearchSocketIO.ReadinessBox.deinit`. When `attach` declines a wait
   that task cancellation already settled, `armReadiness` returned while the
   fresh dispatch sources were stored in the box but never activated.
   `settle` never runs again for that box, so the box deinit released an
   inactive `OS_dispatch_source` and libdispatch aborted the process.

This branch fixes crashes 2 and 4.

- Fix 4: `armReadiness` now activates and cancels both dispatch sources on
  the declined path, and `ReadinessBox.deinit` activates and cancels any
  source it still retains. Activate-then-cancel is the canonical way to make
  a never-resumed dispatch source safe to release.
- Fix 2: both `#expect(conflicts.count == 1)` checks that precede `conflicts[0]`
  indexing are now `try #require`. A violation stops that test with a
  recorded issue instead of killing the helper.

The opt-in tier still fails on this machine for reasons beyond these
crashes. The 2027-01-01 14:28 local run (this branch) recorded 53 failing
tests across 15 suites, and the 13:56 run on an unrelated branch recorded 26.
The failing set varies per run. CI runs the same code green with retries and
targeted filters, so the failures look machine-specific. First suspects: the
running app, the daemon, and the File Provider (the File Provider logged
`socket failed (errno 24)` the same day), plus concurrent test runs.

## Verification

- `make build` passed.
- `WIKIFS_APP_TESTS=1 swift test --filter WikiApiConformanceUploadTests`
  passed (7 tests).
- `make test` passed.
- `WIKIFS_APP_TESTS=1 make test` on this branch wrote no new
  `swiftpm-testing-helper` crash report. The run still failed on the
  pre-existing machine-specific test failures described above. The full log
  is at `tmp/test-logs/optin-app-tests-reconciled-20270101-142814.log`.
- The 2026-12-31 crash did not reproduce: 15 runs of
  `swift test --filter GRPCWebListenerTests` in a clean worktree at
  `41d5310d`, 165 test executions, all passed, no new crash report.
