# Workspace isolation for queued daemon ingestion

The daemon creates a workspace for each attempt after it stages the sources. The launcher passes the same workspace to the agent phases. The daemon limits scoped writes to page and index changes in that workspace. Only the host can publish the changes.

The daemon validates the agent result and checks cancellation before merge. Validation errors and cancellation before merge abandon the workspace. A merge conflict rolls back the entire page set and keeps the workspace for resolution. A clean merge can change zero pages. The daemon checks workspace status before it marks sources ingested.

The store resolves links after all page targets exist and before the merge commits. Cancellation cannot undo a committed merge.

## Restart recovery

Schema v60 links each queue item to its workspace when the daemon creates it. The wiki stores the attempt number and the IDs, versions, and names of staged sources. The workspace status commits with the page and index changes. The queue database can lag behind that commit.

On restart, the queue requeues running items without changing the attempt number. The daemon checks the link before it requests a launcher.

- **Merged:** Finish source stamps and rebuild the report without an agent. Stamp only matching source versions. The citation snapshot reflects recovery time. Recovery does not reconstruct agent usage.
- **Open:** Replace the workspace and discard the partial changes in one transaction before the next launch. Generic stale cleanup skips linked workspaces.
- **Conflicted:** Keep the workspace and report the conflict. Do not start another agent.
- **Abandoned:** Fail the same attempt. An explicit Retry increments the attempt number and permits a new workspace.
- **Missing workspace with a link, invalid status, or merging:** Stop rather than assume that publication failed.

Worker cancellation before merge removes the open workspace link when it abandons the workspace. Halt can then resume the same attempt. User cancellation leaves the queue item terminal.

Older runs have no link. The migration cannot prove publication from a workspace name. The guarantee applies to runs that create a link under v60.

## Resolve a conflict

Use the workspace ID from the failed ingestion. Select the same wiki for each command.

```sh
wikictl --wiki "$wiki" workspace conflicts --id "$workspace" --full
wikictl --wiki "$wiki" workspace resolve --id "$workspace" --page "$page" --revision "$page_revision" --body-file page.md
wikictl --wiki "$wiki" workspace resolve --id "$workspace" --index --revision "$index_revision" --body-file index.md
wikictl --wiki "$wiki" workspace retry --id "$workspace"
```

Review the base, current main, and proposed text for each listed conflict. Write the complete resolved body to a file. Use the revision from that target’s review. Run only the resolution commands for targets that have conflicts. If the revision is stale, inspect the conflict again before you edit the file.

Resolution changes the workspace only. Retry publishes the entire workspace or keeps it for more review. After publication, the daemon requeues the failed ingestion for bookkeeping without a new agent run. If the queue is unavailable after publication, repeat `workspace retry` to resume bookkeeping. The command does not revive cancelled jobs.

Use `DaemonIngestionPublicationTests` for publication outcomes. Use `IngestIsolationTests` for CLI routing. Test live provider environment propagation separately. A scripted result does not prove that a model followed the prompts.
