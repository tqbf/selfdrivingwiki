---
timestamp: 2026-12-31T171800Z
title: The gRPC-Web listener (Phase 4 completion) plan
branch: feature/application-server-phase4-plan
status: planned
---

# The gRPC-Web listener (Phase 4 completion) plan

## Progress

[`plans/application-server-grpc-web.md`](../plans/application-server-grpc-web.md) is the implementation plan for the transport half of Phase 4 of [`plans/single-application-api.md`](../plans/single-application-api.md). The listener half of Phase 4 landed on 2026-12-26: `ApplicationServerListener` serves `wiki.api.v1` on loopback behind `TrustedProxyAuthenticator`, and `WikiApiAuthorizationTests` runs on both listeners.

The plan covers what remains. A translating gRPC-Web listener inside `wikid` serves the contract's two framings, plays the trusted proxy to the application listener, and authenticates each caller with a per-caller credential. The `wiki.api.v1` seams stop taking the proxy session context with its constant `credentialHex` and take the admitted caller instead, so receipts, uploads, and streams key on the caller login. A Swift reference client closes the five waiting conformance scenarios (U18, U26, U43, U44, U46), and the contract preamble moves to 55 of 55. No code changed in this pull request. The plan records five decisions (P1–P5), seven implementation steps, a test plan, acceptance criteria, and risks.

A plan review on 2026-12-31 returned seven findings. The plan includes the repairs: the full admitted-caller migration design, the response-form state machine that separates the U44 trailer block from the U46 trailers-only answer, the forwarding lifetime rules, the corrected U18 and U43 scripts, the CI suite-list step, and corrected evidence claims for the listener and the authenticator.

`PLAN.md` indexes the plan with one row after the plan of record's row.

## Verification

`swift test -j 2 --filter DocumentationContractTests` passed in the plan's worktree: 18 tests in 2 suites, including `progressEntriesFollowTemplate` and `singleApplicationAPIPlanIsIndexedAndComplete`. Nothing in the change touches code, schemas, or scripts.
