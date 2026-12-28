---
timestamp: 2026-12-28T194000Z
title: The six adopted app-daemon RPCs retire from the schema
branch: feature/single-api-retire-adopted
status: complete
---

# The six adopted app-daemon RPCs retire from the schema

## Progress

`GetPage`, `ListPages`, `ListWikis`, `EnqueueItem`, `CancelItem`, and
`RetryItem` left `wikid.appdaemon.v1` end to end (decision D4 of
`plans/single-application-api.md`, a deliberate operator-approved breaking
change to the internal app-daemon contract). `service.proto` declares 48
RPCs now, and none carries a `pending-public` tag: no operation is served
to the app twice anymore, `wiki.api.v1` is the only application API, and
the app-daemon contract is internal plumbing.

- Schema: the six `rpc` declarations and their `api-scope: pending-public`
  tag lines are gone; the Swift bindings are regenerated and the wire
  baseline is refreshed on purpose (the schema-edit controls still reject
  the breaking control). The request/reply MESSAGE definitions stay — the
  daemon's own job and read operations call the handler functions
  internally.
- Provider and client: the six service-conformance methods and the six
  client wrappers are removed. The internal handler functions survive in
  `AppDaemonServiceProvider.Handlers`: `WikiApiJobOperations` still calls
  `handlers.cancelItem` / `handlers.retryItem` and the daemon-owned
  enqueue seam, and the `wiki.api.v1` read seams call the `getPage` /
  `listPages` / `listWikis` handler functions through
  `DaemonGRPCAdmissionCoordinator`.
- Interop carrier: the shared corpus drove both Rust/Swift roles through
  `ListWikis`, which retired. `ResolveWiki` — internal, untouched by the
  retirement — carries the workload read instead, at full strength: the
  `resolve-wiki-basic` corpus case compares descriptor values and
  presence, `error-wiki-not-found` rides resolve as the injected typed
  error, and the 4 MiB oversize bound pads the descriptor's display name.
  `AppDaemonSessionClient` gains a `resolveWiki` wrapper (a client for a
  remaining RPC, and role A's read carrier).
- Coverage gate: `adoptedRPCs` and `pendingPublicRPCs` are empty and their
  doc comments say what the empty sets mean; the classification sets are
  disjoint and their union equals the 48-RPC schema; the new
  `retiredRPCsStayRetired` guard pins 48 RPCs, none of the six retired
  names, and no `pending-public` tag (parsed tags — the D5 grammar
  documentation stays so the gate can catch a regression).
- Smoke: `AppDaemonSmoke`'s read leg reads the queue snapshot.
- Records: `plans/app-daemon-wire-contract.md` states the 48-RPC surface
  and the retirement; `plans/single-application-api.md`'s overlap section
  is rewritten to its final state (5 internal-for-app/public-for-remote,
  29 internal, 14 internal-until-a-product-decision — 48 total), D4
  records the fully enforced one-way rule, and D5 records the unused
  `pending-public` grammar; `PLAN.md`'s row matches.

## Verification

- `make build` — ✓ built (exit 0).
- `make test` — ✓ tests pass (exit 0, full parallel core suite).
- `WIKIFS_APP_TESTS=1 swift build --build-tests` — exit 0.
- Hosted suites (`scripts/test-optin-app-tests-reconciled.sh --expect
  'Test run with' --filter 'SpeechQueuePipelineTests|…'`) — "Test run with
  83 tests in 9 suites passed after 3.689 seconds" (and a 13-test suite
  earlier in the same run), exit 0.
- Serialized socket split (`scripts/ci-retry.sh env
  SWIFT_TEST_NUM_WORKERS=1 scripts/test-optin-app-tests-reconciled.sh
  --expect 'WikiApi socket reads' --filter 'WikiApiSocketTests|…'`) —
  "Test run with 119 tests in 12 suites passed after 1.143 seconds"
  (attempt 1 of 2), exit 0.
- Rust peer from an EMPTY target (`rm -rf
  tools/app-daemon-interop/target && make app-daemon-interop`) — exit 0,
  fresh compile from proc-macro2 up; binary present.
- CI interop step (`scripts/ci-retry.sh env SWIFT_TEST_NUM_WORKERS=1
  WIKIFS_INTEROP_PEER=…/app-daemon-interop --expect 'App Daemon Rust
  interop' --filter 'AppDaemonAdmissionTests|AppDaemonRustInteropTests') —
  "Test run with 12 tests in 2 suites passed after 0.626 seconds", exit 0;
  both roles pass. One earlier attempt failed
  `secondListenerFailsTyped` ("GetQueueSnapshot not wired") because the
  harness wires only `resolveWiki` now; the test's keep-serving probe
  reads resolve, matching the other admission tests.
- `make check-app-daemon-proto` — ALL PASSED, breaking control correctly
  rejected.
- `make check-wiki-api-proto` — ALL PASSED, breaking control correctly
  rejected.

Deleted wire-path test: `GRPCDedicatedPageStoreTests
.coordinatorDispatchesAuthenticatedGetPage` (the retired GetPage RPC
surface, driven directly). The behavior it covered — an authenticated
page read dispatched through the daemon — is served to the app by
`wiki.api.v1` `GetPage` and covered by the `WikiApiSocketTests` page-read
tests and `WikiApiAuthorizationTests` in the serialized socket split.
