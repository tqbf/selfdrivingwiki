---
timestamp: 2026-12-28T041500Z
title: One application API — the last three chat RPCs move off XPC onto gRPC
branch: feature/single-api-xpc-chat
status: implemented
---

# One application API — the last three chat RPCs move off XPC onto gRPC

## Progress

This slice of [`plans/single-application-api.md`](../plans/single-application-api.md) closes the chat part of the XPC gap. `GetChatDiagnostics`, `ResetChatDiagnostics`, and `ResolveChatPermission` stayed on XPC because the proto messages could not carry what the legacy payloads need. They now ride the gRPC session, so no production chat request path uses XPC.

**Schema (additive, new numbers only).** In `Protocol/app-daemon/proto/wikid/appdaemon/v1/chat.proto`, `GetChatDiagnosticsRequest` gains `version = 2`, and the reply carries the full snapshot envelope: the exporter version, the process identity, the entries, the dropped count, and the export reference. `ResetChatDiagnosticsRequest` gains `version = 3` and `chat_id = 4`. Its process identity and export reference are now the required binding. `ResolveChatPermissionRequest` keeps its shape, and its `request_id` is now real.

**The request id.** The chat runtime already derives a stable id when it raises a permission. `PendingPermission` carries it to the app, and the app echoes it. The daemon binds the decision to it. A missing pending permission or a stale id is a typed capability mismatch.

**Daemon.** The diagnostics exporter hands out a binding with the same sequence the XPC path used. The reset drains only on an exact echo of the binding, so a stale acknowledgement cannot rotate a newer ring.

**App.** `GRPCChatCommands` routes the three through the gRPC session and no longer takes an XPC workload client. The interruption fallback in `DaemonTransportAppCoordinator` rebuilds chat on a gRPC session only.

**Integration.** A later commit on this branch removes the XPC workload client that `GRPCQueueEngineProxy` stored but no longer read once this slice and the two sibling slices landed together.

## Verification

`AppDaemonChatRoutingTests` gains behavioral tests for the three: the request mapping, the decoded envelope, the echoed export binding, the typed rejections, and an undecodable envelope. `AppDaemonProtoCoverageTests` classifies 39 production RPCs, 5 schema-only RPCs, and 3 adopted RPCs.

`make build`, `make test`, `WIKIFS_APP_TESTS=1 swift build --build-tests`, the serialized socket split, and `make check-app-daemon-proto` pass. The hosted chat suites pass.
