---
timestamp: 2026-12-15T133000Z
title: Development switch for the app wiki-store transport
branch: feature/grpc-app-transport-switch
status: in-progress
---

# Development switch for the app wiki-store transport

## Progress

- The app can now run wiki-store traffic over gRPC behind a development switch. The default stays XPC and nothing on the XPC path changed. Queue and workload transports are untouched.
- `StoreModeConfiguration` resolves the transport once at launch: env `WIKIFS_GRPC_STORE=1` or a true user default of the same key selects gRPC. The app logs the selection.
- `WikiFSApp` builds a `LazyGRPCStoreTransport` when gRPC is selected. It shares one `AppDaemonSessionClient` and one transport across wiki sessions, opens the session on first use through the existing XPC admission helper, and closes client and streams on reset or quit.
- `DaemonStoreEventRouter.makeStoreFactories` now selects the transport per store session, registers stores weakly, forwards event envelope JSON through the existing delivery path, and scopes stream failures by wiki. With XPC selected it returns exactly the previous factories.
- `RemoteWikiStore.invalidateStoreEventStream(error:)` is the stream-failure seam. It logs the wiki and error, runs the existing epoch-mismatch reset (epoch, phase, handshake task, reload latch; token and watermark history retained), notes degradation, and fires the one reload signal per epoch. It emits no store event.
- `GRPCStoreTransport` streams are now keyed by wiki with per-task identities. A second wiki's handshake cannot cancel another wiki's live stream, stale stream-end callbacks are ignored, and a unary failure no longer stops unrelated streams. Bootstrap also arms streams for wikis absent from the daemon-wide handshake snapshot.
- The app shutdown path closes the gRPC store. An XPC interruption of the admission connection resets the gRPC session, because admission rides XPC.

## Verification

- `make build`, `make test`, and `make lint` exited 0. The coding agent could not compile on this machine while the Metal toolchain was missing; the parent fixed two compile errors and ran the gates after the toolchain was restored.
- `GRPCStoreDispatchTests` (15 tests) passed in two consecutive opt-in runs. The new end-to-end test drives the real factory with two wikis over one shared client: a page write on the first wiki delivers through the app event path after the second wiki's handshake, a simulated stream failure invalidates only that wiki's session, and a re-warm restores it without fabricated events.
- `transportSwitchDefaultsToXPC` pins the resolver logic and the exact XPC identity selection.
- `GRPCStoreSubscriptionTests` and `StoreStagingRecoveryTests` passed one opt-in run each.
- `git diff --check` was clean.

## Known limits

- The integration test substitutes the admitted listener client instead of live XPC admission; the admission helper itself is the production one.
- Stream failure is simulated at the router seam, not by killing a live subscription.
- A stream that ends while a bootstrap is still being applied can race session application; not hardened yet.
