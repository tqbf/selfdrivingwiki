---
timestamp: 2026-12-14T190000Z
title: Store event stream and handshake over gRPC
branch: feature/grpc-store-event-stream
status: in-progress
---

# Store event stream and handshake over gRPC

## Progress

- `sinkHandshake` now works on the gRPC store transport, and store events reach the app's delivery seam over per-wiki streams. Every store operation is now servable over gRPC. The app still uses XPC.
- New additive RPC `GetStoreSinkHandshake` returns the daemon epoch and one watermark per prepared wiki: wiki ID, change token, and last sequence, sorted by wiki ID. The daemon serves it from a read-only snapshot with no XPC sink registration. The watermark sequence is the coordinator's log tail, not the legacy per-sink delivery watermark. The app flow covers writes between the two baselines through the bootstrap snapshot and change-token reconciliation.
- The transport maps the reply to the legacy `DaemonSinkHandshakeReply` DTO, so `RemoteWikiStore` needs no changes. After a handshake send it starts one store event stream per watermark with the resume cursor `{epoch, sequence}`.
- Client-side dedupe discards frames at or below the watermark. Streams start before the reply is applied, so early events land in the app's existing pre-handshake buffer.
- Frame validation checks store family, matching wiki ID, and matching epoch. Anything else fails the stream with a typed error instead of guessing.
- A typed `resyncRequired` from a stale epoch or an evicted ring ends the stream without fabricating events, and the failure callback reports the wiki and error to the owner. A second handshake replaces the dead stream. The app wiring that reloads on failure is future work.
- Any transport failure during a send stops all streams, because the session is failing anyway.
- The change mapping from proto frames to the legacy event JSON covers every target kind and rejects unspecified kinds explicitly, so a frame the legacy path could not express fails loudly instead of arriving wrong.

## Verification

- `make check-app-daemon-proto` printed `ALL PASSED`. The schema change is additive and the committed baseline is unchanged.
- `make build`, `make test`, and `make lint` exited 0. `AppDaemonProtoCoverageTests`, `GRPCStoreOperationRouteTests`, and `DocumentationContractTests` run in the default graph.
- `GRPCStoreDispatchTests` now has 13 tests and passed in two consecutive opt-in runs, plus one more run during parent review. `GRPCStoreSubscriptionTests` passed once. CI does not run these suites.
- `liveWriteDeliversIdenticalStoreEvents` proves event parity: the same page write is delivered by the legacy exporter and by the gRPC transport, and the decoded envelopes are equal, including the batch.
- `sessionClientReplaysFromOlderCursor` proves three committed writes replay in order from an older cursor.
- `staleEpochEndsStreamAndHandshakeRecovers` proves the resync path: a stale epoch ends the stream with typed `resyncRequired`, nothing is delivered, the subscription count returns to zero, and a second handshake installs a live stream that delivers a new write.
- `handshakeMatchesLegacyMetadataAndUsesGRPCLogTail` proves handshake parity where the baselines agree: epoch, sorted wiki list, and change tokens match the legacy exporter.
- `GRPCStoreOperationRouteTests` shows no unmapped store operations.
- `git diff --check` was clean.

## Known limits

- Delivered event parity is proven for a page write. Other target kinds are mapped name-for-name against the legacy encoder, but no live test proves each of them.
- The app wiring is not connected yet. The transport exposes the delivery seam and the stream-failure callback; reloading and re-handshaking on failure is the app's job.
- The parity fixture uses an in-process XPC exporter, not cross-process XPC.
