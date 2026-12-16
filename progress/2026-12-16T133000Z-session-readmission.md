---
timestamp: 2026-12-16T133000Z
title: Re-admit gRPC sessions after daemon restarts
branch: feature/grpc-session-readmission
status: in-progress
---

# Re-admit gRPC sessions after daemon restarts

## Progress

- Fixed a production regression: the on-demand daemon (wikid) restarts while the app runs, and every cached gRPC session credential dies. Queue activity, the Extract/format-job button, chat commands, and store writes all stayed broken until app relaunch, because nothing re-admitted on daemon-unauthenticated failures. Production evidence: 108 unauthenticated failures in 9 minutes, all on queue-family call sites, starting 19 seconds after app launch and a daemon restart.
- Queue and chat commands now share an actor-backed `GRPCQueueSession` per coordinator endpoint: single-flight admission, one-shot re-admission on a daemon session rejection (the first rejected caller installs the replacement before suspending, so a burst triggers one refresh), superseded clients closed, late failures from a superseded client joining the replacement instead of double-retrying.
- `LazyGRPCStoreTransport` keeps its own actor-owned admission with a generation: a daemon session rejection detaches only the failed session (concurrent calls join the existing replacement), and `stopStoreEvents(notifying:)` fans the rejection to stores so the replacement re-handshakes — closing a silent-stream-loss hole.
- Shared discriminator `isDaemonSessionRejection`: typed `.unauthenticated` carrying a `daemonInstanceID` and not a transport failure. Client-side unauthenticated throws never trigger re-admission; a superseded-session local rejection can retry through the replacement generation.
- Terminal invalidation now surfaces as a typed error instead of `CancellationError`, so XPC invalidation drives the degradation surface instead of failing silently (a full reopen path remains a documented follow-up).
- `DaemonTransportAppCoordinator` clears the chat coordinator when interruption re-registration fails, and closes unused initial admissions on failed or retried reconnects.
- A regression test reproduces the production failure against a live listener: revoke all sessions while the old listener stays reachable, then assert one shared re-admission covers queue snapshot, chat stop, and a store handshake.

## Verification

- `make build`, `make test`, and `make lint` exited 0 (lint clean on 835 files).
- Opt-in suites exited 0: `GRPCStoreDispatchTests` (15 tests) twice, `GRPCStoreSubscriptionTests`, `AppDaemonTransportBudget`, and `StoreStagingRecoveryTests`.
- The parent re-ran build, full suite, lint, all four opt-in suites, and `git diff --check` first-hand on the final tree.
- Production evidence recorded: `tmp/evidence-unauth.log` (108 failures, queue-only, none on store/reader/tabs channels).

## Known limits

- XPC invalidation is not a credential rejection: terminal invalidation now surfaces typed to the degradation surface, but rebuilding the store composition on invalidation remains a follow-up.
- A retried RPC does not synthesize a handshake or rewrite an old mutation stamp; existing epoch-mismatch and reconciliation rules apply.
- Registry and search keep their per-call bootstrap behavior (correct but chatty; memoization deferred).
- Deferred follow-ups from the independent audit: dead instance form of `DaemonGRPCSession`; bootstrap erasing `CancellationError`; unused admission `expiresAt`; router `StoreBox` pruning; late interruption fan-out stamping; the app-side getPage inline-body path never matching the lazy wrapper.
