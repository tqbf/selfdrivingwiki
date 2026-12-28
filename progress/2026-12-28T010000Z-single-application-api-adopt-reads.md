---
timestamp: 2026-12-28T010000Z
title: One application API Phase 2 — the app reads pages, page lists, and wikis through wiki.api.v1
branch: feature/single-api-adopt-reads
status: implemented
---

# One application API Phase 2 — the app reads pages, page lists, and wikis through wiki.api.v1

## Progress

Phase 2, item 4 of [`plans/single-application-api.md`](../plans/single-application-api.md) starts here: the app adopts its first operations through `wiki.api.v1`. This is the first slice where one application API (decision D1) is true in the running app.

**The reads were wire-blocked first.** An investigation of each read against the app's decode targets found that every public copy lacked fields the app models require. `GetPage` carried no version id, so the metadata and the body could come from two versions. `PageSummary` had no `created_at`. `ListPages` could not express a sort order. `Wiki` carried only an id and a display name.

**Additive schema change (decision D8).** `wiki.api.v1` gained these fields with new numbers: `Page.created_by` (9), `Page.last_edited_by` (10), `PageSummary.created_at` (5), `ListPagesRequest.sort_by` (4) with the `PageSortBy` enum, `Wiki.created_at` (3), `Wiki.last_used_at` (4), and `Wiki.home_page_id` (5). `GetPage` now resolves the head version id on the page and on its content reference, so the body read pins to the version the page describes. `plans/application-protocol-v1.md` describes the new shapes. The baseline was regenerated. `make check-wiki-api-proto` passes its breaking check.

**One correction to the overlap table.** `ReadPayloadChunk` reads session-scoped staged handles, not content. It is store plumbing, so it is tagged `internal` and removed from `pending-public`, which now has 11 RPCs.

**The adoption.** `WikiApiSessionClient` in `Sources/WikiDaemonGRPC/WikiApiSessionClient.swift` shares the Unix-socket transport and the session bearer with `AppDaemonSessionClient`. `GRPCStoreTransport.getPage` and `GRPCStoreTransport.listPages` call `wiki.api.v1` `GetPage` and `ListPages` and decode the same app models the app–daemon path produced. `DaemonGRPCSession.listWikis()` calls `wiki.api.v1` `ListWikis`. `AppDaemonProtoCoverageTests` gains `adoptedRPCs` with `GetPage`, `ListPages`, and `ListWikis`. The app–daemon copies stay in the schema with their tags until they retire under decision D4.

**Not adopted.** `ReadPayloadChunk` is internal. `GetSource` has no equivalent read in the transport today. `GetCapabilities` stays on the app–daemon contract, because its reply carries the daemon instance ID that the app binds its credential to.

## Known gaps

- `GetPage` reads the page metadata and the head version id in two store reads. A page edited between the two pairs older metadata with the newer version id. The version id and the body still agree. The code documents this.
- `plans/application-protocol-v1.md` says `ListWikis` serves display-name order. The daemon serves most-recently-used order. The app depends on the most-recently-used order.
- The app's registry reads still ride the legacy XPC path. `DaemonGRPCSession.listWikis()` has no production caller.

## Verification

`WikiApiSessionClientTests` drives a recording server and covers the new fields, each sort order, the not-found contexts, and the revoked-session failure. `WikiApiSocketTests` asserts each new field and each sort order on the socket. `WikiAPIContractTests` gained the new message shapes. `adoptedRPCsCarryPendingPublicTags` and `adoptedRPCsLeaveTheAppDaemonWrappers` prove the adoption.

`make build`, `make test`, `WIKIFS_APP_TESTS=1 swift build --build-tests`, and `make check-app-daemon-proto` pass. The hosted read-path suites match the lower layers, with only the two known pre-existing failures. An independent review returned APPROVE.
