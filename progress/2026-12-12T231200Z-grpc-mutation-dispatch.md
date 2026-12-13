---
timestamp: 2026-12-12T231200Z
title: gRPC mutation dispatch and canonical request encoding
branch: feature/grpc-mutation-dispatch
status: in-progress
---

# gRPC mutation dispatch and canonical request encoding

## Progress

- The 50 mutation-family operations now route over gRPC through `sendMutation`. The route case is `.mutation`.
- Fixed an unstable admission fingerprint on the gRPC path. The daemon rebuilt each legacy request payload with a new `JSONEncoder`, which does not fix key order. A repeated stamped request could then fail the fingerprint check instead of joining the first execution.
- `GRPCStoreMapping.encodeLegacyRequest` encodes legacy request payloads with sorted keys. Every request mapping and two handlers use it.
- The recovery contract is now fixed: the fingerprint is `SHA256(operationName ++ canonicalJSON(request))`. A resolver computes the digest with the same encoder.
- Mutation replies are encoded with sorted keys on the client, so a replayed cached outcome returns the same bytes as the first reply.
- `getPage`, `upsertPage`, `sessionBootstrap`, and `sinkHandshake` still have no gRPC mapping.
- Known limit: the gRPC wire does not expose the daemon epoch that a mutation stamp must carry. The app cannot stamp a write over gRPC until an additive field exposes it.
- Known limit: `setMetadata` and the three vacuum operations still have no stamp field on the wire.
- Next: expose the daemon epoch, add the small-family stamp field, then map the page RPCs and session bootstrap.

## Verification

- `make build` exited 0.
- `make test` exited 0. `AppDaemonLegacyRequestEncodingTests` and `GRPCStoreOperationRouteTests` run in the default graph.
- `scripts/test-optin-app-tests-reconciled.sh --expect GRPCStoreDispatchTests --filter GRPCStoreDispatchTests` exited 0 in 5 consecutive runs. The suite proves typed dispatch for all 50 mutation operations, compares four mutation writes with the legacy XPC exporter, and checks replay, fingerprint mismatch, and recovery.
- `make lint` exited 0.
