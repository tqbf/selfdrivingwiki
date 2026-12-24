---
timestamp: 2026-12-24T03:16:00Z
title: Resolve ingestion conflicts through wikictl
branch: feature/ingestion-conflict-resolution
status: complete
---
# Resolve ingestion conflicts through wikictl

## Progress

Schema v61 records index conflicts. `workspace conflicts --full` shows the base, current main, and proposed bodies. A revision check prevents stale resolutions. Retry publishes the workspace together and resumes the failed job without another agent run. See the [CLI workflow](../plans/daemon-ingestion-workspaces.md#resolve-a-conflict).

## Verification

`make build`, `make test`, and the focused workspace and ingestion suites passed. Tests cover stale review, mixed conflicts, reopening the wiki, and queue completion without an agent. The store baseline now includes the page update after merge. The command and queue tests exercise separate layers, not one live daemon session.
