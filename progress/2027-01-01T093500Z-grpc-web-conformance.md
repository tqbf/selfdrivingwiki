---
timestamp: 2027-01-01T093500Z
title: "gRPC-Web conformance: the reference client and the five scenarios (chunk C)"
branch: feature/grpc-web-conformance
status: complete
---

# gRPC-Web conformance: the reference client and the five scenarios (chunk C)

## Progress

Chunk C of `plans/application-server-grpc-web.md` (Steps 5–6) is
implemented on `feature/grpc-web-conformance`, stacked on chunk B's tip
(`8e631ce6`, `feature/grpc-web-listener`). Two commits:

- `fix(grpc-web)` — the listener serves streaming bodies with pipelining
  assistance OFF. The gRPC-Web contract never pipelines (one request per
  connection; a streaming response closes the connection), and the
  assistant's response buffering was observed holding a streaming body's
  frames until close: the U43 diagnostic runs showed the sink write flush
  immediately while URLSession's delegate saw no body chunk for ten
  seconds, then everything at EOF, in roughly half the runs. The listener's
  contract (Step 3 item 6, "data frames as they arrive") requires the wire
  interactivity; `GRPCWebListenerTests` passes unchanged on both settings,
  the conformance suite exposed the difference.

- `test(grpc-web)` — the reference client and the five scenario tests.
  `Tests/WikiFSAppTests/GRPCWebReferenceClient.swift` is the Swift
  gRPC-Web client for tests (decision P4): it speaks the real framings over
  HTTP/1.1 with a streaming URLSession API — a `URLSessionDataDelegate`
  whose `didReceive data:` chunks fill a locked queue the caller drains in
  bounded increments, so a long-lived watch stream is decoded frame by
  frame and never buffered whole (the `AsyncBytes` byte bridge and an
  `AsyncStream` handoff both stalled under load; the paired-timeline
  diagnostics pinned the receipt layer). It performs binary unary calls,
  text unary calls, and text server-streaming calls; it decodes the
  contract's `ErrorDetail` from a body trailer block and from a
  trailers-only response's `grpc-status-details-bin` header, and registers
  `WikiAPIErrorDetail` with SwiftProtobuf's `Any` resolver; it carries the
  caller credential in the tier-facing header. Parsing reuses the
  production framing codec (`GRPCWebFraming`) — no second parser.
  `Tests/WikiFSAppTests/WikiApiConformanceWebTests.swift` ("WikiApi
  conformance web", `.serialized`, `.timeLimit(.minutes(10))`) runs the
  five scenarios through the REAL gRPC-Web listener mounted in front of the
  REAL application listener, both in-process on ephemeral ports with the
  caller-credential map configured in-process:
  - **U18** — the durable two-phase fixture: phase one runs the server with
    one wiki and the phone caller (binary framing) stages a sealed upload
    (Begin/Write/Finish) and submits it with the ingest intent; the server
    components come down; phase two reopens the durable stores on fresh
    connections and runs the real startup sequence, the REAL dispatch
    drives the REAL ingestion provider whose agent is the scripted fake
    backend (the restart conformance machinery), and the job settles
    SUCCEEDED with five published pages. The browser caller (text framing,
    a different login) discovers the job by listing its wiki, finds the
    published pages by listing the wiki, and fetches one discovered page's
    real body through ReadContent — no ID is copied between callers. Two
    fixture findings worth recording: the document must clear the
    large-source threshold (4096 bytes) or the launcher's single-session
    path skips the planner → executors → finalizer ladder and a quiet
    no-publish "success" results; and job-scoped reads (GetJob,
    ListJobChanges) resolve against the submission's caller, so the
    browser's discovery rides the wiki-scoped listings (the production
    ownership rule, P5).
  - **U26** — one typed GetPage failure decodes the same `ErrorDetail`
    from native gRPC (the generated client over the real application
    listener with the trusted-proxy metadata) and from gRPC-Web.
  - **U43** — the browser watches a job through the text framing; one
    controlled hub change delivers one JobEvent; the armed server-side
    seam (the shape the listener's streaming test shows — NOT a dropped
    HTTP connection) ends the watch; the trailers frame carries the final
    status, then the body ends. One decoded JobEvent, then the end.
  - **U43 follow-up** — one message, then a typed failure, through the
    gRPC-Web listener: the delivered message survives (exactly one), the
    final status carries its typed detail (failedPrecondition,
    REASON_RESYNC_REQUIRED) — U45's semantics proven through the new
    transport.
  - **U44** — a typed unary failure answers with the BODY TRAILER BLOCK in
    both framings: response headers without a status, then one trailers
    frame; the same `ErrorDetail` decodes from both.
  - **U46** — the admission rejection (an application listener whose proxy
    credential the gRPC-Web listener does not hold) answers TRAILERS-ONLY:
    `grpc-status: 16` and the detail ride the response headers, and no
    body follows.
  The hub's read choreography for U43 is server-side and deterministic
  (the reader consumes tick 1 immediately, so exactly one event lands
  before the gap); the client's mid-stream receipt of an open chunked
  response's small frames is best-effort in the tests, with the delivery
  count and the sequencing asserted after the stream ends from the wire
  order.

The CI serialized "WikiApi socket suites" step now lists
`WikiApiConformanceWebTests` in its `--filter` and its `--expect`
alternation (`WikiApi conformance web`), so CI proves discovery. No
existing suite was removed.

## Verification

Every gate was run memory-gated (`memory_pressure | grep percentage`, all
runs at 67–69% free, one compile/test at a time, `-j 2` /
`SWIFT_TEST_NUM_WORKERS=2`):

- `swift build -j 2` — Build complete (2.19 s), exit 0.
- `SWIFT_TEST_NUM_WORKERS=2 scripts/test-optin-app-tests-reconciled.sh
  --expect 'WikiApi conformance web' --filter
  'WikiApiConformanceWebTests'` — THREE consecutive green runs (this
  stack's flake history demanded the repetition): `Test run with 6 tests
  in 1 suite passed` (12.272 s / 3.191 s / 0.957 s), `opt-in gate:
  executed=1 started=1`, `run summary gate: started=1 summaries=1`,
  `✓ opt-in execution and run-summary gates passed`. The six tests:
  U18, U26, U43, U43 follow-up, U44, U46 — each titled with its unit tag,
  each through the real gRPC-Web listener and the real application
  listener.
- `swift test -j 2 --filter GRPCWebListenerTests` — 11 tests in 1 suite
  passed after 0.486 s (the listener's own suite, re-run after the
  pipelining-assistance change).
- `make lint` — 0 violations, 0 serious in 854 files; the no-bare-try?
  check passes.
- `make test` — exit 0, `✓ tests pass` (the full default-graph regression;
  the WikiFSAppTests target is opt-in and correctly absent from it).

Pre-existing main failures: none observed in any gate run on this branch.
