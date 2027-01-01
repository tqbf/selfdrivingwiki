# Application protocol v1 (`wiki.api.v1`) — contract

The interface between Self Driving Wiki clients and the application server.
A Mac app, phone, browser, or CLI submits a document and reads the result
through this contract. The schemas live in
`Protocol/wiki-api/proto/wiki/api/v1/`; the generated Swift messages and
the `WikiApi` gRPC client are committed under
`Protocol/wiki-api/generated/swift/`. The gate is
`make check-wiki-api-proto`.

This document is the contract the first server implementation is built and
tested against. The schemas and this document describe the same interface;
`WikiAPIContractTests` pins the schema surface and the scenario list to the
committed descriptor.

## Scope

The contract covers the import pipeline and reading its results:

- Submitting content (inline, by upload, or from a stored source) for
  conversion or ingestion.
- Following a job through its lifecycle, including cancellation and retry.
- Resolving merge conflicts that ingestion proposals hit on main.
- Reading sources, pages, page versions, numbered index versions, and
  conflict texts.
- Listing wikis, pages, jobs, job changes, and conflicts.
- Watching job change events (optional, advertised by the `job_watch`
  feature).

## Non-goals

Not in v1:

- Server implementation behavior. This contract has no server yet; the
  conformance scenarios are its test plan, not test results.
- Any change to the private app↔daemon protocol (`wikid.appdaemon.v1`).
- Page editing, search, chat, and fetch-by-URL.
- Login. Identity is outside the protocol (see Identity and authorization).
- A hand-written JSON API. One schema, two wire forms: gRPC and gRPC-Web.
- Rust code generation. No Rust peer is in scope for this contract.
- Changes to the Obsidian vault. The vault draft "Self Driving Wiki -
  Application protocol v1" is superseded by this document.

## Conventions

These rules apply to every file in the package. The file headers in
`Protocol/wiki-api/proto/wiki/api/v1/` carry the same rules next to the
definitions.

1. The version is the last package segment. A wire-incompatible change
   mints `wiki.api.v2`. Additive, wire-compatible changes stay inside v1.
2. IDs are wrapper messages, never bare strings. `WikiId`, `JobId`,
   `SubmissionId`, `UploadId`, `SourceId`, `PageId`, `PageVersionId`,
   `SourceContentVersionId`, and `SourceMarkdownVersionId` each hold one
   opaque `value`. They are never interchangeable or substitutable.
3. Time is `google.protobuf.Timestamp`. Durations are
   `google.protobuf.Duration`.
4. A singular scalar the server may omit is `optional`. Absence is never a
   `""` or `0` sentinel.
5. Every enum value name is prefixed with its enum name in
   UPPER_SNAKE_CASE, for example `JOB_STATE_QUEUED`. Enum value names are
   unique across the package. Enum value 0 is `UNSPECIFIED`; senders never
   send 0 deliberately, and receivers treat an unrecognized numeric value
   as unknown rather than guessing. Values append only and are never
   renumbered.
6. Every unary operation has its own request and reply message. `WatchJobs`
   streams `JobEvent`.
7. Field numbers are assigned in the pull request and frozen when the
   operator approves it. Fields are numbered from 1 in declaration order.
   An intentionally empty message reserves 1 to 16.
8. A removed field reserves both the number and the name in the same edit.
   Never renumber a field, never change a field's type, never change a
   field's label between singular and repeated. Oneofs evolve by adding
   variants only, and boundary code dispatches over a oneof exhaustively.
9. Bounds. Display names, titles, slugs, and media types are at most 1024
   UTF-8 bytes. `safe_summary` is at most 4096 bytes. The server truncates
   a longer value before it stores or returns it, so one list row always
   fits in one message. Every encoded request and reply message is at most
   4 MiB.
10. No write is retried automatically, by the server or the client. Replays
    happen only through the explicit rules in Submissions, Uploads, and
    Conflict resolution.

## Identity and authorization

- Every request is authenticated at the transport boundary. No request
  message has a principal, login, or identity field, at any nesting depth.
  `GetCapabilities` echoes the resolved caller.
- Every request that names an upload, job, source, page, or content
  reference also names its `WikiId`. The server checks that the resource
  belongs to that wiki and that the caller may access the wiki. A resource
  that belongs to another wiki or caller is reported as not found
  (`REASON_*_NOT_FOUND`), which prevents resource probing.
- Access revocation holds: earlier references give no reads and no control.

## Transport

- Native clients use gRPC over HTTP/2.
- Browser and phone clients use gRPC-Web. The server serves both framings:
  `application/grpc-web+proto` (binary) for unary calls, and
  `application/grpc-web-text` (base64) for unary calls and server
  streaming. Streaming over gRPC-Web always uses the text framing. No
  client or bidirectional streaming is used anywhere in the contract.
- Every encoded request and reply message is at most 4 MiB.
- Errors on the wire. Every failure that the server generates for this
  contract is a non-OK status with exactly one detail. The detail is a
  serialized `google.rpc.Status` whose `code` equals `grpc-status` and
  whose `details` list holds one `google.protobuf.Any` with the type URL
  `type.googleapis.com/wiki.api.v1.ErrorDetail`. On gRPC, the
  `grpc-status-details-bin` trailer carries those bytes base64-encoded on
  the HTTP/2 wire, and the metadata API exposes them decoded. On gRPC-Web,
  trailers are a text block in the last frame of the response body, or in
  the response headers for a trailers-only response (a call that fails
  before any message). In that block the `-bin` value is base64 in both
  framings. With text framing, the client decodes the framed body first and
  the `-bin` value second. A proxy or transport failure carries no detail.
  A client registers `ErrorDetail` with its Any resolver.
- Trusted proxy. TLS ends at an authenticated proxy. The server listens on
  loopback and admits a connection only when the proxy authenticates itself
  to the server, by a shared credential or mutual TLS. The proxy strips
  every client-supplied identity header and sets its own. The server
  rejects a request that lacks the proxy's identity assertion. Header names
  are a deployment concern, not part of the contract.

## Errors

A rejected request is a gRPC status error whose details carry `ErrorDetail`.
Work that failed after acceptance is data in `Job`, never an RPC error.

```
ErrorDetail {
  uint32 version;
  Reason reason;
  string message;       // safe for display, never parsed
  bool retryable;
  optional string server_instance_id;
  oneof context {
    UploadOffsetContext upload_offset;              // committed_offset
    SubmissionConflictContext submission_conflict;  // existing_job_id
    NotPermittedContext not_permitted;              // state, permitted
  }
}
```

`retryable` is true only for `UNAVAILABLE` and `DEADLINE_EXCEEDED`. It is
not permission to replay a write. A failure without a decodable detail — a
proxy or transport failure — is handled by its status code alone, with the
reason treated as unknown. The client never retries a write automatically.

### Reason to status mapping

| Reason | gRPC status |
| --- | --- |
| `REASON_INVALID_REQUEST` | `INVALID_ARGUMENT` |
| `REASON_UNAUTHENTICATED` | `UNAUTHENTICATED` |
| `REASON_PERMISSION_DENIED` | `PERMISSION_DENIED` |
| `REASON_WIKI_NOT_FOUND`, `REASON_JOB_NOT_FOUND`, `REASON_UPLOAD_NOT_FOUND`, `REASON_SOURCE_NOT_FOUND`, `REASON_PAGE_NOT_FOUND`, `REASON_CONTENT_NOT_FOUND` | `NOT_FOUND` |
| `REASON_TOO_LARGE` | `RESOURCE_EXHAUSTED` |
| `REASON_SUBMISSION_CONFLICT`, `REASON_UPLOAD_OFFSET_MISMATCH`, `REASON_UPLOAD_NOT_FINISHED`, `REASON_UPLOAD_EXPIRED`, `REASON_UPLOAD_SIZE_MISMATCH`, `REASON_UPLOAD_DIGEST_MISMATCH`, `REASON_CONFLICT_CHANGED`, `REASON_ACTION_NOT_PERMITTED`, `REASON_CAPABILITY_MISMATCH` | `FAILED_PRECONDITION` |
| `REASON_RESYNC_REQUIRED` | `ABORTED` |
| `REASON_NOT_IMPLEMENTED` | `UNIMPLEMENTED` |
| `REASON_UNAVAILABLE` | `UNAVAILABLE` |
| `REASON_DEADLINE_EXCEEDED` | `DEADLINE_EXCEEDED` |
| any other server failure | `INTERNAL`, with `REASON_UNSPECIFIED` |

## Lists and reads

These rules apply to every list operation and to `ReadContent`.

- `page_size` 0 means the server default. A value above `max_page_size` is
  clamped to it.
- Every row fits in one message by itself (the string bounds under
  Conventions guarantee it). A page may still hold fewer rows than
  `page_size` when the next row would exceed the message bound. A short
  page is not the end. The end is an absent `next_page_cursor`. If the
  first row of a page cannot fit, the list fails with `REASON_TOO_LARGE`.
  A list never returns a page that makes no progress.
- List cursors are opaque strings, bound to caller, wiki, filter, and sort.
  A client passes one back unchanged. An invalid or expired cursor is
  `REASON_INVALID_REQUEST`. A list is a live keyset page: a row changed
  between pages may be skipped or repeated once. A client that needs a
  stable view reads the first page again.
- The one typed cursor is `JobEventCursor`, under Events.

`ReadContent` is the only way to read content. Its rules:

- `offset` may equal `total_size`, which returns empty data. A larger
  offset is `REASON_INVALID_REQUEST`.
- `limit` is 1 to `max_read_bytes`. 0 is `REASON_INVALID_REQUEST`; a larger
  value is `REASON_TOO_LARGE`.
- Content ends when `next_offset` equals `total_size`.

## Bounds and defaults

`GetCapabilitiesReply` advertises the server's actual values. The v1
defaults:

| Bound | Default |
| --- | --- |
| Message size (`max_message_bytes`) | 4 MiB |
| Inline input (`max_inline_bytes`) | 1 MiB |
| Upload size (`max_upload_bytes`) | 256 MiB |
| Upload chunk (`max_chunk_bytes`) | 1 MiB |
| Read chunk (`max_read_bytes`) | 1 MiB |
| Page size (`default_page_size`) | 50 |
| Page size maximum (`max_page_size`) | 200 |
| Incomplete upload expiry (`upload_idle_expiry`) | 900 s idle |
| Sealed upload expiry (`finished_upload_ttl`) | 600 s after sealing |

A finished upload expires 600 s after it is sealed, whether or not a job
has accepted it.

## Versioning

- v1 is this contract. Additive, wire-compatible changes stay inside
  `wiki.api.v1`; new capability is negotiated through `features`,
  `supported_intents`, and the bounds in the capabilities reply, not
  through a version bump.
- A wire-incompatible change mints a new package version. `contract_version`
  names the served package version; clients reject a `contract_version`
  they do not serve before any other call.
- Enum values and oneof arms append only. Field numbers are never reused.

## Operations

`service WikiApi` exposes exactly these 19 operations. Every unary
operation has its own request and reply message.

| Operation | Request → Reply |
| --- | --- |
| GetCapabilities | GetCapabilitiesRequest → GetCapabilitiesReply |
| ListWikis | ListWikisRequest → ListWikisReply |
| BeginUpload | BeginUploadRequest → BeginUploadReply |
| WriteUpload | WriteUploadRequest → WriteUploadReply |
| FinishUpload | FinishUploadRequest → FinishUploadReply |
| SubmitJob | SubmitJobRequest → SubmitJobReply |
| FindSubmission | FindSubmissionRequest → FindSubmissionReply |
| ListJobs | ListJobsRequest → ListJobsReply |
| GetJob | GetJobRequest → GetJobReply |
| CancelJob | CancelJobRequest → CancelJobReply |
| RetryJob | RetryJobRequest → RetryJobReply |
| ListJobChanges | ListJobChangesRequest → ListJobChangesReply |
| ListJobConflicts | ListJobConflictsRequest → ListJobConflictsReply |
| ResolveJobConflict | ResolveJobConflictRequest → ResolveJobConflictReply |
| WatchJobs | WatchJobsRequest → stream JobEvent |
| GetSource | GetSourceRequest → GetSourceReply |
| GetPage | GetPageRequest → GetPageReply |
| ListPages | ListPagesRequest → ListPagesReply |
| ReadContent | ReadContentRequest → ReadContentReply |

### GetCapabilities(GetCapabilitiesRequest) → GetCapabilitiesReply

The first call for every client, before any other call. The reply carries:

- `contract_version` — the served package version. A client that does not
  serve this version stops here.
- `principal` — the caller as the transport boundary resolved it (`login`,
  optional `display_name`).
- `supported_intents` — the intents `SubmitJob` accepts.
- The bounds under Bounds and defaults: `max_message_bytes`,
  `max_inline_bytes`, `max_upload_bytes`, `max_chunk_bytes`,
  `max_read_bytes`, `default_page_size`, `max_page_size`,
  `upload_idle_expiry`, `finished_upload_ttl`.
- `features` — optional features the server serves, as stable dotted names.
  v1 defines exactly one: `job_watch`.
- `served_at` — when this reply was produced.

### ListWikis(ListWikisRequest) → ListWikisReply

Every wiki the caller may access. Paged. Order: most recently used first,
as the registry records it. A wiki moves to the front when a caller selects
it. Wikis that no caller has selected keep their registration order. Each
`Wiki` row carries `wiki_id`, `display_name`, `created_at` (when the wiki was
created), `last_used_at` (when the caller last selected it), and
`home_page_id` (the page the wiki's home navigation points at, when one is
set).

### BeginUpload(BeginUploadRequest) → BeginUploadReply

See Uploads.

### WriteUpload(WriteUploadRequest) → WriteUploadReply

See Uploads.

### FinishUpload(FinishUploadRequest) → FinishUploadReply

See Uploads.

### SubmitJob(SubmitJobRequest) → SubmitJobReply

See Submissions and The job lifecycle.

### FindSubmission(FindSubmissionRequest) → FindSubmissionReply

Read-only lookup of a submission's job. It never starts work. The reply's
`job` is absent when this caller has no submission under that ID on this
wiki. A missing record does not rule out an in-flight request.

### ListJobs(ListJobsRequest) → ListJobsReply

Paged job listing. `states` empty means every state. Order: acceptance time
newest first, then `JobId` bytes descending. When the server advertises
`job_watch`, every page carries the same `snapshot_cursor` (see Events).

### GetJob(GetJobRequest) → GetJobReply

One job's current record.

### CancelJob(CancelJobRequest) → CancelJobReply

Always safe to call; see Cancellation.

### RetryJob(RetryJobRequest) → RetryJobReply

Retry a failed job; see Retry.

### ListJobChanges(ListJobChangesRequest) → ListJobChangesReply

What a job's publication actually committed; see Publication.

### ListJobConflicts(ListJobConflictsRequest) → ListJobConflictsReply

One job's unresolved conflicts; see Conflict resolution.

### ResolveJobConflict(ResolveJobConflictRequest) → ResolveJobConflictReply

One decision on one conflict; see Conflict resolution.

### WatchJobs(WatchJobsRequest) → stream JobEvent

Server-streaming change hints. Optional in v1: a server without the
`job_watch` feature fails this call with `REASON_NOT_IMPLEMENTED`. See
Events.

### GetSource(GetSourceRequest) → GetSourceReply

One source: display name, media type, byte size, current content version,
current Markdown version when conversion succeeded, `created_at`.

### GetPage(GetPageRequest) → GetPageReply

One page at one version. `version` absent means the current head. The reply
carries `page_id`, `title`, `slug`, the resolved `version_id` and
`version_number`, `created_at`, `updated_at`, `created_by` and
`last_edited_by` (when the store tracks them), and a `content` reference
naming the same version. Read the body through ReadContent with that
reference: the reference pins the version, so the bytes match the metadata
the reply describes.

### ListPages(ListPagesRequest) → ListPagesReply

Paged page listing. `sort_by` orders the rows: `PAGE_SORT_BY_LAST_UPDATED`
(the default when absent), `PAGE_SORT_BY_TITLE_AZ`, or
`PAGE_SORT_BY_NEWEST_FIRST` (creation, newest first). A cursor binds to the
sort it was issued under. Each `PageSummary` row carries `page_id`,
`title`, `slug`, `updated_at`, and `created_at`.

### ReadContent(ReadContentRequest) → ReadContentReply

Reads any `ContentRef` arm: a source's original content, a source's
converted Markdown, a page version, a numbered wiki index version, or one
text of a merge conflict. Rules under Lists and reads.

## Uploads

An upload is a temporary staging area for one input, owned by one caller
and one wiki. Every request carries `WikiId`. Uploads exist because browser
and phone transports cannot stream client-to-server bytes: the client
writes fixed chunks until the digest verifies.

Lifecycle: `BeginUpload` → `WriteUpload` (repeated) → `FinishUpload`
(seals). Finishing does not bind the upload to a job. A job that accepts an
upload takes durable ownership of the input bytes, so the upload's later
expiry never affects that job. A sealed upload stays usable by other
submission IDs until its `expires_at`, or until a conflict resolution
consumes it. A job input never consumes an upload. Only a conflict-body
upload is consumed by its use.

### BeginUpload

The request carries a client-generated `upload_request_id`, the display
name, media type, and exact `total_bytes`.

- A repeat with the same `upload_request_id` and the same metadata returns
  the same unexpired upload. Different metadata is
  `REASON_INVALID_REQUEST`. After the upload expires or is discarded, the
  same `upload_request_id` creates a new upload.
- `total_bytes` above `max_upload_bytes` is `REASON_TOO_LARGE`.
- The reply carries `upload_id`, `expires_at`, and `max_chunk_bytes`.

### WriteUpload

The request carries the upload, an `offset`, and `data`.

- Empty `data` is a status read. `offset` is ignored and the reply reports
  `committed_offset`.
- `offset == committed_offset` appends.
- `offset < committed_offset`: the write is a replay when its whole byte
  range lies inside the committed prefix and its bytes equal the stored
  bytes. A replay succeeds and reports the current `committed_offset`. Any
  other case is `REASON_UPLOAD_OFFSET_MISMATCH`.
- `offset > committed_offset` is `REASON_UPLOAD_OFFSET_MISMATCH`. The
  detail carries `committed_offset` in `upload_offset`.
- A write that would pass `total_bytes` is `REASON_UPLOAD_SIZE_MISMATCH`.
  A chunk above `max_chunk_bytes` is `REASON_TOO_LARGE`.
- The reply reports the new `committed_offset`, `total_bytes`, and
  `expires_at`.

### FinishUpload

The request carries the upload and the SHA-256 of the whole content.

- The server requires `committed_offset == total_bytes`
  (`REASON_UPLOAD_SIZE_MISMATCH`), then verifies the digest. A mismatch is
  `REASON_UPLOAD_DIGEST_MISMATCH`, and the server discards the upload.
- A success seals the upload. A repeat with the same digest returns the
  same reply.
- After sealing, a non-empty write is `REASON_INVALID_REQUEST`.

An upload that has expired is `REASON_UPLOAD_EXPIRED`. An upload of another
caller or wiki is `REASON_UPLOAD_NOT_FOUND`.

## Submissions

`SubmitJob` is one operation for all intents. The request carries `WikiId`,
`SubmissionId`, one input arm, and one intent arm.

- Input arms: `inline` (content in the request, up to `max_inline_bytes`),
  `upload` (a sealed upload plus its digest), or `source` (a stored source
  content version, re-read instead of re-uploaded).
- Intent arms: `convert` or `ingest`, both empty in v1. The server selects
  packages, providers, and the next step from its registrations; the
  request names none of them.

Additive (D8, before the first remote release): the request may carry
`import_options`, the queue execution options the local Mac app sets on an
import submission. Absent `import_options` means the server defaults, and
a remote client omits the field. The server folds the options it serves
into the accepted job's recorded work and rejects an option it does not
serve — an unknown stage-routing key, an option that names another intent's
stage, or `extra_sources` with a non-`source` input arm is
`REASON_INVALID_REQUEST`, never a silently dropped field.

- `extra_sources` names additional stored sources one ingestion processes,
  after the source the `source` input arm names.
- `lint` is a lint selection: present with an empty `page_ids` list means
  whole-wiki lint, present with page ids means page-level lint. A lint
  selection requires the `ingest` intent and no input arm — a lint job
  processes pages, not sources. The recorded command of a lint submission
  is the lint selection itself.
- `stage_routing` carries stage-specific provider routing overrides; the
  server serves `backend` and `htmlBackend`.
- `transcription_intent` (CAPTIONS is the default; ON_DEVICE_SPEECH is
  explicit user action only) and `workload_intent` (IMPORT_CONVERSION,
  REFRESH_SOURCE) require the `convert` intent when not UNSPECIFIED.
- `recorded_names` are enqueue-time display names keyed by target id raw
  value. They are recorded facts, not input identity.

### Acceptance rules

- Upload complete is not job accepted. A client promises nothing until it
  holds a `Job`.
- A submission is keyed by caller, wiki, and `SubmissionId`. The same key
  with the same recorded command returns the same job.
- The recorded command is the command kind (`SubmitJob` or `RetryJob`), the
  intent, the input identity, the options, and, for a retry, the parent
  job.
- The input identity of `inline` and `upload` is the SHA-256 of the content
  bytes, computed or verified by the server. The same bytes sent inline and
  by upload have the same identity. Display names and media types are not
  part of it; the first accepted name is kept.
- The input identity of `source` is the source ID and content version.
- At first acceptance, the server checks that an uploaded input's verified
  digest equals `sha256` (`REASON_UPLOAD_DIGEST_MISMATCH`). Without a
  recorded receipt, an upload that has expired or does not exist is
  `REASON_UPLOAD_EXPIRED` or `REASON_UPLOAD_NOT_FOUND`, whatever digest the
  request carries.
- The same key with a different recorded command fails with
  `REASON_SUBMISSION_CONFLICT` and names the existing job.
- The server compares a replayed command with the recorded submission
  before it checks whether an upload still exists. An expired upload
  therefore does not block a replay.
- After a lost reply, the client repeats the identical command under the
  same ID, or calls `FindSubmission`. It never generates a new ID on its
  own. A missing record does not rule out an in-flight request.
- The server secures the input, then records the job, the submission, and
  the pending work as one recoverable decision, then acknowledges.
- Receipts are kept for the wiki lifetime in v1.

## The job lifecycle

`Job` is one accepted submission's durable record. A client never infers
success from a missing field or an unknown enum value: read `state` and
`permitted_actions`. `revision` increases on every change.

### States

| State | Meaning |
| --- | --- |
| `JOB_STATE_QUEUED` | Accepted; not yet running. |
| `JOB_STATE_RUNNING` | An attempt is under way. |
| `JOB_STATE_CANCELLING` | A cancellation was recorded against a running job; no publication is attempted from here. |
| `JOB_STATE_AWAITING_INPUT` | A merge conflict blocks publication; the server continues after a decision. |
| `JOB_STATE_NEEDS_REVIEW` | The server cannot prove what an interrupted step did. |
| `JOB_STATE_SUCCEEDED` | Terminal; published (a clean publication may change zero pages). |
| `JOB_STATE_FAILED` | Terminal; a stage failed with a reason. |
| `JOB_STATE_CANCELLED` | Terminal; nothing published for this job. |

A merge conflict is not a failure. The job enters
`JOB_STATE_AWAITING_INPUT`, and the server continues after a decision.
`JOB_STATE_NEEDS_REVIEW` stays separate, for an outcome the server cannot
prove.

### Transitions

`SUCCEEDED`, `FAILED`, and `CANCELLED` are terminal. Entering one sets
`finished_at`.

| From | To |
| --- | --- |
| `QUEUED` | `RUNNING`, `CANCELLED` |
| `RUNNING` | `SUCCEEDED`, `FAILED`, `AWAITING_INPUT`, `NEEDS_REVIEW`, `CANCELLING` |
| `CANCELLING` | `CANCELLED`, `SUCCEEDED`, `NEEDS_REVIEW` |
| `AWAITING_INPUT` | `QUEUED`, `CANCELLED` |
| `NEEDS_REVIEW` | `CANCELLED` |

### Permitted actions

`permitted_actions` lists the actions that can still change the job.

| State | Permitted actions |
| --- | --- |
| `QUEUED`, `RUNNING` | `CANCEL` |
| `CANCELLING` | none |
| `AWAITING_INPUT` | `RESOLVE_CONFLICT`, `CANCEL` |
| `NEEDS_REVIEW` | `CANCEL` |
| `FAILED` | `RETRY` only when the server permits it |
| `SUCCEEDED`, `CANCELLED` | none |

### Cancellation

`CancelJob` is always safe to call. It is idempotent and returns the job as
it is, so a cancel on a finished job returns that finished state and is not
an error.

- When the job ends `CANCELLED`, a running stage ends
  `STAGE_STATE_CANCELLED` and a pending stage ends `STAGE_STATE_SKIPPED`.
  When publication wins, the stages show the real outcome.
- A cancel from `NEEDS_REVIEW` ends `CANCELLED` and keeps
  `review_required` as a persistent warning. It makes no claim about what
  the uncertain step did.
- A cancel from `AWAITING_INPUT` discards the proposals.
- A job in `CANCELLING` does not attempt publication. Recording a
  cancellation writes the job state in the same write: `CANCELLED` for a
  `QUEUED` job, `CANCELLING` for a `RUNNING` one. A recorded cancellation
  is therefore never found on a job still marked `RUNNING`.

### Publication

One ingestion is a private proposal set. The server publishes only after
the whole request succeeds.

- Compatible concurrent edits merge. An unresolved conflict on any page or
  on the index blocks the whole publication, and the job enters
  `AWAITING_INPUT`.
- If cancellation wins before publication, no pages are published. If
  publication wins, the job is `SUCCEEDED`.
- A clean publication may change zero pages.
- The source and the converted Markdown commit separately from page
  publication and stay readable in every state.
- `ListJobChanges` reports what actually committed. A publication shows the
  whole page set or none. A target resolved with `KeepCurrent` commits no
  version and is absent. A publication writes at most one version per
  target. Pages come in `PageId` order, then the index.
- The index target's `JobChange.index_content` is a numbered
  `WikiIndexVersion` reference naming the version that publication
  committed, so a later publication cannot change the text a client reads.
  A committed index version stays readable while the job that produced it
  is retained. v1 has no reference to the current index: an offset read of
  a mutable text could mix two versions, so a client always reads a
  numbered version.

### Retry

`RetryJob` creates a new job whose `retry_of.original_job_id` is the failed
job.

- It reuses proven outputs and never repeats an uncertain write.
- A job permits `RETRY` while it is `FAILED` and no retry of it exists.
  Creating the first retry ends the original's eligibility. The original
  then serves no permitted actions, and a fresh retry of it is
  `REASON_ACTION_NOT_PERMITTED` after the receipt check. To run the work
  again, retry the retry job.
- `retry_of.strategy_changed` tells whether the wiki strategy changed since
  the original.
- Idempotent by caller, wiki, and `SubmissionId`, with the same rules as
  `SubmitJob`. A replay that matches a recorded receipt returns that job
  before eligibility is checked. Any other state than `FAILED` with `RETRY`
  permitted is `REASON_ACTION_NOT_PERMITTED`.
- Recovery from `NEEDS_REVIEW` is cancel, then a new submission from the
  retained source version.

### Restart recovery

A settled state is never reopened: `SUCCEEDED`, `FAILED`, `CANCELLED`,
`AWAITING_INPUT`, and `NEEDS_REVIEW` survive a restart as they are. Each
publication attempt is one record. Recovery closes it with exactly one
durable write: the job's transition to `AWAITING_INPUT`, to
`NEEDS_REVIEW`, or to a terminal state, or the enqueue of a fresh
republish. Evidence of one attempt never applies to a later attempt.

Recovery reads the recorded state in this order and stops at the first row
that applies.

| Order | Recorded state at restart | Outcome |
| --- | --- | --- |
| 1 | A cancellation is recorded, and no publication attempt is unsettled | `CANCELLED`. No stage resumes and nothing is published. Committed source and Markdown stay readable. |
| 2 | A publication attempt is unsettled. A stage still marked `RUNNING` does not matter here | Publication proven committed: close the attempt and finish as `SUCCEEDED`. Ingestion is marked complete. Publication proven not committed: close the attempt. With a recorded cancellation the job is `CANCELLED` and nothing is published. Without one, enqueue a fresh attempt and the job is `QUEUED`. No proof: close the attempt and the job is `NEEDS_REVIEW`. |
| 3 | No cancellation, no unsettled attempt, and the job was `QUEUED` | Start again as a fresh attempt, including an enqueued republish. |
| 4 | No cancellation, no unsettled attempt, and a non-final stage is proven complete with its successor proven not to have started | Continue with the successor. A stale marker that still shows the predecessor `RUNNING` does not defeat proof that it completed. |
| 5 | No cancellation, no unsettled attempt, and the job is `RUNNING` with its final stage proven complete | Close the job as `SUCCEEDED`. The stage is not run again. |
| 6 | No cancellation, no unsettled attempt, and the current stage has started without proof that it completed, whether or not its predecessor is proven complete | Resume from a proven checkpoint. Without one, `NEEDS_REVIEW`. |
| 7 | Any other recorded state | `NEEDS_REVIEW`. |

Recovery adds one transition to the table above: a job whose publication
attempt is proven not committed, with no recorded cancellation, returns
from `RUNNING` to `QUEUED` in the same write that closes the attempt and
enqueues a fresh one.

## Conflict resolution

A merge conflict is not a failure. The job enters `AWAITING_INPUT`, and the
user decides per target (one page, or the wiki index).

### Reading a conflict

`ListJobConflicts` lists the job's unresolved conflicts, pages by `PageId`
ascending, then the index. Each `Conflict` carries:

- `target` and optional `title`.
- `revision` — the opaque token a resolution must echo. It covers
  everything the user reviewed plus a per-target conflict generation, so a
  conflict that recurs with identical text gets a new token.
- `base` (absent when there is no common ancestor), `current` (absent when
  the page does not exist on main), and `proposed` (always present), each a
  `ContentRef` whose `ConflictText` reference carries the same `revision`.
  A size is present exactly when its reference is; a size of 0 is an empty
  text.

The client reads each text with `ReadContent` on the `base`, `current`, and
`proposed` references. Every chunk carries the listed `revision`, so a read
cannot mix two versions of a conflict. A read that carries a stale
`revision` fails with `REASON_CONFLICT_CHANGED`.

### Resolving

`ResolveJobConflict` carries the job, the `target`, the reviewed
`revision`, and one resolution arm:

- `keep_current` — the user's text stays. The server drops the target from
  the proposal set, and nothing is published for this target. This holds
  also when `current` is absent because the page does not exist on main.
- `accept_proposed` — the agent's text replaces the current text.
- `merged_body` — supplied UTF-8 Markdown replaces the current text.
  Inline is limited to `max_inline_bytes`. An upload body must be finished
  (sealed), belong to the same caller and wiki, and its digest must match
  `sha256`.

Both conflict operations are allowed only in `AWAITING_INPUT`. Outside it
they are `REASON_ACTION_NOT_PERMITTED`, with one exception under Outcomes.

The drift refusal covers page targets and the index target. Before it
commits, the server rechecks main against the identity the conflict was
recorded with, and any change is `REASON_CONFLICT_CHANGED`.
`KeepCurrent` skips this check: dropping a proposal is safe however main
moved, and that is what lets `KeepCurrent` withdraw a target that was
deleted on main.

### Flow and guarantees

1. The client lists conflicts, then reads each text.
2. The client sends a resolution with the `revision` it reviewed.
3. The server recomputes the token. A mismatch fails with
   `REASON_CONFLICT_CHANGED` and changes nothing. The client lists again.
4. A resolution changes only the proposal set. Main changes at publication.
5. Resolving the last outstanding conflict requeues the job. The server
   republishes without a new agent run.
6. If the republish finds new conflicts, the job returns to
   `AWAITING_INPUT` with a fresh list. A target that merged cleanly keeps
   its resolution. A target that conflicts again is listed again with a new
   token, and its earlier resolution is superseded.
7. One serialized decision. Record lookup, the state and token checks, and
   the resolution commit are one operation, serialized against edits on
   main, cancellation, other resolutions, and upload consumption. Bytes may
   be staged outside it. The commit rechecks the token against current
   main. For a fresh resolution with an uploaded body, the commit also
   revalidates the upload: same caller and wiki, sealed, unexpired, digest
   matching, and not already consumed. It consumes the upload in the same
   commit. A commit stages the resolution and, when the last outstanding
   conflict is resolved, enqueues the republish. The record is durable and
   keyed by job, target, and the reviewed `revision`. It is kept for the
   life of the job, also after a newer token supersedes its effect.
8. Every target has a durable conflict generation. It starts at 1 and
   increases each time the target re-enters conflict after a republish. It
   survives reads and restarts, and the `revision` token covers it. A
   conflict that recurs with identical text therefore has a new token, and
   an old receipt never resolves the new instance. A resolution rebases
   the proposal's base onto main, so identical text does not recur through
   the resolve path, and the generation alone makes the token new when the
   texts are identical.

### Outcomes

The server authorizes the call, then looks for a record inside that
operation.

- A replay that matches a record returns the current `Job` and changes
  nothing, after the upload is gone and after the job has left
  `AWAITING_INPUT`.
- A replay with the same target and `revision` but a different choice or
  body is `REASON_INVALID_REQUEST`.
- When no record matches, the server checks the state first: a job that is
  not `AWAITING_INPUT` is `REASON_ACTION_NOT_PERMITTED`. It then checks the
  token: a mismatch, including one caused by an edit on main or by a
  competing resolution between the client's review and the commit, is
  `REASON_CONFLICT_CHANGED`.
- A losing request commits nothing and consumes no upload.
- A fresh resolution whose upload another resolution has consumed is
  `REASON_UPLOAD_NOT_FOUND`. One whose upload expired before the commit is
  `REASON_UPLOAD_EXPIRED`.

## Events

`WatchJobs` is a server stream of `JobEvent` hints. Optional in v1:
advertised by the `job_watch` feature. A server without it fails with
`REASON_NOT_IMPLEMENTED`. Polling works for every client.

- `JobEvent` carries a `JobEventCursor` (`epoch`, `sequence`), the
  `job_id`, and the job's `revision`. An event is a hint to call `GetJob`.
  It carries no state. A missed event never makes a job undiscoverable.
- An absent `resume_cursor` starts at the end of the log.
- `snapshot_cursor` on `ListJobsReply` is present only when the server
  advertises `job_watch`. Then it is present on every page of a `ListJobs`
  listing and identical on all pages of that listing. The server takes it
  immediately before it reads the first page, so no change can fall between
  the listing and the replay. The list cursor binds it.
- Gap-free watch. The client reads every page of an unfiltered `ListJobs`,
  keeps `snapshot_cursor` and each listed job's revision, then subscribes
  with that cursor. The server delivers every event after the cursor once,
  in order, then continues live. The client calls `GetJob` for every hint
  whose revision is above the listed one for that job, or whose job was not
  listed. The bootstrap converges on the current state of every job and
  retains every hint after the cursor. It does not restore a
  point-in-time baseline or every intermediate state. A filtered
  `ListJobs` is not a bootstrap; the client filters the unfiltered result
  itself.
- On overflow, an epoch change, or a `REASON_RESYNC_REQUIRED` during the
  bootstrap, the stream fails and the client repeats the sequence from the
  first page.
- A server without `job_watch` returns no `snapshot_cursor`. Polling finds
  every retained job in its current state; an intermediate state may go
  unseen between two polls.

## Conformance scenarios

These are the checks for the first server implementation. The
implementation ran them against the local daemon on 2026-12-29
(`progress/2026-12-29T121200Z-conformance-run.md`). The five scenarios
that waited for a gRPC-Web transport gained real-path tests on 2027-01-01
(`progress/2027-01-01T093500Z-grpc-web-conformance.md`). Each scenario has
a real-path test in `Tests/WikiFSAppTests/WikiApiConformance*Tests.swift`,
and the test title carries the scenario's unit tag (`U16`, `U51`). All 55
scenarios have a passing real-path test. Scenarios 18, 26, 43, 44, and 46
run in `WikiApiConformanceWebTests` through the gRPC-Web listener.

| Scenario | Required observation |
| --- | --- |
| Drop the last chunk reply | Resume at the reported offset. The original bytes are intact. |
| Replay a chunk whose bytes differ from the stored bytes | `REASON_UPLOAD_OFFSET_MISMATCH`. Nothing changes. |
| Drop the acceptance reply, let the upload expire, resend the identical submission | The original job. No second import. |
| Convert only | Source and Markdown are readable. No page changes. |
| Disconnect the phone, restart the server after conversion | A browser discovers the job, one conversion result, and no duplicate page changes, or `NEEDS_REVIEW`. |
| Fail ingestion after conversion | Markdown stays readable. An eligible retry links to the original job. |
| Repeat a submission with a renamed copy, inline instead of uploaded | The original job. A different intent under that ID is `REASON_SUBMISSION_CONFLICT`. |
| Cancel or restart during publication of five pages | `ListJobChanges` shows all five or none. |
| A user edits a different paragraph than the agent | Both edits merge. All five pages publish. |
| A user and the agent edit the same line | No page publishes. The job is `AWAITING_INPUT`, not `NEEDS_REVIEW`. The user's edit, the proposals, and the Markdown are preserved. |
| Resolve every conflict | The job succeeds. `ListJobChanges` lists each published target with the resolved text and omits `KeepCurrent` targets. One conversion output exists and no second agent run happens. |
| Resolve with a stale `revision`, or read a conflict text with one | `REASON_CONFLICT_CHANGED`. The job is unchanged. A new list shows a new token. |
| Keep the user's edit on one page and accept the agent's edit on another | Both apply. The other pages publish. |
| Cancel in `AWAITING_INPUT` | `CANCELLED`. Zero page versions. Markdown stays readable. |
| Replay a resolution after the job has republished | The current `Job`. Nothing changes. |
| Cancel in `NEEDS_REVIEW` | `CANCELLED`, with the warning retained and known outputs readable. |
| Revoke access | Earlier references give no reads and no control. |
| Close the Mac, reboot the server, submit from a phone, read from a browser | The converted output and the wiki changes are found without copying an ID. |
| Replay a submission after its upload expired, with the same digest | The original job. |
| Resend the same upload under a new submission ID, before it expires | A new job. Content reuse does not reuse a job. |
| Resend an expired upload under a new submission ID, and under the original ID | `REASON_UPLOAD_EXPIRED` for the new ID. The original job for the original ID. |
| Replay a resolution with a different choice under the same revision | `REASON_INVALID_REQUEST`. Nothing changes. |
| Begin an upload again with the same request ID after it expired | A new upload. |
| List three pages of jobs while one job changes between pages | The watch from `snapshot_cursor` delivers the change. |
| Read an index version after a later publication | The text of the reported version, unchanged across chunks. |
| Decode an error on gRPC and on gRPC-Web | Both carry the same `ErrorDetail`. |
| Restart while a republish is enqueued, and while publication runs, with no cancel requested | The pages publish once or not at all. |
| Restart after cancellation won but before its bookkeeping completes | `CANCELLED`. No committed changes. |
| Restart after a queued job was cancelled, and after a cancel during a running stage before publication | `CANCELLED`. No page versions. Committed source and Markdown stay readable. |
| Restart after the conflict state is stored | The job stays `AWAITING_INPUT`. Nothing publishes until the last conflict is resolved. |
| Restart after conversion is committed and before ingestion starts, with the stage still marked `RUNNING` | Ingestion runs once. Conversion is not repeated. |
| Publication committed while ingestion is still marked `RUNNING`, then a restart | `SUCCEEDED`. Ingestion is not resumed and nothing publishes again. |
| A running job's publication is proven not committed at restart, with no cancel | The job is `QUEUED` with a fresh attempt. The pages publish once or not at all. |
| A cancel is recorded on a running job, then a restart | Recording moves the job to `CANCELLING`. Recovery ends `CANCELLED` when no attempt is unsettled or the attempt is proven not committed, `SUCCEEDED` when it is proven committed, and `NEEDS_REVIEW` without proof. The job is never `RUNNING` again. |
| Restart after a convert-only job's conversion is committed, before the job is marked `SUCCEEDED`, with the stage still marked `RUNNING` | `SUCCEEDED`. Conversion is not repeated. |
| Restart during ingestion before publication, with a proven checkpoint | Ingestion resumes from the checkpoint. Conversion is not repeated. |
| Restart during ingestion before publication, without a proven checkpoint | `NEEDS_REVIEW`. Nothing is published. |
| Replay a retry after the original job became ineligible | The job the first retry created. |
| Replay a resolution with an uploaded body after the upload was consumed | The current `Job` for an identical body. `REASON_INVALID_REQUEST` for a different body. |
| Change a job between the snapshot cursor and the first page | The watch from `snapshot_cursor` delivers the change. |
| List jobs on a server without `job_watch` | No `snapshot_cursor`. Polling finds every retained job in its current state. |
| A job changes state between two pages, and between two polls | The client converges on its current state. An intermediate state may go unseen. |
| Consume a streamed job hint and the final status in a browser | One decoded `JobEvent`, then the end of the stream. |
| Unary error in binary and in text gRPC-Web | The same `ErrorDetail` decodes from the trailer block of both. |
| A stream delivers one message, then fails | The message is delivered, then the final status with its detail. |
| A unary call fails before any message | A trailers-only response that carries the same detail. |
| Restart after a resolution is committed and before the republish | The resolution stands and the pages publish once. |
| Replay a resolution with an old token after its target conflicted again | The old record returns the `Job`. A new resolution needs the new token. |
| The same target conflicts again with identical base, current, and proposed text | A new token. The old-token replay returns the old receipt. A new-token resolution commits. |
| Keep the current text on a page deleted on main, and on the index | Nothing is published for that target. The other targets publish. |
| A list whose next row would exceed the message bound | The page ends before that row and the cursor advances. |
| An edit on main lands between the review and the commit | `REASON_CONFLICT_CHANGED`. Nothing is committed and no upload is consumed. |
| Two different resolutions for the same target and token commit together | One commits. The other fails and commits nothing. |
| Two resolutions for different targets in one job use one sealed upload, and both tokens stay current | One commits. The other is `REASON_UPLOAD_NOT_FOUND` and commits nothing. When its state or token fails first, that error wins. |
| An upload expires between staging and commit, with the job and token still valid | `REASON_UPLOAD_EXPIRED`. Nothing is committed. |

## Supersedes

This document supersedes the vault draft "Self Driving Wiki - Application
protocol v1" on three points: the draft reported a merge conflict as
`Failed`; it had no resolution operations; and it had no upload-status read
equivalent (a status read here is `WriteUpload` with empty data). The vault
is not edited.
