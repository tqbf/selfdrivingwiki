---
timestamp: 2026-12-26T060000Z
title: One application API plan of record
branch: feature/single-application-api-plan
status: planned
---

# One application API plan of record

## Progress

[`plans/single-application-api.md`](../plans/single-application-api.md) is the plan of record for one application API. Nothing in it is implemented. It makes `wiki.api.v1` the only application API and makes the app–daemon contract `wikid.appdaemon.v1` tagged internal plumbing. It records ten decisions, the current migration state, the overlap between the two contracts (12 `pending-public` and 42 `internal` RPCs of 54), the mapping from queue items to jobs, six phases, a test plan, the risks, and the conditions for full convergence.

The same change corrects two stale status sentences. The status line of `plans/app-daemon-wire-contract.md` and the app–daemon row of `PLAN.md` said that no family had migrated. Store traffic has run on gRPC in production since #1508.

`DocumentationContractTests` pins the plan: its index row, its required sections, a progress heading, and the two corrected sentences.

## Verification

`make prompts version` exited 0 and regenerated `Sources/WikiFSCore/GeneratedVersion.swift`.

`swift test --filter 'DocumentationContractTests|WikiAPIContractTests'` passed 29 tests in 3 suites, including the two new tests `singleApplicationAPIPlanIsIndexedAndComplete` and `appDaemonMigrationStatusMatchesTheRecord`.

A mutation check proved the new status test works: this change temporarily restored the stale "families NOT migrated" sentence in `plans/app-daemon-wire-contract.md`, the test failed with two issues (the negative assertion and the missing plan reference), and the corrected text came back before commit.

`make build` exited 0 and built and signed `build/Self Driving Wiki.app`.

`make test` ran the full suite and passed.
