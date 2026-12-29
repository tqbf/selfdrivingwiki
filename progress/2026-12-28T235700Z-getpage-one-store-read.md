---
timestamp: 2026-12-28T235700Z
title: GetPage reads page metadata and head version id from one store snapshot
branch: feature/single-api-getpage-atomic
status: complete
---

# GetPage reads page metadata and head version id from one store snapshot

## Progress

The read-adoption note
(`progress/2026-12-28T010000Z-single-application-api-adopt-reads.md`) recorded
a known gap: the daemon's `GetPage` read the page metadata in one store read
and resolved the head version id in a second, so a page edited between the two
paired older metadata with the newer version id. The code documented the race
in two places (the `reads.pageHeadVersionID` seam wiring in `main.swift` and
the handler comment in `WikiApiServiceProvider.swift`).

The two facts now come from one store snapshot:

- `GRDBWikiStore.pageWithHeadVersion(id:)` (new, `Sources/WikiFSCore/Store/
  GRDBWikiStore.swift`) reads the page row and the head version id (the
  explicit `page-content` ref, else the latest version — the same rule
  `pageHeadVersionID` applies) in ONE `dbWriter.read`, using the ASYNC read
  overload so the block runs inside a deferred read transaction. GRDB's
  synchronous `read` overload does not begin a transaction — its SELECTs
  could straddle a commit — which the new store-concurrency test caught
  during development. The `WikiStore` protocol gains `pageWithHeadVersion`
  with a compose-two-reads default (documented as not snapshot-isolated);
  `GRDBWikiStore` overrides it.
- The store executor's `.getPage` arm uses the combined read and carries the
  resolved id on `DaemonGetPageReply.headVersionID` (additive optional field,
  wire-compatible both directions).
- `GRPCStoreMapping.getPageReplyWithHeadVersion` decodes the DTO to the reply
  AND the id; `getPageReply` delegates to it. `getPageRead` in `main.swift`
  runs the ONE dispatch both surfaces share: the app–daemon GetPage RPC
  serves the reply, and the WikiApi GetPage seam serves the pair — no
  dispatch path re-reads the head after the metadata.
- The `WikiApiServiceProvider.Reads` seam changed shape: `getPage` returns
  `PageRead` (reply + head version id) and the separate `pageHeadVersionID`
  closure is removed, so a second read is not representable through the
  seam. The provider's handler pins the id on the page and on its content
  reference from that pair; `ReadContent` still serves the pinned version.
  Reply fields, pins, and error mapping are unchanged. The stale
  "self-consistent across two reads" comments are gone.

## Verification

- `make build` — ✓ built `build/Self Driving Wiki.app` (exit 0).
- `swift build --build-tests` — ✓ (exit 0).
- `swift test --filter StoreConcurrencyTests` — 9/9 pass, including the two
  new tests: `pageWithHeadVersionPairsMetadataAndHeadVersionID` (a new
  version moves both facts together) and
  `pageWithHeadVersionPairsMetadataWithItsHeadVersionUnderConcurrentWrites`
  (a writer moves the head while a reader records snapshots; every recorded
  pair's head version row names the same title the metadata carried — a
  two-read composition fails this pairing).
- `swift test --filter WikiApiSocketTests` — 13/13 pass, including
  `getPageResolvesHeadVersionIDWithoutASecondRead`: one GetPage RPC makes
  exactly ONE seam read (`recordedGetPageReads.count == 1`) and the reply
  pins the id that read returned on the page and its content reference.
- `swift test --filter WikiApiSessionClientTests|WikiApiAuthorizationTests|GRPCStoreDispatchTests` — 18/18 pass.
