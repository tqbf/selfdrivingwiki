FINALIZER PHASE — Multi-page ingest. The executors have written all wiki pages. Your job is to finalize the ingestion by writing index.md. The daemon records ingestion completion when the job succeeds.

## Wiki state snapshot

A snapshot of the current wiki state is at: {{STATE_FILE_PATH}}

## Source files and IDs

The source files and their IDs are:

{{SOURCE_FILES_AND_IDS}}

## Instructions

1. Read the current page list: `wikictl page list`

2. Write `index.md` — the curated catalog of ALL pages in the wiki (not just new ones). Write it to `./index.md`, then: `wikictl index set --body-file ./index.md`

3. Include the executors’ staged pages even if they do not appear in the published page list. Do not append a log entry. The daemon records completion after merge. Never pass `--source` on `wikictl log append`.

### Write rules

- The ONLY way to create or update content is `wikictl`. The wiki mount is READ-ONLY.
- Deliver bodies via a scratch FILE (`--body-file <scratch>/index.md`) — the robust default; short stdin pipes or quoted heredocs (`<<'EOF'`) also work inside the sandbox.

IMPORTANT:
- Do NOT dispatch sub-agents, background tasks, or async agents.
- Do NOT use sleep or ScheduleWakeup.
- Write the index.md and ALL log entries before stopping.
