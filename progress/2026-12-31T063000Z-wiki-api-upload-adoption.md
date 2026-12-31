---
timestamp: 2026-12-31T063000Z
title: wiki.api.v1 upload session adoption
branch: feature/wiki-api-upload-adoption
status: complete
---

# wiki.api.v1 upload session adoption

## Progress

The app's production enqueue entry can now submit content through the
`wiki.api.v1` upload session. This completes Phase 2 item 4 of
`plans/single-application-api.md` at capability level; every Phase 2
item is done.

`WikiApiSessionClient` (Sources/WikiDaemonGRPC/WikiApiSessionClient.swift)
gained `beginUpload`, `writeUpload`, `finishUpload`, and a `stageUpload`
helper. The helper implements the contract's own mechanics: begin under a
client-generated `upload_request_id`, read the committed prefix with an
empty-data status write, write the remaining bytes in chunks bounded by the
begin reply's `max_chunk_bytes`, and finish with the content's SHA-256. A
repeat finish with the same digest returns the same sealed reply, so a
replayed submission re-stages without writing over committed bytes. A new
`UploadID` type keeps upload ids out of every other id namespace. The
capabilities reply is cached per session, and the failure mapping changed
for contract rejections: the reasons this client now serves (uploads and
jobs) surface as `AppDaemonFailure` with `retryable == false`, because the
contract marks `retryable` true only for `UNAVAILABLE` and
`DEADLINE_EXCEEDED`, and it is never permission to replay a write.

`GRPCQueueCommandClient` (Sources/WikiCtlCore/DaemonGRPCSession.swift)
gained `submitContent`. Content at or below the session's
`max_inline_bytes` rides the `inline` arm. Content above it stages through
the upload session under an `upload_request_id` derived from the
submission key, and the request rides the `upload` arm with the sealed
upload's digest. The bound comes from the capabilities reply, cached per
session in a shared box, so no number is hardcoded. The existing enqueue
path is untouched: a `QueueItemRequest` still submits the `source` arm
byte for byte as before.

The app-facing wiring (round 2): `GRPCQueueEngineProxy` — the enqueue
entry every app view uses — gained `enqueueContent`, the app-facing
entry that can route content-carrying submissions through
`submitContent`. The proxy's no-content enqueue forwards exactly as
before. A new `QueueContentSubmissionTests` suite (Tests/WikiFSAppTests/,
registered in both `ci.yml` filter lines) drives the real proxy over the
live socket: content one byte above the inline bound, the job pipeline
receiving exactly the submitted bytes, and the byte-identical replay
under the same dedupe key returning the original job.

The operator's ruling (round 4, 2026-12-31) accepts capability-level
adoption: the wired, tested entry satisfies Phase 2 item 4. No existing
product flow submits content through the upload session — the app's
import flows store bytes through the internal payload staging first and
keep the contract's `source` arm (a stored source, re-read instead of
re-uploaded). Rerouting the import flow through the upload session is
future work, and it has a named server-side prerequisite:
`WikiApiJobOperations.swift:383-385` creates the source with an empty
`displayName` and `mediaType` on the upload arm today, so a future
import rerouting must fix that first or imports above the inline bound
lose their display names and media type.

The upload adoption retires no app–daemon RPC: the payload staging trio
stays for internal store operations, and `GetCapabilities` stays the
session handshake. The plan's status paragraph and the `PLAN.md` row now
say Phase 2 is complete, with the five transport-dependent conformance
scenarios still waiting for gRPC-Web.

## Verification

- `make build` passed. The app built and signed.
- `make test` passed. Full suite, exit 0.
- `WIKIFS_APP_TESTS=1 swift build --build-tests -j 2` passed in 226.20 s.
- Client suite: `scripts/test-with-watchdog.sh --filter
  WikiApiSessionClientTests` passed, 13 tests in 1 suite. The five new
  tests cover idempotent `beginUpload` (same request id returns the same
  unexpired upload, different metadata fails `REASON_INVALID_REQUEST`),
  `REASON_TOO_LARGE` above `max_upload_bytes` surfacing as
  `resourceExhausted`, the finish digest mismatch surfacing typed and
  non-retryable followed by the server's discard, `stageUpload` sealing
  with an idempotent repeat finish, and the real-path submission.
- Real-path submission test: content one byte above the inline bound
  stages through the upload session, the job pipeline receives exactly
  the uploaded bytes (the engine's `createSource` seam records them), a
  byte-identical replay returns the original job, and the same sealed
  upload still backs a second submission under a new submission id — a
  job input never consumes an upload.
- Serialized socket split with the full `--filter` from
  `.github/workflows/ci.yml` (all suites including the five conformance
  suites): 134 tests in 13 suites passed across 2 run summaries; the
  opt-in execution and run-summary gates passed.
- `swift test --filter 'DocumentationContractTests|WikiAPIContractTests'`
  passed: 32 tests in 3 suites plus 1 test in 1 suite.
- `make check-app-daemon-proto` passed: ALL PASSED.
- `make check-wiki-api-proto` passed: ALL PASSED.

Round 2 (production wiring after the round-1 verification):
- `GRPCQueueEngineProxy.enqueueContent` — the app's enqueue entry — now
  routes content-carrying submissions through `submitContent`; the
  no-content enqueue path is byte-for-byte unchanged.
- `QueueContentSubmissionTests` (Tests/WikiFSAppTests/): passed, 1 test —
  the real proxy over the live socket submitted content one byte above
  the inline bound, the job pipeline received exactly the submitted
  bytes, and the byte-identical replay under the same dedupe key
  returned the original job.
- `WIKIFS_APP_TESTS=1 swift build --build-tests -j 2` passed (16.20 s)
  with the proxy wiring and the new suite in place.
- The serialized socket split (see gate lines above) was re-run with the
  new suite appended to the `ci.yml` filter.

Round 4 (records only, per the operator's ruling; code unchanged at
10eedebc):
- The plan status paragraph, the `PLAN.md` row, and this note state the
  capability-level adoption, the imports' continued use of the `source`
  arm, the payload staging that stays for store operations, and the
  import-rerouting future work with its server-side prerequisite.
- `swift test --filter 'DocumentationContractTests|WikiAPIContractTests'`
  passed: 32 tests in 3 suites plus 1 test in 1 suite.

Every compile and test ran alone under the memory protocol, gated by
`memory_pressure` (free percentage stayed at 59–62%), with `-j 2` on
direct `swift build` invocations and a 15-minute hard timeout on the two
long runs.
