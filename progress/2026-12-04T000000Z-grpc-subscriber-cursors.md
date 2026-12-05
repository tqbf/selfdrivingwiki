---
timestamp: 2026-12-04T000000Z
title: Per-subscriber store event cursors
branch: feature/grpc-subscriber-cursors
status: complete
---

# Per-subscriber store event cursors

## Progress

The daemon's bounded per-wiki store event ring is now the shared scoped log for both adapters. Each gRPC SubscribeEvents stream reads at its own cursor — wiki-scoped subscribe requests carry an optional epoch and sequence, replay is exact and gap-free, and live delivery follows without a gap. Cursor eviction from the bounded ring or an epoch change surfaces as the typed resync-required failure. The schema expansion is additive: the store-event arm joined the SubscribeEvents envelope and StoreEventCursor names the resume position.

The legacy XPC path keeps its handshake shape, historical baseline, and survivor replay, and now reads the same ring, so parity compares one log. The registry stream is unchanged and takes no cursor. Schema docs now state the per-family sequence semantics and that an unknown or unprepared wiki waits silently — clients confirm the wiki exists before subscribing. Subscribe validation names the actual client mistake (missing wiki, registry with a cursor, store on a server without streaming).

## Verification

- `make build` and `make test` passed on macOS.
- `make check-app-daemon-proto` passed: no drift against the pinned tools, compatibility baseline intact, and the negative breaking-change control rejected.
- The opt-in event suites passed: the original DaemonStoreEventTests pass unchanged (XPC untouched), plus new coverage for same-wiki cursor independence, overflow isolation, epoch mismatch, and two end-to-end gRPC streaming tests over a real HTTP/2 Unix-socket server — ordered StoreEvent payloads, a second subscriber resuming at its own cursor while the first stays live, and typed resync-required on the wire.
- OpenAI authored the implementation. GLM 5.3 reviewed it independently and requested the end-to-end test land with the branch; it did, with its diagnostic and contract-doc findings applied.
