---
timestamp: 2026-12-16T214500Z
title: Error-as-data rule and logged-nil coercion sweep
branch: chore/error-as-data-sweep
status: in-progress
---

# Error-as-data rule and logged-nil coercion sweep

## Progress

- New modeling rule in AGENTS.md: coercing a failed operation's logged-nil into a default value is error-as-data, not error-ignoring — `DebugLog.trying(…) ?? []` satisfies the letter of the no-bare-`try?` rule while misinterpreting the failure as data. Defaults are acceptable only for genuine "nothing to do" sites, with a comment stating why.
- Swept every `DebugLog.trying(…) ??` coercion in `Sources/`. Fixed six decision-driving sites:
  - `GRPCSearchServices.admit`: typed bootstrap failures are rethrown unchanged instead of collapsing into `.unavailable, retryable: true`.
  - `GRDBWikiStore.reindexSource`: a failed head-body read skips the embedding/search update instead of indexing an empty body (missing head still yields empty).
  - `WikiStoreModel` import walk: a thrown directory-metadata read skips the file instead of ingesting it as a non-directory.
  - `WikiStoreModel` reconciliation: a failed metadata or reconciliation read no longer marks the migration complete; absent metadata still triggers reconciliation.
  - `WikiStoreModel` refreshes (`listChats`, `listPages`, `listBookmarkNodes`): failures keep prior state; only successful reads replace it.
  - `DaemonQueueExtractionProvider` / `DaemonQueueIngestionProvider`: failed optional-fetch-input and list reads now log-and-skip or propagate from the throwing routes.
- Cosmetic sites gained the required failure-safety comments.
- The remaining untriaged and deferred sites are recorded in the PR description as follow-ups, including the transcript-checkpoint failure that currently resets the cursor, and `Projection` failed reads cached as empty.

## Verification

- `make build`, `make test`, `make lint`, and `git diff --check` exited 0 on the final tree, re-run by the parent.
- The sweep agent captured explicit exit codes (build/test/lint/diff/core/app) plus targeted suites: `WikiStoreModel(RenameSource|MarkdownImport|DropRouting)Tests` + EmbeddingMetaCutover (23 tests), and `GRPCSearchStoreTests|QueueExtractionProviderTests|DaemonQueueIngestionValidatorTests|QueueIngestionWorkerTests` (33 tests) via the reconciled opt-in runner.

## Known limits

- The inventory is not fully classified: sites in `Projection`, `WikiDaemon`, `QueueEventEnvelope`, `AgentLauncher`, `LiveEvaluationRunner`, `MarkdownFolderReader`, `BlobSchemeHandler`, and several `WikiStoreModel` regions remain documented as follow-ups with per-site notes in the PR.
- Deferred with rationale: transcript-checkpoint failure currently resets the cursor (needs consumer-behavior analysis); `Projection` failed reads cached as empty (needs a cache guard plus a caller decision); late interruption fan-out stamping; the app-side getPage inline-body path behind the lazy wrapper.
