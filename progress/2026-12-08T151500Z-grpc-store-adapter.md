---
timestamp: 2026-12-08T15:15:00Z
title: gRPC store adapter coverage
branch: feature/grpc-cutover
status: in-progress
---

# gRPC store adapter coverage

## Progress

- Added `wikiStrategyRevision` and `workspacePageVersion` to `StoreSmall`. Both preserve optional values and check the reply wiki and operation.
- The transport has 18 explicit mappings out of 159 enum cases. The other 141 still fall through to `capabilityMismatch`. This is not a list of schema gaps. The app still uses XPC for store calls.
- Before enabling mutation submission, align the digest used for recovery with the exact payload the daemon records. Do not replay a submission when recovery returns unknown.

## Verification

- Native `wikid` build exited 0. Target completed in 6.66 seconds.
- `make build` exited 0. The build signed the app with File Provider enabled.
- `make test` exited 0. No isolated rerun was necessary.
- The requested focused SwiftPM command exited 0 and logged passes for all five named suites. These results do not establish parity for the remaining transport calls.
