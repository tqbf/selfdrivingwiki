---
timestamp: 2026-12-23T21:20:00Z
title: Recover queued ingestion after publication
branch: feature/ingestion-crash-recovery
status: complete
---
# Recover queued ingestion after publication

## Progress

Wiki schema v60 links the queue item to the workspace and staged source versions. After a merge, the queue can finish without an agent. An open workspace can restart. A conflict keeps its workspace. An abandoned attempt needs an explicit retry. See [restart recovery](../plans/daemon-ingestion-workspaces.md#restart-recovery) for upgrade and reporting limits.

## Verification

`make build`, `make test`, and the focused SwiftPM tests with `WIKIFS_APP_TESTS=1` passed. The restart tests reopen both databases and start the queue engine without an available agent. They simulate persisted states, not a live process kill. The CLI harness checks replacement of interrupted work. Store tests cover migration, retry, and stale cleanup.
