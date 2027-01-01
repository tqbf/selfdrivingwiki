---
timestamp: 2027-01-01T221500Z
title: Chat transcript item wire mapping
branch: feature/chat-transcript-item-wire-mapping
status: complete
---

# Chat transcript item wire mapping

## Progress

The app showed an empty transcript for every chat that had messages. The
durable data was correct. `wikictl chat get` printed the same transcripts
without an error.

The app reads transcripts from the wikid daemon over gRPC. PR #1490 wired the
`readChatTranscriptPage` store call through the daemon, but two mapping
layers stayed as loud stubs. The daemon reply mapper threw
"transcript item mapping is not implemented" for each page that had items
(`GRPCStoreMapping+ListMappers.swift`). The client bridge threw
"List transcript item mapping is deferred" for the same condition
(`GRPCStoreTransport+List.swift`). Only empty pages passed. The live app log
showed the error for each chat the operator opened.

This branch replaces both stubs with complete mappings. The four item kinds
(`message`, `toolCall`, `systemNotice`, `turnFailure`) map across the wire
with every field and every enum value. The persisted-item wrapper carries the
cursor, the projected event JSON, the projected plain text, the creation
date, and the summary. The checkpoint, the next cursor, and the pagination
token round-trip as before. The client bridge rejects a missing oneof case, an
unknown enum value, and a missing required field, so the mapping stays loud
and never lossy. The proto schema did not change. The JSON-socket path did
not change.

Two parity tests drive the mapping end to end
(`GRPCStoreDispatchTests.swift`):
`transcriptPageMapsAllItemKindsAndWrapperFields` and
`clientBridgeMapsAllTranscriptEnumsAndOptionalFields`.

## Verification

- `make build` passed.
- `swift test --filter transcriptPageMapsAllItemKindsAndWrapperFields`
  passed.
- `swift test --filter clientBridgeMapsAllTranscriptEnumsAndOptionalFields`
  passed.
- `swift test --filter GRPCChatStoreTests` passed (5 tests).
- `make test` passed.
- `WIKIFS_APP_TESTS=1 make test` failed two times. A
  `swiftpm-testing-helper` crash stopped one test run before it wrote a run
  summary, so the run-summary gate saw 12 runs and 11 summaries. Crash
  reports with the same `EXC_BREAKPOINT` signature exist from 2026-12-29 and
  2026-12-31, before this branch started. The failure is a machine flake, not
  a result of this change. No mapping test failed.
