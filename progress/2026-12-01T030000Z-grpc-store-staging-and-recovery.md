---
timestamp: 2026-12-01T030000Z
title: Daemon-side gRPC staging and recovery
branch: feature/grpc-store-staging-and-recovery
status: complete
---

# Daemon-side gRPC staging and recovery

## Progress

The authenticated staging RPCs now serve real payloads. Begin, chunk append, and commit bind every upload to the issuing session's XPC connection ID. Disconnect sweeps that session's uploads and handles, and expiry stays unchanged. Chunk limits, sequential indexes, and running digests stay in the shared executor. Read returns committed bytes.

ResolveStoreOutcome joins in-flight requests or returns cached results. It never dispatches a mutation. Older epochs resolve as unknown so callers reconcile instead of replaying. GetStoreSessionBootstrap returns daemon-authoritative extraction claims, sorted renderer claims, the change token, and the strategy snapshot. It never mints credentials or epochs.

The review found the new handler closures were never installed in the live coordinator, so the whole production Handlers value is now forwarded. It also found the merged mutation, small, list, and blob routes decoded the daemon's outer reply envelope with the inner decoder, which would fail on every live dispatch. Those routes now share one unwrap helper. A coordinator-level test drives an authenticated staging RPC through the production provider so this class of gap stays visible.

Accepted deviations: the begin purpose field has no legacy consumer and is dropped; bootstrap claim strings serialize from a set with hash-stable ordering; store failures surface as a generic gRPC message with typed detail in the workload error context.

## Verification

- `make build` and `make test` passed on macOS.
- `make check-app-daemon-proto` passed with no drift against the compatibility baseline.
- The opt-in `StoreStagingRecoveryTests` suite passed: upload lifecycle parity against the XPC exporter, chunk round-trip, disconnect isolation, cross-session ownership rejection, five resolution semantics, bootstrap mapping, coordinator dispatch, and the production decode regression.
- OpenAI authored the implementation. GLM 5.3 independently reviewed it, requested changes, and the corrections were verified against the current tree.
