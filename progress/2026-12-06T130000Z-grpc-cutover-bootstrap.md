---
timestamp: 2026-12-06T00:00:00Z
title: App daemon gRPC cutover preparation
branch: feature/grpc-cutover
status: in-progress
---

# App daemon gRPC cutover preparation

## Progress

- Extracted `DaemonGRPCSession.bootstrap(connection:)`. This function returns a typed session client after XPC admission and the gRPC handshake. The caller owns the client lifetime.
- Queue activation and reconnect use `GRPCQueueOwnershipClient` to read the serving epoch. The coordinator closes that gRPC session after the acceptance attempt. It still uses XPC for queue commands, chat commands, and callbacks; the app also retains its XPC store transport.
- The app’s `GRPCWikiRegistryInvoker` sends create, rename, and delete over gRPC. It opens a session per mutation and does not retry a mutation if the reply is lost.
- Queue cancel, retry, reorder, and active-work checks use gRPC. Bulk cancellation stays on XPC because the app command spans wikis and the gRPC request requires a single wiki. Pause, resume, and halt use gRPC for ingestion and transcription. Extraction controls and completion waits stay on XPC because the gRPC schema cannot represent them.
- Keep `registerEventSink` and its daemon handler for the store router and queue/chat sink. The service does not yet serve queue or chat subscriptions. No selectors were removed.
- Next: add and inject typed workload adapters, then remove legacy XPC selectors and flip the contract. Keep the CLI domain-socket dispatcher. Add a test-only XPC baseline for the paired latency benchmark.

## Verification

- Both native SwiftPM target builds (`wikid` and `WikiFS`) exited 0.
- `make build` and `make test` exited 0.
- `WIKIFS_APP_TESTS=1 swift test --filter AppDaemonBootstrapOnlyContractTests` exited 0 (three tests, pre-cutover contract).
- `make benchmark-app-daemon-grpc` exited 2. The script reported `NOT READY` and returned 3 because the paired harness is absent.
- No suites named `AppDaemonTransportParityTests` or `AppDaemonSessionRecoveryTests` were found.
