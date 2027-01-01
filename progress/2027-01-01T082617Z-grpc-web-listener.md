---
timestamp: 2027-01-01T082617Z
title: "gRPC-Web framing codec, listener, and wikid wiring (chunk B)"
branch: feature/grpc-web-listener
status: complete
---

# gRPC-Web framing codec, listener, and wikid wiring (chunk B)

## Progress

Chunk B of `plans/application-server-grpc-web.md` (Steps 2–4) is
implemented on `feature/grpc-web-listener`, stacked on chunk A's tip
(`9721c16f`, `feature/wiki-api-admitted-caller`). Three commits:

- `0a5342c8` — the framing codec (`GRPCWebFraming.swift`) and its
  wire-vector tests. Frames: one flag byte (`0x00` data, `0x80`
  trailers), 4-byte big-endian length, payload. The frame decoder is
  push-based (body chunks in, completed frames out; never buffers a
  whole body), bounds each frame from the declared length alone BEFORE
  any payload allocation, and carries NO cumulative bound for
  long-lived watch streams. The text framing's base64 translation is
  incremental in both directions — quantum state across chunk
  boundaries, padding required on the final quantum, only complete
  4-char groups emitted until finish() — exactly one pass each way.
  Trailers blocks parse field by field (`grpc-status`,
  percent-encoded `grpc-message` with `+` literal, base64
  `grpc-status-details-bin`); the trailers-only shape produces the
  same fields as HTTP header pairs. `swift-nio` became a direct
  dependency (from 2.96.0; the resolved pin stays 2.101.3) with
  NIOCore/NIOHTTP1/NIOPosix on the WikiDaemonGRPC target.
- `d39ac084` — the gRPC-Web listener (`GRPCWebListener.swift`) and its
  live tests. Loopback HTTP/1.1, the ApplicationServerListener
  lifecycle (start-once, bounded waitUntilServing, discovered port
  incl. ephemeral, idempotent stop). P3 admission BEFORE any body
  byte: the per-caller map binds each login to one secret, rejects an
  ambiguous map at startup (the presented secret is the ONLY caller
  identifier), compares every byte of the longer secret and every
  entry, and answers missing/wrong/duplicated with ONE public
  response — UNAUTHENTICATED, one message, no detail. Forwarding uses
  the generated client's RESPONSE HANDLERS over the real loopback
  application listener, forwards no client-supplied header, and sets
  the proxy credential + asserted login as metadata. The 4 MiB bound
  is per frame from the prefix alone; the unary request body is
  bounded at the base64 inflation of the message bound. Streaming
  consumes parts inside the response handler, propagates writer
  backpressure through a writability gate, cancels the upstream call
  on client disconnect, and closes the connection at the end of a
  streaming body.
- `6926da57` — the wikid wiring and flag tests. `--grpc-web-port <n>`
  requires `--serve-application-api` (typed startup error otherwise);
  the caller map loads from `--grpc-web-callers <path>` or
  `WIKID_GRPC_WEB_CALLERS_FILE` (one `login:secret` per line, `#`
  comments, mode 0600 enforced, ambiguity fatal); without the new
  flags the daemon behaves exactly as before. The gRPC-Web listener
  starts strictly after the application listener reports readiness
  (upstream = the DISCOVERED port) and stops before it.

The response-form investigation (Step 3 item 9) is recorded as the
plan's Amendment 2 and in `GRPCWebListener`'s doc comment: grpc-swift-2
writes response metadata only after a handler RETURNS
(`ServerRPCExecutor._processRPC`), so every typed unary failure —
including the admission rejection — arrives trailers-only upstream. The
listener's explicit rule: a typed failure that is not UNAUTHENTICATED
(a processed call) answers with the body trailer block (U44, both
framings); the typed UNAUTHENTICATED admission rejection (fails before
any message) answers trailers-only with the detail in the response
headers (U46); streaming failures after the upstream committed headers
answer with the body trailer block (U43 follow-up); listener-owned
rejections are transport failures — trailers-only, never a detail.
Chunk C's U44 fixture triggers a typed handler failure; its U46 fixture
mounts an application listener whose proxy credential the gRPC-Web
listener does not hold, so the forwarded call fails admission upstream.

The CI serialized "WikiApi socket suites" step now lists
`GRPCWebListenerTests` in its `--filter` and its `--expect`
alternation (`WikiApi socket reads|GRPC-Web listener`), so CI proves
the suite's discovery. No existing suite was removed.

## Verification

Every gate was run memory-gated (`memory_pressure | grep percentage`,
all runs at 69–70% free, one compile/test at a time, `-j 2`):

- `swift build -j 2` — Build complete (10.36 s).
- `swift test -j 2 --filter GRPCWebFramingTests` — 26 tests in 1 suite
  passed after 0.004 seconds (hand-written wire vectors, split and
  padded chunk delivery, base64 padding edges, prefix-only bound).
- `swift test -j 2 --filter GRPCWebListenerTests` — 11 tests in 1
  suite passed after 0.511 seconds (in-process real application
  listener; U44 raw shapes in both framings, U46 trailers-only, P3
  sameness, transport rejections without detail, message bound, identity
  stripping, streaming data-frames-then-typed-failure through the REAL
  job event hub, lifecycle).
- `make test` — exit 0; `Test run with 4968 tests in 521 suites passed
  after 224.622 seconds`; zero failing tests; the three new suites ran
  inside it (framing codec 10.7 s, listener 11.0 s, daemon flags).
  All eight flag tests pass (no-flag behavior unchanged, every
  invalid combination typed, startup/shutdown order on real listeners).
- swiftlint --strict and the no-bare-try? hook pass on every commit
  (the pre-commit hook ran on all three).

Two debugging notes for the record: NIO auto-chunks the streaming
response (no content-length), so the raw HTTP/1.1 test client de-chunks;
and the streaming fixture drives the REAL job event hub with a
heartbeat-append task plus a client-close watchdog, because the armed
gap fires on the read after a delivered batch and the producer reads
only when a tick wakes it — a fixed append sequence races that cadence
and would idle the stream (the original hang, diagnosed with
temporary file tracing, since removed).

Known unrelated issue (owned elsewhere, not touched here): CI on chunk
A's PR revealed a compile error in the opt-in `WikiFSAppTests` target
(`GRPCStoreDispatchTests.swift:34`); `make test` does not compile that
target, so no gate here is blocked. The chunk-A owner lands the fix and
this branch rebases onto it.
