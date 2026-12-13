---
timestamp: 2026-12-12T234900Z
title: gRPC store wire gaps for stamps, epoch and event baseline
branch: feature/grpc-store-wire-gaps
status: in-progress
---

# gRPC store wire gaps for stamps, epoch and event baseline

## Progress

- Added four additive fields to the store schema. `StoreSmallRequest.stamp = 39` carries the stamp for the four small mutators. `GetStoreSessionBootstrapReply` gains `daemon_epoch = 5`, `event_cursor_epoch = 6`, and `event_cursor_sequence = 7`.
- Small-family writes now work over gRPC. The client sets the stamp on `setMetadata` and the three vacuum operations. The daemon returns the stamp from the envelope, rejects a stamp on a read, and passes it to the executor.
- `DaemonStoreOperation.smallMutators` is the one list of small mutators. The executor, the daemon mapping, and the client use it.
- The `getStoreSessionBootstrap` handler captures the event position before it reads the snapshot. A subscription that resumes from that position receives every store event after the snapshot.
- The client routes `.sessionBootstrap` to a typed call that returns the legacy snapshot, the daemon epoch, and the event position. The envelope reply carries the snapshot only.
- `getPage`, `upsertPage`, and `sinkHandshake` still have no gRPC mapping.
- Known limit: renderer claims cross the wire as reference strings only. The app reads the reference and takes presentation fields from its local catalog.
- Known limit: the legacy bootstrap type requires a change token. An absent wire token decodes as an empty string.
- Known limit: `upsertPage` has no client stamp, no provenance, and no event echo on its dedicated RPC.
- Next: build the store event stream client and replace the handshake, then map the page RPCs.

## Verification

- `make check-app-daemon-proto` printed `ALL PASSED`. Drift is none and the breaking check is compatible against the committed baseline.
- `make build` exited 0.
- `make test` exited 0. `AppDaemonSmallStampMappingTests` and `GRPCStoreOperationRouteTests` run in the default graph.
- `scripts/test-optin-app-tests-reconciled.sh --expect GRPCStoreDispatchTests --filter GRPCStoreDispatchTests` exited 0 in 5 consecutive runs. The suite compares `setMetadata` and a dry-run vacuum with the legacy XPC exporter, and compares the bootstrap snapshot on a fresh wiki and after a strategy save.
- The same runner exited 0 for `GRPCStoreSubscriptionTests` and `StoreStagingRecoveryTests`. `GRPCStoreSubscriptionTests` proves that a write after the bootstrap reaches a subscription that resumes from the bootstrap position.
- `make lint` exited 0.
