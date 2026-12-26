---
timestamp: 2026-12-26T190500Z
title: One application API Phase 3 — chat requests on the gRPC session
branch: feature/single-api-chat-grpc
status: implemented
---

# One application API Phase 3 — chat requests on the gRPC session

## Progress

Phase 3 of [`plans/single-application-api.md`](../plans/single-application-api.md) moves the chat request surface onto the app–daemon gRPC session. The chat RPCs stay `internal`.

`GRPCChatCommands` in `Sources/WikiFS/Chats/ChatDaemonCoordinator.swift` routes `StartChat`, `ContinueChat`, and `SendChatMessage` through the gRPC session, next to the four RPCs that already did. `AppDaemonSessionClient` gains typed wrappers for `GetChatDiagnostics`, `ResetChatDiagnostics`, and `ResolveChatPermission`. The interruption fallback in `Sources/WikiFS/Queue/DaemonTransportAppCoordinator.swift` rebuilds chat on a gRPC session, so no production chat request path uses the XPC workload client. Chat events still ride the XPC workload stream, because the daemon does not serve the chat event family yet.

Three RPCs stay on the XPC workload client: `GetChatDiagnostics`, `ResetChatDiagnostics`, and `ResolveChatPermission`. Their proto shapes cannot carry the legacy payloads. The diagnostics reply has no fields for the snapshot envelope. The reset needs a process identity and an export reference that the legacy exporter never produces. The permission request needs a request id that the legacy chat runtime does not track. A faithful move needs a schema change first. `AppDaemonProtoCoverageTests` keeps them in `schemaOnlyRPCs` for that reason and classifies 46 production RPCs and 8 schema-only RPCs.

One behavior differs by design. On gRPC, `StartChat` with a thinking option fails with a typed capability mismatch and creates no chat. The daemon rejects non-empty thinking options by design (#1496). No app call site constructs `ChatStartRequest` today.

## Verification

`swift test --filter 'Chat|AppDaemonProtoCoverageTests'` passes 388 tests in 68 suites. `AppDaemonChatRoutingTests` drives the three moved RPCs through a real in-process provider over a Unix socket and asserts the mapped request fields and the reply. The helper waits for listener readiness with a bounded probe before any client dials. Five consecutive runs under `WIKIFS_APP_TESTS=1` passed 6 tests each.

`make build` and `make test` pass. The hosted app test bundle under `WIKIFS_APP_TESTS=1` has 29 failures that also fail on the branch base without this change.
