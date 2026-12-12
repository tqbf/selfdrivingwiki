---
timestamp: 2026-12-12T225300Z
title: gRPC blob-family write stamps
branch: feature/grpc-blob-write-stamps
status: in-progress
---

# gRPC blob-family write stamps

## Progress

- Blob-family writes now carry the caller's mutation stamp over gRPC. Each of the 27 write messages already had a stamp field. The client did not set it, and the daemon mapping dropped it.
- The client sets the stamp in one place, at the shared blob request seam. A stamp on a blob read fails with `invalidRequest` before any call.
- The daemon reads the stamp from the write arm, checks the request ID, and passes it to the executor.
- `mutationWireStamp(for:)` is the one validator for the stamp on both the blob and the mutation paths.
- A write without a stamp still fails typed. The daemon rejects an unstamped mutator.
- Known limit: `setMetadata` and the three vacuum operations require a stamp, but `StoreSmallRequest` and its operation messages have no stamp field. These writes fail over gRPC until the schema gains one.
- Known limit: the daemon builds each legacy payload with a new `JSONEncoder`, which does not fix key order. Two identical submissions can therefore produce different admission fingerprints.
- Next: add a stamp field for small-family writes, make payload fingerprints stable, then enable the mutation family.

## Verification

- `make build` exited 0.
- `make test` exited 0. `AppDaemonBlobStampMappingTests` runs in the default graph.
- `scripts/test-optin-app-tests-reconciled.sh --expect GRPCStoreDispatchTests --filter GRPCStoreDispatchTests` exited 0 in 5 consecutive runs. The suite compares four blob writes over gRPC with the legacy XPC exporter.
- `scripts/test-optin-app-tests-reconciled.sh --expect StoreStagingRecoveryTests --filter StoreStagingRecoveryTests` exited 0.
- `make lint` exited 0.
