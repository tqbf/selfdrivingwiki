---
timestamp: 2026-12-28T235000Z
title: The Rust conformance peer retires from the app-daemon contract
branch: chore/remove-rust-interop-peer
status: complete
---

# The Rust conformance peer retires from the app-daemon contract

## Progress

The app–daemon contract is internal plumbing shipped only with the app:
#1545 made the workload contract gRPC only, and #1547 left the remaining
surface with no public-facing RPC. Language-neutrality conformance no
longer justifies maintaining a second implementation on every schema
change, so the operator approved removing the Rust peer.

Removed: `tools/app-daemon-interop/` (crate, `rust-toolchain.toml`
pin, `Cargo.lock`); `Tests/WikiFSAppTests/AppDaemonRustInteropTests.swift`;
the CI step "App-daemon interop peer (cargo build --locked)"; the interop
half of the "App-daemon gRPC suites" step (now admission only); the
Makefile targets `app-daemon-interop` and `test-app-daemon-interop` and
their `.PHONY` entries; the `interop-build` subcommand in
`scripts/app-daemon-proto.sh`; the `rust_toolchain` entry in
`Protocol/app-daemon/tools.lock.json`; and every doc sentence that told a
developer to build or run the peer (`Protocol/app-daemon/README.md`,
`plans/app-daemon-wire-contract.md`, the `PLAN.md` wire-contract row, a
`Package.swift` comment).

Kept: the conformance corpus `Protocol/app-daemon/fixtures/corpus.json`
and every Swift-side contract test that reads it, `AppDaemonAdmissionTests`,
both proto check gates, the signed smoke, and the paired benchmark
`make benchmark-app-daemon-grpc`. The schema-only `ResolveWiki` stays:
the daemon serves the RPC and the corpus's workload-read case pins it.

The admission suites' `--expect` value changed from
`App Daemon admission (live)` to `App Daemon admission` in the edited CI
step and the `make test-app-daemon-…` Makefile target. The executed-
evidence gate greps the expectation as an extended regex, and the literal
parentheses in the suite name made the old value match zero lines — the
tests passed but the gate always failed (#1398's false-green guard
worked as designed). The paren-free prefix matches the same suite line;
nothing about what the gate proves changed. This also un-broke the
pre-existing `make test-app-daemon-grpc` local target, which had carried
the paren form since #1487 while CI always used the paren-free combined
expectation.

## Verification

- `make build` — "Build complete! (364.21 sec)", exit 0.
- `make test` — "✓ tests pass", exit 0; zero `failed after` lines in the
  run log.
- `WIKIFS_APP_TESTS=1 swift build --build-tests` — "Build complete!
  (256.36 sec)", exit 0.
- Edited CI step locally (`scripts/ci-retry.sh env
  SWIFT_TEST_NUM_WORKERS=1 scripts/test-optin-app-tests-reconciled.sh
  --expect 'App Daemon admission' --filter 'AppDaemonAdmissionTests'`) —
  "Test run with 4 tests in 1 suite passed after 0.327 seconds";
  "✓ opt-in execution and run-summary gates passed", exit 0.
- `make test-app-daemon-grpc` — "Test run with 4 tests in 1 suite passed
  after 0.308 seconds" (admission) and "Test run with 7 tests in 1 suite
  passed after 0.009 seconds" (session store contract); "✓ opt-in
  execution and run-summary gates passed", exit 0.
- `make check-app-daemon-proto` — "ALL PASSED", breaking control
  correctly rejected.
- `make check-wiki-api-proto` — "ALL PASSED", breaking control correctly
  rejected.
- Documentation-contract tests: `swift test --filter
  'DocumentationContractTests|AppDaemonProtoCoverageTests'` — "Test run
  with 25 tests in 3 suites passed after 1.892 seconds";
  `WikiAPIContractTests.ciWorkflowRunsTheSchemaGate` — passed
  ("Test run with 1 test in 1 suite passed after 0.010 seconds").
- `ruby -ryaml -e 'YAML.load_file(".github/workflows/ci.yml")'` — parses.
- `rg -n 'WIKIFS_INTEROP_PEER|app-daemon-interop|interop-build|cargo
  build'` over the repository excluding `progress/` — no matches.
