---
timestamp: 2026-12-17T211500Z
title: Map markdown header origin through gRPC replies
branch: fix/grpc-markdown-header-origin
status: in-progress
---

# Map markdown header origin through gRPC replies

## Progress

- Root cause of the surviving "Metadata unavailable" symptom: the gRPC cutover (#1508) left BOTH markdown-version header mappers — `blobMarkdown` (`GRPCStoreMapping+BlobMappers.swift:39`) and `sourceMarkdownVersionHeader` (`GRPCStoreMapping+ListMappers.swift:155`) — copying every `DaemonSourceMarkdownVersionHeader` field except `origin`. Every header reached the client with origin unset, and the client's `storeMarkdownHeader` (`GRPCStoreTransport+Blob.swift`) refused the reply with `.storeUnexpected` "Markdown version reply is missing its origin". Seed-v1 processed-markdown writes, `processedMarkdownHead`, and `processedMarkdownHistory` have failed over gRPC since the cutover; the XPC transport carried the JSON DTO (which has origin) and worked.
- The failure was invisible until #1512 unmasked context-less `.storeUnexpected` messages: production logs on 2026-12-16 17:07–17:13 showed only "Invalid store error context for storeUnexpected". After relaunching a #1512 build, the same seed failure surfaced the real message, and the live log-watcher captured it (`source=01M4HX287N4M5NVH5MC8N5CKAV`).
- Fix: both mappers now map origin through an exhaustive five-case switch (`.extraction`, `.user`, `.revert`, `.source`, `.transcript` → same-named proto cases) with no `default` arm, so future enum drift is a compile error instead of silent field loss. The stale client comment ("The current daemon omits origin even though the DTO requires it.") is updated; its fallback throw is retained as the loud contract check.
- Regression test `markdownHeaderOriginsMapThroughHeadAndHistoryReplies` (in `GRPCStoreDispatchTests`) pins all five origins round-tripping through both reply paths (`blobMap(DaemonProcessedMarkdownHeadReply)` and `listProto(DaemonProcessedMarkdownHistoryReply)`).
- DTO field audit: no other field of `DaemonSourceMarkdownVersionHeader` is dropped by either mapper.
- Amplifier observed live (NOT fixed here): each daemon-side append commit triggers a serialized `GRDBWikiStore.reembedSource` of the full body (124,802 bytes / 38 chunks observed), so replies can miss the client's 30-second deadline while the daemon grinds; the client then re-seeded, accumulating duplicate daemon-committed seed versions. Follow-ups: decide whether re-embed belongs inline behind `appendProcessedMarkdown`, review the 30s deadline, and deduplicate seed versions on affected sources.

## Verification

- `make build` exited 0 (coding agent and parent, independently).
- `make test` exited 0 on the parent's run of the final tree ("✓ tests pass"). The coding agent's earlier run had one unrelated timing failure (`immediateResultCancellationNeverLeavesARegisteredWaiter`, 60s limit) while the app's retry storm and re-embed grinding loaded the machine; the parent's clean-machine rerun passed.
- Opt-in suite `GRPCStoreDispatchTests` exited 0 via `scripts/test-optin-app-tests-reconciled.sh` (17 tests, including the new five-origin round-trip test).

## Known limits

- The fix restores correct replies; it does not repair data already damaged by the retry loop — affected sources may hold duplicate daemon-committed seed v1 versions pending the dedup follow-up.
- The inline re-embed serialization behind append and the 30-second client deadline are unchanged; verified only that the origin fix stops the client-side retry loop at its head (reads see the committed version).
