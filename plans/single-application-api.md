# One application API

Status: **Phases 0, 1, 2, 3, and 4 are implemented.**
Every operation of `wiki.api.v1` is served on the socket. The application
server serves the reads behind the trusted proxy. The app reads pages,
page lists, and wikis through `wiki.api.v1`, and submits, cancels, and
retries jobs through it (2026-12-28). The 55 conformance scenarios of
`plans/application-protocol-v1.md` ran against the local daemon on
2026-12-29. 50 have a passing real-path test. Five need gRPC-Web, a
browser, or a proxy, and wait for that transport. The six adopted
app–daemon copies —
`GetPage`, `ListPages`, `ListWikis`, `EnqueueItem`, `CancelItem`, and
`RetryItem` — retired from the schema the same day (D4): no operation is
served to the app twice anymore, and no RPC carries a `pending-public`
tag. The app–daemon workload
contract is gRPC only, and XPC carries admission and the service
lifecycle. The app adopted the upload session at capability level on
2026-12-31: its production enqueue entry
(`GRPCQueueEngineProxy.enqueueContent`) can submit content through the
upload session — content above `max_inline_bytes` stages through
`BeginUpload`/`WriteUpload`/`FinishUpload` and submits `UploadInput` with
the sealed upload's digest, and the real-proxy live-socket test proves
the wired chain. The app's existing import flows continue on the
`source` arm (a stored source, re-read instead of re-uploaded), and the
internal payload staging stays for store operations per the overlap
table. Rerouting the import flow through the upload session is future
work: the server's upload arm must create the source with real names
first (`WikiApiJobOperations.swift:383-385` passes an empty
`displayName` and `mediaType` today, so imports above the inline bound
would lose their display names and media type). This completes Phase 2
item 4. Phase 5 remains gated by its
conditions. Decisions D1–D10 were settled in planning on 2026-12-26.

## Why this plan exists

Self Driving Wiki has two Protocol Buffers packages:

- `wiki.api.v1` is the application protocol. Remote clients use it: phone,
  browser, and CLI. The contract is `plans/application-protocol-v1.md`. The
  schemas are in `Protocol/wiki-api/`.
- `wikid.appdaemon.v1` is the app–daemon contract. The Mac app uses it to
  drive the bundled `wikid` daemon over a Unix socket. The contract is
  `plans/app-daemon-wire-contract.md`. The schemas are in
  `Protocol/app-daemon/`.

Two contracts with no rule between them drift apart. The app gains a full
surface. Remote clients get a smaller copy of each feature. This plan stops
that drift. `wiki.api.v1` becomes the only application API. The app–daemon
contract becomes internal plumbing.

The operator's position sets the direction: there is one application API, and
the project makes it as good as possible.

## Decisions

Each decision holds until a later plan changes it here.

**D1. `wiki.api.v1` is the only application API.** A user-facing feature is
designed there first.

**D2. `wikid.appdaemon.v1` is internal plumbing.** It ships with the app. It
is not a second API. No remote client receives it.

**D3. The daemon serves `WikiApi` on its Unix socket.** One component
implements the service. The daemon mounts it on the socket. The application
server mounts the same component behind the authenticated proxy. The socket
already admits a local user through `AdmitSession`. That admission is the
identity check at the transport boundary on the socket.

**D4. One-way rule.** An operation in `wiki.api.v1` is never also served to
the app through the app–daemon contract. When both contracts have an
operation, the app uses `wiki.api.v1`. The app–daemon copy retires under the
breaking-change rules of `plans/app-daemon-wire-contract.md`. The rule is
fully enforced since 2026-12-28: the six adopted app–daemon copies retired
from the schema, so no operation is served to the app twice, and
`AppDaemonProtoCoverageTests.retiredRPCsStayRetired` guards the surface.

**D5. Every app–daemon RPC carries one tag.** The tag is the comment line
directly above the `rpc` in
`Protocol/app-daemon/proto/wikid/appdaemon/v1/service.proto`:

- `// api-scope: internal` means the operation stays on the app–daemon
  contract.
- `// api-scope: pending-public(#<issue>)` means `wiki.api.v1` will serve
  the operation. The issue tracks the move.

`AppDaemonProtoCoverageTests` fails on an untagged RPC, on an unknown tag
value, and on a `pending-public` tag with no issue number. A retired
operation takes its tag with it. Since the 2026-12-28 retirement no RPC
carries a `pending-public` tag: the set is empty, and the gate asserts that
emptiness, so a tag that (re)appears is a rejected regression. The grammar
stays in the schema header and in the gate — it is unused, not removed, so
the gate can catch a regression.

**D6. Share tooling, not types.** Both packages use the same pinned
toolchain, the same check pipeline, and the same conventions. They do not
share message types. A type shared with a frozen package freezes every field
the daemon needs. The two error-detail types stay separate because they make
different promises.

**D7. One record for import work.** The job and submission ledger of
`wiki.api.v1` is the durable record of the daemon for import work. A queue
item is execution detail under a `JobId`. The app submits, cancels, and
retries jobs through `wiki.api.v1`. The app–daemon queue RPCs keep queue
administration and live observation only.

**D8. The first remote release freezes v1.** No remote client has shipped.
The use of `wiki.api.v1` on the socket can add wire-compatible changes to v1
until the first phone or browser release ships. Every change regenerates the
baseline and updates `WikiAPIContractTests`.

**D9. Identity on the socket.** `GetCapabilitiesReply.principal.login` is the
name of the local account that runs the daemon. `display_name` is absent.
The principal can access each wiki on the machine, as the app can today.
`DaemonSessionStore.SessionContext` carries only a credential and a
connection ID, so the provider reads the account name in its own process.

**D10. One authorization path.** The socket listener and the proxy listener
run the same authorization code and the same tests.

## Current state (2026-12-26)

- **Store traffic runs on gRPC in production.** PRs #1490, #1498, #1502,
  #1504, #1505, and #1508 moved registry writes, lifecycle, store, handshake,
  and store events to gRPC. `plans/app-daemon-wire-contract.md` states under
  "Store cutover": "The app uses gRPC for all store traffic, with no XPC
  store selector."
- **Admission, capabilities, registry reads, and the event stream have run
  on gRPC since the first slice** (#1487).
- **The app–daemon workload contract is gRPC only (2026-12-28).** XPC
  carries admission and the service lifecycle. The last XPC workload calls
  moved in four slices. Queue and chat events ride the gRPC
  `SubscribeEvents` families. The four extraction-queue controls and the
  completion wait ride gRPC. The three chat diagnostics and permission RPCs
  ride the gRPC session after an additive schema change. The health probe
  bootstraps a gRPC session. The XPC protocol declares `grpcAdmission` and
  the env-gated signed-extractor probe, and nothing else.
  `AppDaemonBootstrapOnlyContractTests` pins that set. The daemon answers a
  gRPC `StartChat` request that carries a thinking override with a typed
  capability mismatch and creates no chat (#1496). No app call site
  constructs `ChatStartRequest` today.
- **The coverage test classifies by the reconciled status and enforces the
  tag gate.** `AppDaemonProtoCoverageTests` carries the production and
  schema-only sets from the call-site reconciliation. It fails on an
  untagged RPC, on an unknown tag value, and on a `pending-public` tag
  with no issue number.
- **Restart recovery and conflict resolution exist for daemon ingestion**
  (#1524, #1525, `plans/daemon-ingestion-workspaces.md`). Schema v60 links a
  queue item to its workspace.
- **`wiki.api.v1` has generated service stubs.** `WikiAPIContract` holds
  the messages. `WikiAPIGRPC` holds the generated `service.grpc.swift`
  and links `GRPCCore` and `GRPCProtobuf`, as
  `Protocol/app-daemon/generated/swift/wikid/appdaemon/v1/service.grpc.swift`
  does. `run_codegen` in `scripts/app-daemon-proto.sh` runs
  `protoc-gen-swift` and `protoc-gen-grpc-swift-2` for
  `PROTO_MODULE=wiki-api`.
- **The listener accepts more than one service.** `DaemonGRPCListener.start()`
  builds `GRPCServer(transport:services:)` with a services array
  (`Sources/WikiDaemonGRPC/DaemonGRPCListener.swift`).
- **Every `wiki.api.v1` operation is served on the socket (2026-12-28).**
  The job surface is complete: a change log with `ListJobChanges` and
  `WatchJobs`, conflicts with `AWAITING_INPUT`, `ListJobConflicts`, and
  `ResolveJobConflict`, and a submission receipt that carries a command
  digest. `RetryJob` creates a new job with `retry_of`.
- **The app reads pages, page lists, and wikis through `wiki.api.v1`
  (2026-12-28).** `WikiApiSessionClient` shares the socket transport and the
  session bearer with the app–daemon client. The reads needed additive
  fields on `wiki.api.v1` first (D8). `GetCapabilities` stays on the
  app–daemon contract until the instance binding moves.
- **The app submits, cancels, and retries jobs through `wiki.api.v1`
  (2026-12-28).** The import enqueue maps onto `SubmitJob` (the dedupe key
  rides `SubmissionId`, the payload's execution fields ride the additive
  `import_options`), cancel and retry address the item's job through the
  snapshot's job id, and `RetryJob` creates a new job with `retry_of` — a
  retried import appears as a new queue item. The production job engine's
  enqueue seam runs the full request through the daemon's own queue engine,
  so a retry records `retry_of` (the wire-shaped `enqueueItem` handler
  cannot carry it).
- **Two status sentences were stale.** The status line of
  `plans/app-daemon-wire-contract.md` and the app–daemon row of `PLAN.md`
  said that no family had migrated. This plan's documentation pull request
  corrected both.

## The overlap between the two contracts

`service.proto` declares 48 RPCs. This is the final classification: the
D4 retirement removed the six adopted app–daemon copies on 2026-12-28, so
no RPC carries a `pending-public` tag and no operation is served to the
app twice. Every remaining RPC carries `internal`.

**Retired (6).** The app–daemon copies left the schema; `wiki.api.v1`
serves the app:

| `wikid.appdaemon.v1` (retired) | `wiki.api.v1` |
| --- | --- |
| `ListWikis` | `ListWikis` |
| `GetPage`, `ListPages` | `GetPage`, `ListPages` |
| `EnqueueItem`, `CancelItem`, `RetryItem` | `SubmitJob`, `CancelJob`, `RetryJob` |

The three reads were adopted 2026-12-28 and the job operations joined them
the same day; all six retired the same day under the breaking-change rules
of `plans/app-daemon-wire-contract.md` (baseline refreshed deliberately).
`AppDaemonProtoCoverageTests.retiredRPCsStayRetired` guards the surface:
exactly 48 RPCs, none of the six names. The read adoption needed additive
fields on `wiki.api.v1` first (D8): authorship and a resolved version id
on `GetPage`, `created_at` on `PageSummary`, a sort order on `ListPages`,
and `created_at`, `last_used_at`, and `home_page_id` on `Wiki`. The job
adoption needed `SubmitJobRequest.import_options` (D8): the payload's
execution fields — multi-source ingest, the lint selection, stage routing,
the transcription and workload intents, and recorded display names — ride
it; the caller's dedupe key maps onto `SubmissionId`, and the queue
snapshot row carries the linked job id so the app maps an item to its job.
The daemon's own operations still call the retired RPCs' handler
FUNCTIONS internally (the job engine calls the cancel and retry handlers,
the read seams call the page and registry handlers); only the RPC surface
and the client wrappers went.

**Internal for the app, public for remote clients (5).** `wiki.api.v1`
serves the counterparts to remote clients. The app keeps the app–daemon
copies, because each one does internal work:

- `GetCapabilities` is the session handshake. Its reply carries the daemon
  instance ID that the app binds its credential to.
- `BeginPayloadUpload`, `AppendPayloadChunk`, and `CommitPayloadUpload`
  write staged payloads for internal store operations. The public upload
  session is `BeginUpload`, `WriteUpload`, and `FinishUpload`.
- `SubscribeEvents` streams the full event vocabulary that the app's queue
  UI needs. `WatchJobs` carries job events only.

**`internal` (29).** No public counterpart is planned in v1:

- Admission: `AdmitSession`.
- Registry writes: `CreateWiki`, `DeleteWiki`, `RenameWiki`, `ResolveWiki`.
- Store session: `OpenStore`, `CloseStore`, `GetStoreChangeToken`,
  `ResolveStoreOutcome`, `GetStoreSessionBootstrap`, `GetStoreSinkHandshake`.
- Store operations: `StoreSmall`, `StoreList`, `StoreBlob`, `StoreMutation`.
- Staged payload read: `ReadPayloadChunk`. It reads session-scoped staged
  handles, not content, so it is store plumbing and not `ReadContent`.
- Queue administration and observation: `GetQueueSnapshot`,
  `CancelAllInFlight`, `PauseQueue`, `ResumeQueue`, `HaltQueue`, `ReorderItem`,
  `HasActiveWork`, `LoadQueueTranscript`, `LoadQueueActivitySnapshots`,
  `LoadQueueReport`, `LoadQueueReportSummaries`, `GetQueueOwnershipStatus`,
  `RelinquishQueue`.

**`internal` until a product decision (14).** Search (`Search`,
`Autocomplete`, `UpgradeSearchIndex`), page writing (`UpsertPage`), and the
ten chat RPCs. A tag changes to `pending-public(#issue)` when public search,
editing, or chat becomes a product decision. A public version is designed
fresh. It is not a promotion of the internal messages.

5 + 29 + 14 = 48: the five dual-serving RPCs, the 29 plain-internal ones,
and the 14 waiting on a product decision account for the whole schema.

## Queue items and jobs

D7 changes what a queue item means. Today a queue item is the record of one
import.

| Queue concept today | `wiki.api.v1` |
| --- | --- |
| `QueueItem` (`Sources/WikiFSCore/Core/QueueTypes.swift`) | `Job` |
| `QueueItemState`: `queued`, `running`, `completed`, `failed`, `cancelled` | `JobState`, which adds `CANCELLING`, `AWAITING_INPUT`, and `NEEDS_REVIEW` |
| `QueueAttemptID(itemID, attempt)` | one publication attempt record under a `JobId` |
| The workspace link of schema v60 and the workspace status | the outcome of a publication attempt |
| `workspace_conflicts`, `workspace_index_conflicts` | the `Conflict` list of a job in `AWAITING_INPUT` |
| `wikictl workspace resolve` with a revision | `ResolveJobConflict` |
| none | a submission receipt keyed by caller, wiki, and `SubmissionId` |

Two behaviors changed for the daemon. A conflict used to mark the queue
item `failed` and keep the workspace. Now the job also enters
`AWAITING_INPUT` and records its conflicts with a review token. A
resolution used to replace the body in the workspace and leave no
receipt. Now `ResolveJobConflict` drives the same resolution, writes a
durable receipt keyed by job, target, and reviewed revision, and moves
the job on. The contract states both in
`plans/application-protocol-v1.md`.

The Job ledger is the source of truth from the first day of Phase 1. An
import queue item without a `JobId` fails a test.

## Phases

### Phase 0 — Record and gate

1. Documentation: this plan, its row in `PLAN.md`, and the two corrected
   status sentences.
2. Tag gate: apply the starting classification in `service.proto`. Extend
   `AppDaemonProtoCoverageTests` with the assertions of D5. Replace the
   stale two-list classification with the real family status.
3. Open one tracking issue for each `pending-public` group.

### Phase 1 — One record for import work

1. Design the ledger in the daemon store: jobs, submission receipts,
   publication attempts, and resolution receipts.
2. Put a `JobId` on each import queue item.
3. Move queue administration and observation RPCs to production gRPC.
4. Keep job-level calls on their current route until Phase 2 serves them.
   Do not move them to gRPC only to move them again.

### Phase 2 — `WikiApi` on the socket

1. Generate the service stubs for `PROTO_MODULE=wiki-api` into a separate
   SwiftPM target. `WikiAPIContract` stays messages-only.
2. Write `WikiApiServiceProvider` as one component that does not know which
   process runs it. Mount it in `DaemonGRPCListener.start()`.
3. Serve the reads first: `GetCapabilities`, `ListWikis`, `GetSource`,
   `GetPage`, `ListPages`, and `ReadContent`. Serve uploads and job
   operations after Phase 1.
4. The app adopts each operation through `wiki.api.v1`. Under D4, each
   adoption retires the app–daemon copy or changes its tag.
5. Run the conformance scenarios of `plans/application-protocol-v1.md`
   against the local daemon. The scenarios that name gRPC-Web, a browser, a
   phone, or a proxy wait for Phase 4.

### Phase 3 — Chat

Chat moves to the app–daemon contract as `plans/app-daemon-wire-contract.md`
plans. Its RPCs stay `internal`.

### Phase 4 — Application server

Mount the same `WikiApiServiceProvider` behind the authenticated proxy on a
second listener. Run the remaining scenarios. Under D10, run the
authorization tests on both listeners.

### Phase 5 — Convergence

Convergence starts when a condition under "Conditions for full convergence"
is true. The app–daemon contract then keeps only what a local trusted
process needs: the File Provider, diagnostics, and sandbox plumbing.

## Test plan

| Phase | Test |
| --- | --- |
| 0 | `AppDaemonProtoCoverageTests` fails on an untagged RPC, an unknown tag, and a `pending-public` tag with no issue. A mutation test proves each failure. |
| 1 | A store test writes a job, a receipt, an attempt, and a resolution receipt, and reads them back after a restart. A test fails on an import queue item without a `JobId`. |
| 2 | The conformance scenarios of `plans/application-protocol-v1.md` run against the local daemon. `contractCheckerRejectsMutations` stays green. |
| 3 | The chat lifecycle suites of the wire-contract plan. |
| 4 | The proxy and gRPC-Web scenarios. The authorization suite runs on both listeners. |

Each phase gets its own implementation plan with acceptance criteria.

## Risks

- **The one-way rule is ignored.** A `pending-public` operation never moves.
  The gate, the issue links, and a review of the open issues are the defense.
- **Two records disagree during the queue split.** The Job ledger is the
  source of truth from the first day of Phase 1.
- **Desktop convenience freezes into the public API.** Add an operation to
  `wiki.api.v1` only if it also makes sense on a phone.
- **The socket listener grants more than the network path.** D10 requires one
  authorization path and the same tests on both listeners.
- **The app loses its daemon instance binding.** Resolved: the app keeps
  the app–daemon `GetCapabilities`, which is the session handshake that
  carries the instance ID. It is `internal`. `wiki.api.v1`
  `GetCapabilities` serves remote clients.

## Conditions for full convergence

Full convergence of the two contracts into one schema is correct when any
condition is true:

- The Mac app must work against a remote server.
- No `pending-public` operation remains, and public editing, search, and chat
  exist.
- The local daemon and the application server are one headless `wikid`
  binary.

Until then, the app–daemon contract stays as tagged internal plumbing.

## Non-goals

- Shared message types between the two packages (D6).
- A design for public search, editing, or chat. Each gets its own plan when
  it becomes a product decision.
- A wire-incompatible change to `wiki.api.v1`. Additive changes before the
  freeze follow D8.
