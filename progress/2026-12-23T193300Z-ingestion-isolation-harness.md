---
timestamp: 2026-12-23T19:33:00Z
title: Test ingestion isolation through wikictl
branch: feature/ingestion-isolation-harness
status: complete
---
# Test ingestion isolation through wikictl

## Progress

The test starts at `DaemonQueueIngestionProvider.runIngestion`. A scripted backend uses the launcher’s planner, executor, and finalizer sessions. It runs the real `wikictl` against an in-process daemon through the scoped socket. The test uses a temporary wiki.

After each CLI write, main still has no new pages, the original index, and no source stamp. Success publishes five pages and the index, then stamps the source. A failed turn after two writes and worker cancellation after the index write both leave main unchanged.

This does not test queue scheduling, a live ACP adapter, or restart recovery.

## Verification

- `make build` and `make test` passed. The default suite excludes app tests.
- `WIKIFS_APP_TESTS=1 swift test --filter DaemonIngestionIsolationTests` passed all three cases.
- The publication and fake backend tests passed. SwiftLint passed on the three changed Swift files.
- A separate sandbox test could not create `group.test.selfdrivingwiki` under Group Containers. macOS denied access before the test could run its assertions.
