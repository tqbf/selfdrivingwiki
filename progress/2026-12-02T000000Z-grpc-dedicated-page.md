---
timestamp: 2026-12-02T000000Z
title: Daemon-side dedicated page RPCs
branch: feature/grpc-dedicated-page
status: complete
---

# Daemon-side dedicated page RPCs

## Progress

The authenticated GetPage, ListPages, and UpsertPage RPCs now serve real payloads through the shared daemon executor. GetPage returns the page metadata and staged body, mapping an unknown page to the schema's absent-page success rather than an error. ListPages copies the executor's continuation token verbatim. UpsertPage validates ULIDs and the expected-head arm, defaults an omitted target to the expected-head page, stages inline body bytes with session ownership, and consumes staged handles through the same ownership preflight as the blob family.

Documented deviations, all rooted in the step-2 schema: the dedicated UpsertPage has no client stamp, so the daemon supplies a fresh request ID and the current epoch and there is no cross-RPC dedupe on this route (idempotent clients use StoreMutation). The request byte_budget is ignored because the legacy executor enforces a fixed budget. Legacy XPC answers an unknown page with a typed error where the gRPC schema specifies success with an absent page.

## Verification

- `make build` and `make test` passed on macOS.
- `make check-app-daemon-proto` passed with no drift.
- The opt-in `GRPCDedicatedPageStoreTests` suite passed: seven tests covering XPC-vs-gRPC round-trip parity on separate stores, expectation conflict, absent-page mapping, multi-batch token walks, handle consume-once, no-dedupe stamping, and coordinator-level dispatch.
- OpenAI authored the implementation. GLM 5.3 reviewed it independently.
