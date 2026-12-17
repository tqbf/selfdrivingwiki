---
timestamp: 2026-12-16T223000Z
title: Unmask context-less storeUnexpected wire failures
branch: fix/source-metadata-unavailable
status: in-progress
---

# Unmask context-less storeUnexpected wire failures

## Progress

- Production bug: after a defuddle extraction completed, the app's processed-markdown seed for the source failed and the right sidebar showed "Metadata unavailable". The app-side log showed the daemon failure masked as "Unexpected: Invalid store error context for storeUnexpected" — `WireErrors.storeError` for `.storeUnexpected` required a context case, and context-less failures (message-only, as the daemon's own reply mappers throw from `GRPCStoreMapping+StagingReplies`) were replaced by the generic `invalidContext` string, erasing the daemon's actual diagnostic.
- `WireErrors.storeError` now returns `.unexpected(message)` for `.storeUnexpected` without a matching context — the daemon's real message survives to logs and UI.
- Decode validation updated: message-only `.storeUnexpected` failures are accepted at decode (reply mappers legitimately send them), moving that combination out of the requires-typed-arm list. Typed diagnostics still decode to the typed arm and win over the message.
- Audited every sibling context guard (`storeOpenFailed`, `storeSqlite`, `pageNotFound`, `chatNotFound`, `sourceNotFound`, `sourceVersionNotFound`, `sourceMarkdownVersionNotFound`, `noProcessedMarkdown`, `deletionRestricted`, `invalidBookmarkRow`, `invalidRendererEventID`, `duplicateContent`, `duplicateURL`, `pageConflict`, `pageCreateConflict`, `pageExpectedTargetMissing`, `strategyRevisionConflict`, `sourceMarkdownConflict`, `outcomeUnknown`): daemon producers use typed contexts; no other context-free daemon producer exists.
- Staging repro: the raw UTF-8 markdown shape used by `RemoteWikiStore.appendProcessedMarkdown` (begin/chunk/commit through the real request/reply mappers) produces a VALID commit reply — declaredByteCount 114,400, SHA-256 64-hex, mapped size/digest and exact read-back match. The clean-path staging commit does not fail; the production failure carried additional live state that the unmask will reveal on next occurrence.

## Verification

- `make build`, `make test`, `make lint`, and `git diff --check` exited 0, re-run by the parent on the final tree.
- Wire tests exit 0: message-only `.storeUnexpected` round-trip preserves the daemon message; typed diagnostics still win; every code's context-less conversion pinned.
- Opt-in suites exit 0: `GRPCStoreDispatchTests` (15 tests), `StoreStagingRecoveryTests` (11 tests).

## Known limits

- The specific production daemon message is still unknown (masked at the time); the unmask guarantees it surfaces on next occurrence.
- The staging repro exercises the staging commit, not the subsequent persisted append or the full UI.
