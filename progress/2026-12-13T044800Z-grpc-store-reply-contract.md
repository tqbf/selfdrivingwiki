---
timestamp: 2026-12-13T044800Z
title: gRPC store reply contract
branch: feature/grpc-store-reply-contract
status: in-progress
---

# gRPC store reply contract

## Progress

- `RemoteWikiStore` decodes every store reply as a `DaemonStoreReply` envelope. It treats any error thrown by a transport as a reachability failure.
- `GRPCStoreTransport.send` now returns a `DaemonStoreReply` for success and for typed failures. Before this change it returned the bare operation JSON, returned no result for a chunk acknowledgment, and threw `AppDaemonFailure` for every typed failure.
- `AppDaemonFailure.storeError` is the reverse of `AppDaemonFailure(storeError:)`. It is exhaustive over all 33 codes and returns typed values from the typed context.
- `AppDaemonFailure.isTransportFailure` is true only when an RPC status carried no typed details. The transport rethrows those failures.
- The chunk acknowledgment carries `receivedChunkCount` and `receivedByteCount`, reconstructed in the transport from ordered chunks.
- The parity tests in earlier changes compared the inner value after unwrapping the envelope on the XPC side only. They now compare both transports at the envelope level.
- Known limit: the forward error mapping bounds strings to 300 characters. A round trip truncates a longer value.
- Known limit: a duplicate-content error carries only the identifying subset of the existing source.
- `getPage`, `upsertPage`, and `sinkHandshake` still have no gRPC mapping.
- Next: make the dedicated page RPCs lossless with additive fields, then map them on the client.

## Verification

- `make build` exited 0.
- `make test` exited 0. `AppDaemonStoreErrorReverseMappingTests` runs in the default graph.
- `scripts/test-optin-app-tests-reconciled.sh --expect GRPCStoreDispatchTests --filter GRPCStoreDispatchTests` exited 0 in 5 consecutive runs. One test calls `RemoteWikiStore.sendStore` on a real store over the gRPC transport. A missing chat throws `WikiStoreError.chatNotFound`, and a wrong strategy revision throws `WikiStrategyConflictError`.
- The same runner exited 0 for `GRPCStoreSubscriptionTests` and `StoreStagingRecoveryTests`.
- `make lint` exited 0.
