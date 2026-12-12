---
timestamp: 2026-12-12T021000Z
title: gRPC store transport dispatch
branch: feature/grpc-store-dispatch
status: in-progress
---

# gRPC store transport dispatch

## Progress

- `GRPCStoreTransport.send` now routes 82 store operations to their existing gRPC mappings: 20 small, 25 list, and 37 blob. Before this change those mappings had no call sites.
- `GRPCStoreTransport+Dispatch.swift` holds the one exhaustive route table for all 159 operations. A new `DaemonStoreOperation` fails to compile until it is classified.
- The 23 dedicated operations keep their inline paths.
- The 50 mutation operations still fail with `capabilityMismatch`. Mutation submission stays off until the recovery digest matches the daemon record.
- `getPage`, `upsertPage`, `sessionBootstrap`, and `sinkHandshake` have no gRPC mapping yet.
- The app still uses XPC for store calls. Nothing injects `GRPCStoreTransport` into the app.
- Known limit: the daemon's StoreBlob request mapping sends no mutation stamp, and `DaemonStoreCommandExecutor.requireStamp` rejects writes without one. Blob-family writes therefore fail over gRPC.
- Known limit: the daemon encodes staged payloads with `JSONEncoder`, which does not fix key order. Equal content can stage as different bytes on separate calls.
- Next: carry the mutation stamp on blob requests, make payload digests stable, then enable mutation dispatch.

## Verification

- `make build` exited 0.
- `make test` exited 0. `GRPCStoreOperationRouteTests` runs in the default graph and checks exact family membership for every operation.
- `scripts/test-optin-app-tests-reconciled.sh --expect GRPCStoreDispatchTests --filter GRPCStoreDispatchTests` exited 0 in 8 consecutive runs. CI does not run this suite.
- `GRPCStoreDispatchTests` runs against a live in-process listener and real daemon store handlers. It proves all 82 operations reach their mapping, and it compares nine read operations with the legacy XPC exporter.
- `make lint` exited 0.
