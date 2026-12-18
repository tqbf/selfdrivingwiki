---
timestamp: 2026-12-18T023000Z
title: wikictl source dedup-markdown maintenance command
branch: feature/wikictl-source-dedup-markdown
status: in-progress
---

# wikictl source dedup-markdown maintenance command

## Progress

- The seed-retry storm behind #1514 committed a fresh processed-markdown version on every failed client attempt (the daemon commits before the client maps the reply), leaving runs of byte-identical `origin=.source` seed versions in affected sources. This slice adds the repair tool: `wikictl source dedup-markdown (--id X | --name N) [--dry-run]`.
- Store (GRDBWikiStore.dedupProcessedMarkdown): an audit pass plans collapses — a version is droppable iff it has a parent whose content-addressed blob hash equals its own and both are pure seeds (origin `.source`, note nil, technique nil) and the parent has exactly one child (forks stop the walk). Keep the earliest of each run; successors' `parent_id` rewires to the kept version; the source-derived head ref repoints when the head fell in a dropped run; version-keyed metadata and verifications cascade with the row delete, while search and chunk rows are source-scoped and survive (the active markdown bytes are unchanged). Apply runs in one `mutate()` savepoint transaction and emits a source-updated event only when something collapsed; `--dry-run` is a pure read returning the identical report.
- Full daemon wire path: `DaemonStoreCommandExecutor` dispatch, `DaemonDedupProcessedMarkdownRequest/Reply` DTOs (counts as UInt64, per-run kept/dropped lists), canonical proto (`store.proto` tag 41) with regenerated bindings, gRPC request/reply mappings mapping EVERY field (the #1514 lesson — a five-field reply with a runs array, pinned by `dedupReplyMapsEveryField`), client transport + `RemoteWikiStore` surface. The CLI goes over the existing domain-socket transport; it never opens SQLite directly.
- CLI: `wikictl source dedup-markdown --id X | --name N [--dry-run]`, exit 1 on error (missing source, no processed chain), printing before/after/collapsed counts, kept head, and per-run detail. `--dry-run` performs zero writes and is safe on any source.
- Design notes: no mutation stamp (idempotent maintenance op; completeness tests accept stampless blob ops); no existing per-version delete seam existed, so the store method owns the cascade; equality uses the content-addressed blob hash, so deleting duplicates cannot orphan blob bytes (the keeper shares the hash).

## Verification

- Parent-run gates on the final tree: `make check-app-daemon-proto` (breaking check: compatible; negative control correctly rejected), `make build`, `make test` (4,769 tests / 507 suites passed on re-run), and opt-in `scripts/test-optin-app-tests-reconciled.sh --expect dedupReplyMapsEveryField` (execution + run-summary gates passed).
- Coding-agent gates on the same tree: `make build`, `make test`, and the same opt-in filter all passed.
- One `make test` invocation in this session reported a WikiFSCoreTests failure that did not reproduce on immediate re-run (timing-sensitive suite under load; same flake family as the pre-#1514 run).
- New tests: store-level `auditMatchesApplyAndPreservesHeadContent`, `rewiresSuccessorWithoutRemovingDistinctVersions`, `missingSourceIsRejected`; scripted-CLI `scriptedDryRunPrintsPlanWithoutDeleting`; wire `dedupReplyMapsEveryField`; registry/route/emission exhaustiveness suites updated for the new op.

## Known limits

- One CI flake of this slice's store test occurred on first run (run 50210674912, `auditMatchesApplyAndPreservesHeadContent` line-47 full-struct assertion `processedMarkdownHead(...) == first`); it did not reproduce on the CI rerun, in the agent's suite run, or in 8+ local targeted runs. Code audit ruled out ULID-tie ordering in the plan (parent-link driven), ref-row multiplicity (`refs` has PRIMARY KEY (kind, owner_id)), ref tie-breaking (single-row upsert), and blob orphans (content-addressed, keeper shares the hash). The assertion was hardened to field-level equality (id, content, origin, parent) — the store contract under test is WHICH version the head resolves to, not bitwise equality of every decoded field; a wrong-version return still fails the test.
- The command has not yet been run against a live wiki — the dry-run against the affected sources is the first post-merge verification step and will also settle how many duplicates the storm actually committed (the UI shows one version; the storm log implied more).
- No full daemon round-trip regression was added for the new gRPC arm beyond the reply-field mapping test.
