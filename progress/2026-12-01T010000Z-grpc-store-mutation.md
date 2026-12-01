---
timestamp: 2026-12-01T01:00:00Z
title: Daemon-side gRPC store mutations
branch: feature/grpc-store-mutation
status: complete
---

# Daemon-side gRPC store mutations

## Progress

The authenticated `StoreMutation` RPC maps typed requests to the existing stamped daemon executor. It returns typed outcomes and ordered event echoes. The mapper rejects malformed request IDs and missing required fields before dispatch. Persisted chat-turn replies retain submission, state, and usage. The mutation route prefers exact decimal costs and retains the approximate double for older readers.

XPC remains the production default. The blob completion route and usage summary still need exact-cost alignment.

## Verification

- `make build` and `make test` passed on macOS.
- `make check-app-daemon-proto` passed with the existing compatibility baseline.
- The opt-in `StoreMutationTransportParityTests` suite passed. It compares the in-process XPC exporter path with the gRPC mapping and executor path on separate SQLite stores. It does not send a live gRPC request or cover every mutation arm.
- OpenAI authored the implementation. GLM 5.3 independently reviewed and approved the corrected daemon-side slice.
