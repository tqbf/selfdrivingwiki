---
timestamp: 2026-12-26T170000Z
title: One application API Phase 0 — record and gate
branch: feature/single-application-api-plan
status: implemented
---

# One application API Phase 0 — record and gate

## Progress

Phase 0 of [`plans/single-application-api.md`](../plans/single-application-api.md) is implemented. Every app–daemon RPC in `Protocol/app-daemon/proto/wikid/appdaemon/v1/service.proto` now carries one `api-scope` tag in the comment line directly above it: 12 `pending-public(#issue)` and 42 `internal`. The pending-public tags name four tracking issues: reads (#1528), staged payload uploads (#1529), queue item submission (#1530), and job events (#1531).

Phase 0 also reconciled the family status against the call sites. The reconciliation found more production gRPC than the record stated: registry writes, page operations, search, payload transfers, and queue commands run on gRPC in production (#1498, #1504, #1509), as do four chat command RPCs. `RelinquishQueue` and six chat RPCs have XPC workload wrappers and no production gRPC call site. `OpenStore`, `CloseStore`, `GetStoreChangeToken`, and `ResolveWiki` have no client wrapper. The coverage test now classifies 43 production RPCs and 11 schema-only RPCs, and `AppDaemonProtoCoverageTests` carries the new gate `everyRPCCarriesOneAPIScopeTag`, which fails on an untagged RPC, on an unknown tag value, on a `pending-public` tag with no issue number, and on a second api-scope comment in the adjacent block. The parser test `apiScopeTagGrammarCases` pins the grammar's failure shapes, including legal spacing before the parenthesis and a blank line that breaks the tag adjacency.

The record now matches the reconciliation. The status line of `plans/app-daemon-wire-contract.md` and its Store cutover section, the status line and two current-state bullets of the plan of record, and the plan row of `PLAN.md` all state the reconciled transport status. The generated Swift bindings were regenerated; the generated diff carries only the new doc-comment lines.

## Verification

`swift test --filter 'AppDaemonProtoCoverageTests|WikiAPIContractTests|DocumentationContractTests'` passed 34 tests in 4 suites, including the new `everyRPCCarriesOneAPIScopeTag` gate, the `apiScopeTagGrammarCases` parser test, and the reconciled classification in `everyRPCHasBothSides`.

A mutation check proved each failure mode of the gate. A removed tag line failed the gate with the untagged-RPC issue. A tag value of `public` failed with `unknown api-scope tag value for AdmitSession: public`. A `pending-public(#)` tag with no digits failed with `pending-public tag for AdmitSession carries no issue number`. A `pending-public()` tag with no `#` failed the unknown-value guard. The correct tag came back after each run, and the grammar test pins the same shapes without touching the real schema.

`make check-app-daemon-proto` passed all controls. `make generate-app-daemon-proto` refreshed the bindings, and the generated diff contains only comment lines.

`make build` exited 0 and built and signed the app. `make test` ran the full suite and passed.
