# Workspace isolation for queued daemon ingestion

The daemon creates a workspace for each attempt after it stages the sources. The launcher passes the same workspace to the agent phases. The daemon limits scoped writes to page and index changes in that workspace. Only the host can publish the changes.

The daemon validates the agent result and checks cancellation before merge. Validation errors and cancellation before merge abandon the workspace. A merge conflict rolls back the entire page set and keeps the workspace for resolution. A clean merge can change zero pages. The daemon checks workspace status before it marks sources ingested.

The store resolves links after all page targets exist and before the merge commits. The source stamps and queue completion remain separate from the merge. A crash between these operations can leave the queue behind the wiki. Cancellation cannot undo an already committed merge. An interrupted process can leave an open workspace for stale workspace cleanup.

Use `DaemonIngestionPublicationTests` for publication outcomes. Use `IngestIsolationTests` for CLI routing. Test live provider environment propagation separately. A scripted result does not prove that a model followed the prompts.
