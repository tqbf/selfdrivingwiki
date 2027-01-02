---
timestamp: 2027-01-02T170500Z
title: Await the async store in stale app-tier tests
branch: bugfix/blob-scheme-handler-async-tests
status: complete
---

# Await the async store in stale app-tier tests

## Progress

PR #1484 flipped the store protocol to async. The repair pass covered the
default `make test` graph, but the local opt-in tier (`WIKIFS_APP_TESTS=1`)
kept tests that assert synchronously. CI does not run this tier, so nine
tests failed stably on this machine with no other signal.

Two clusters, one cause:

- `BlobSchemeHandlerTests` drives a mock scheme task and asserted on it
  right after `handler.serve(task)`. Since #1484, `serve` starts a task and
  returns before the async store read reaches `didFinish`. Every test saw
  an unfinished task. The mock task now exposes a completion continuation,
  and every test awaits it after `serve`, raced against a 10-second
  timeout in a throwing task group. The tests also await
  `bootstrapFromStore()` first, so source HEAD reads use an initialized
  cache.
- `ChatContinueD3Tests.continueBumpsUpdatedAtToTopOfRecent` and
  `AgentToolsD4Tests.chatsList_isMostRecentlyUpdatedFirst` read
  `model.chats` right after `reloadChats()`. That method only enqueues a
  coalesced refresh and returns, so the tests read the stale cache. The
  model gains `reloadChatsAndWait()`: it enqueues the same coalesced reload
  and awaits the existing drain task. No new state, no polling. Both tests
  call it before they assert.

The blob scheme handler itself is correct. The chats ordering is correct.
Only the test timing was stale.

## Verification

- `make build` passed.
- `WIKIFS_APP_TESTS=1 swift test --filter BlobSchemeHandlerTests` passed
  (7 tests).
- `WIKIFS_APP_TESTS=1 swift test --filter ChatContinueD3Tests` passed
  (26 tests).
- `WIKIFS_APP_TESTS=1 swift test --filter AgentToolsD4Tests` passed
  (8 tests).
- `make test` passed.
