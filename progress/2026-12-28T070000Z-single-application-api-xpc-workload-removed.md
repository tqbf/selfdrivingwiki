---
timestamp: 2026-12-28T070000Z
title: One application API — the app–daemon workload contract is gRPC only
branch: feature/single-api-xpc-cleanup
status: implemented
---

# One application API — the app–daemon workload contract is gRPC only

## Progress

This slice of [`plans/single-application-api.md`](../plans/single-application-api.md) removes the XPC workload surface that the three slices below it made dead, and moves the one call they missed. The XPC protocol now declares two selectors: `grpcAdmission`, which issues the session credential, and `runSignedExtractorProbe`, which is an environment-gated test probe. Nothing else crosses XPC between the app and its daemon.

**The last call.** The app's health monitor sent `queueSnapshot` over XPC every 30 seconds as its liveness probe. `WikiDaemonConnection.healthCheck` now bootstraps a throwaway gRPC session on the same connection: admission, channel connect, credential exchange, and the capabilities check. The monitor's cadence, timeout bound, and degraded and recovered transitions did not change. A daemon whose XPC service answers but whose gRPC path is down now reports degraded, which is the correct signal, because gRPC is what the app uses.

**What was deleted.** 37 workload selectors and the reverse event callback left `WikiDaemonProtocol.swift`, with their daemon-side handlers and app-side wrappers. `XPCStoreTransport`, `DaemonWikiRegistryInvoker`, the XPC backend of `DaemonSearchClient`, and the firehose envelope types are gone. `DaemonWorkloadClient` keeps only the `wikictl` domain-socket backend, which is a different transport. `WikiDaemonConnection` keeps the connection lifecycle, admission, the probe, and the health check.

**Tests.** Five test files that existed only for XPC wrappers were deleted, and about 25 XPC-only tests left their suites. Each behavior that remains has a gRPC test. `AppDaemonBootstrapOnlyContractTests` now asserts that the selector set is exactly the two above and that the event-sink callback is absent from the contract and the daemon. `WikiDaemonConnectionHealthTests` covers the healthy and the degraded probe.

**Plans.** The selector statements in `plans/app-daemon-wire-contract.md` and `plans/daemon-only-access.md` describe the two-selector state.

## Verification

An independent verifier checked the combined result against a standard fixed before the work started, by running every gate itself. `make build` passed. The two CI halves passed: the core run without the skipped suites ran 4,660 tests in 496 suites, and the serialized socket split passed every suite. The hosted app test bundle built, and its suites ran 177 tests in 17 suites with only the known environment failures. `make check-app-daemon-proto` and `make check-wiki-api-proto` passed. The verifier named a real-path test for each behavior the standard lists. The verdict was a pass with no failures.
