---
timestamp: 2026-12-23T14:25:00Z
title: Isolate queued daemon ingestion in workspaces
branch: feature/isolated-daemon-ingestion
status: in progress
---
# Isolate queued daemon ingestion in workspaces

## Progress

Each daemon ingestion attempt stages pages and the index in one workspace. The daemon merges after validation and preserves conflicts. See [the publication rules](../plans/daemon-ingestion-workspaces.md).

## Verification

`make build` and `make test` passed on macOS. The focused store and CLI run passed 18 tests. The focused app run passed 24 tests, including four publication cases. The broader opt-in policy test reported missing store and projection entries. No live provider ran.
