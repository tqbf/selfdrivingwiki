# The gRPC-Web listener (Phase 4 completion)

Status: **planned — no implementation yet**. Planning settled decisions P1–P5
on 2026-12-31. A plan review on the same day repaired this plan. This text
includes those repairs.

Amendment 1 (2027-01-01, chunk A verification): P5's proxy connection
identifier is the asserted login. The original wording promised "the
listener's connection identifier", which the HTTP/2 transport does not
expose to the service layer. The asserted login preserves the connection
scope the previous stand-in context carried, and every ownership key for a
proxy caller resolves to the login. The round-1 verifier flagged the
wording mismatch. The code did not change.

Amendment 2 (2027-01-01, chunk B implementation): Step 3 item 9's
investigation resolved. grpc-swift-2's server executor writes response
metadata only after a handler RETURNS
(`ServerRPCExecutor._processRPC` writes `.metadata(contents.metadata)`
before running the response producer), and the HTTP/2 transport answers a
status sent while the server stream is idle with a trailers-only response
(`GRPCStreamStateMachine.serverSend`, `formTrailersOnly` from
`clientOpenServerIdle`). Therefore EVERY typed failure of a unary handler
— including the admission rejection, which `WikiApiServiceProvider.wire`
throws before any dispatch — reaches the gRPC-Web listener with NO upstream
response headers, and the body-trailer-block form is naturally reachable
ONLY for a server-streaming call that delivers at least one message before
failing. One form is unreachable for unary calls, so the listener gained
the explicit rule the plan anticipated: a typed failure that is not
UNAUTHENTICATED (the call was admitted and answered from the service
logic) answers with the BODY TRAILER BLOCK — the U44 form, in both
framings; the typed UNAUTHENTICATED admission rejection (the call failed
before the server processed any message — the contract's definition of the
trailers-only case) answers TRAILERS-ONLY with the detail in the response
headers — the U46 form; a streaming failure after the upstream committed
headers answers with the body trailer block; every listener-owned
rejection is a transport failure, trailers-only and never a detail. The
U44 fixture triggers a typed handler failure; the U46 fixture triggers the
admission rejection (an application listener whose proxy credential the
gRPC-Web listener does not hold). Both are real paths through the real
application listener. `GRPCWebListener`'s doc comment records the same
finding.

## Why this plan exists

Phase 4 of the plan of record
([`plans/single-application-api.md`](single-application-api.md)) has three
parts. Mount `WikiApiServiceProvider` behind the authenticated proxy on a
second listener. Run the remaining conformance scenarios. Prove D10, one
authorization path on both listeners.

The mount and the D10 proof landed on 2026-12-26
(`progress/2026-12-26T200500Z-single-application-api-phase-4.md`).
`wikid` serves `wiki.api.v1` on a loopback TCP listener behind
`TrustedProxyAuthenticator`, and `WikiApiAuthorizationTests` runs the same
assertions on the Unix socket listener and the loopback listener.

What remains is transport. The contract
([`plans/application-protocol-v1.md`](application-protocol-v1.md),
"Transport") requires the server to serve gRPC-Web:
`application/grpc-web+proto` for unary calls and
`application/grpc-web-text` for unary calls and server streaming.
grpc-swift-2 serves HTTP/2 only. It cannot serve gRPC-Web. Five conformance
scenarios wait on those framings. This plan builds the missing listener and
closes the five scenarios. It completes Phase 4.

## What exists today (2026-12-31)

All citations are against `main` at `30cec8c2`.

- **The application listener exists.**
  `ApplicationServerListener` (`Sources/WikiDaemonGRPC/ApplicationServerListener.swift:31`)
  serves plaintext HTTP/2 on a loopback TCP port. It mounts only
  `WikiApiServiceProvider` (`:142`). Port 0 lets the OS choose an ephemeral
  port. The configuration declares the contract's 4 MiB message bound
  (`:48`). The HTTP/2 transport default enforces that bound (`:137`).
  `wikid` starts the listener with `--serve-application-api` and
  `--application-api-port` (progress note 2026-12-26T200500Z).
- **The proxy admission exists.** `TrustedProxyAuthenticator`
  (`Sources/WikiDaemonGRPC/TrustedProxyAuthenticator.swift:29`) requires
  the proxy credential in `x-wiki-proxy-credential` and the caller assertion
  in `x-wiki-proxy-caller`. The key names are configuration (`:50`). The
  comparison reads every byte of the longer input. It does not exit early
  on a mismatch (`:128`). A missing, wrong, or duplicated value fails
  admission. `WikiApiServiceProvider` turns a failed admission into one
  typed `ErrorDetail`, and the failures look alike on the wire.
- **D10 is proven.** `SessionAuthorizer`
  (`Sources/WikiDaemonGRPC/SessionAuthorizer.swift:15`) is the one
  authorization check both services run. Its validator and its whole-request
  admission return `DaemonSessionStore.SessionContext` (`:20`, `:27`). The
  trusted-proxy mount replaces the admission with the authenticator's
  two-key decision (`:45`). `WikiApiAuthorizationTests`
  (`Tests/WikiFSTests/WikiApiAuthorizationTests.swift`) runs the same
  assertions on both listeners.
- **The principal is derived per transport.** The admission coordinator
  selects the local account name for the socket and the asserted login for
  the proxy (`Sources/wikid/DaemonGRPCAdmissionCoordinator.swift:221`), and
  it passes `SessionContext` into the enqueue and read handlers
  (`:203`).
- **Job streams are proxy-safe already.** `WikiApiJobEventHub`
  (`Sources/WikiDaemonGRPC/WikiApiJobEventHub.swift:35`) registers each
  stream under a per-stream UUID inside one wiki (`:286`). Each stream
  carries the caller login (`:71`). `streamCount(callerLogin:wikiID:)`
  (`:336`) counts one caller's streams.
- **The jobs seam still takes the shared context type.** Every
  `WikiApiJobs` operation takes a `DaemonSessionStore.SessionContext`
  (`Sources/WikiDaemonGRPC/WikiApiJobs.swift:438` onward). The production
  wiring passes `SessionContext` into the queue and staged-payload
  handlers (`Sources/wikid/WikiApiJobOperations.swift:251`).
  `JobCaller` (`WikiApiJobs.swift:19`) already carries `login` and
  `connectionID`.
- **Upload sessions key on the caller.** `WikiApiUploadSessions`
  (`Sources/WikiDaemonGRPC/WikiApiUploadSessions.swift:73`) keys an upload
  by caller, wiki, and `upload_request_id` (`:83`). Every operation checks
  the caller again.
- **The contract fixes the wire rules.** Native clients use gRPC over
  HTTP/2. Browser and phone clients use gRPC-Web. Unary calls may use either
  framing. Server streaming always uses the text framing. No client or
  bidirectional streaming exists in the contract
  (`application-protocol-v1.md:98`). Errors carry one `ErrorDetail`. On
  gRPC-Web, the trailers are a text block in the last frame of the response
  body, or in the response headers for a trailers-only response (`:111`).
  A proxy or transport failure carries no detail (`:116`). The trusted
  proxy strips every client-supplied identity header and sets its own
  (`:118`).
- **Five scenarios wait.** The contract's conformance preamble
  (`application-protocol-v1.md:772`) records 50 of 55 scenarios covered.
  Scenarios 18, 26, 43, 44, and 46 wait for gRPC-Web, a browser, or a proxy.
- **No gRPC-Web machinery exists.** A repository sweep on 2026-12-31 found
  no gRPC-Web server code, no dependency that serves it, and no CORS
  handling. The listener must be built.
- **The test harness pattern exists.** The conformance suites are Swift
  Testing suites, marked `.serialized` with a time limit, and driven through
  the daemon's real socket
  (`Tests/WikiFSAppTests/WikiApiConformanceListingTests.swift:24`). Each
  test title carries its scenario's unit tag.
- **CI names every live-server suite.** The serialized "WikiApi socket
  suites" step lists each suite in its filter
  (`.github/workflows/ci.yml:220`). A new suite must join that list, or CI
  will not run it.

## Decisions

Each decision holds until a later plan changes it here.

**P1. The gRPC-Web listener runs inside `wikid`.** It starts only with
`--grpc-web-port <n>`, and that flag requires `--serve-application-api`. It
is off by default, so daemon behavior does not change. A separate binary
matches the deployment shape, but one process keeps the listener testable
in-process and keeps the binary count unchanged. The TLS-terminating edge
proxy stays a deployment concern.

**P2. The gRPC-Web listener is the trusted proxy.** It holds the proxy
credential. It strips every client-supplied identity header. It asserts the
caller's login to the application listener. It forwards every call over the
real loopback TCP socket, so the real `TrustedProxyAuthenticator` admits it.
The listener adds no authorization code. It duplicates none. D10 stays true.

**P3. The gRPC-Web listener authenticates each caller with a per-caller
credential.** A configuration map binds each login to one secret. The
configuration rejects an ambiguous map, one secret bound to two logins, at
startup. The caller presents the secret in one header. The listener compares
every byte of the longer secret. It does not exit early on a mismatch. It
strips the secret and asserts the login. A missing, wrong, or duplicated
secret fails admission with one typed `ErrorDetail`. The tests assert the
same public status and detail for every rejection. They do not promise
indistinguishable latency. Production identity, such as TLS client
certificates or single sign-on, is a deployment concern. This map is the
smallest honest mechanism the five scenarios need, because scenario 18
submits as a phone caller and reads as a browser caller.

**P4. The reference client plays the browser in tests.** The reference
client is a Swift gRPC-Web client. It speaks the real framings over
HTTP/1.1: binary unary, text unary, and text server streaming. It decodes
`ErrorDetail` from a trailer block and from a trailers-only response. A real
headless browser is out of scope, because no client has shipped (decision
D8 of the plan of record). The scenarios assert wire behavior, and the
reference client exercises the wire exactly.

**P5. No `wiki.api.v1` seam keys on a constant caller field.** The
`wiki.api.v1` path resolves one admitted caller at the provider boundary.
The socket path derives it from session admission: the local account login
and the real socket connection identifier. The proxy path derives it from
the assertion: the asserted login. The asserted login also serves as the
connection identifier, because the HTTP/2 transport exposes no
per-connection identifier to the service layer. This is the connection
scope the previous stand-in context carried. Receipts, uploads, and stream
ownership key on the caller login. Staging cleanup keys on the connection
identifier, as it does today. The app–daemon service keeps its own
`SessionContext` and does not change.

## The five waiting scenarios

The scenario text is the contract's
(`application-protocol-v1.md:794`, `:802`, `:819`, `:820`, `:822`).

| Tag | Scenario | Required observation |
| --- | --- | --- |
| U18 | Close the Mac, reboot the server, submit from a phone, read from a browser | The converted output and the wiki changes are found without copying an ID. |
| U26 | Decode an error on gRPC and on gRPC-Web | Both carry the same `ErrorDetail`. |
| U43 | Consume a streamed job hint and the final status in a browser | One decoded `JobEvent`, then the end of the stream. |
| U44 | Unary error in binary and in text gRPC-Web | The same `ErrorDetail` decodes from the trailer block of both. |
| U46 | A unary call fails before any message | A trailers-only response that carries the same detail. |

## Implementation steps

### Step 1 — The admitted caller

1. Define the admitted caller at the `WikiApiServiceProvider` boundary.
   Start from `JobCaller` (`WikiApiJobs.swift:19`). Keep `login` and the
   transport connection identifier as its fields.
2. Change `SessionAuthorizer` to resolve the admitted caller. The validator
   and the whole-request admission return the admitted caller instead of
   `SessionContext`. The trusted-proxy init wraps
   `TrustedProxyAuthenticator`, which returns the asserted login and stops
   minting `SessionContext` (`TrustedProxyAuthenticator.swift:91`). The
   socket init wraps `DaemonSessionStore.validate` and keeps the real
   connection identifier and the local account login.
3. Migrate every `wiki.api.v1` seam that takes `SessionContext`: the
   `WikiApiJobs` closure properties and initializer, the production
   operations wiring (`Sources/wikid/WikiApiJobOperations.swift:251`), the
   read adapters, and the coordinator's enqueue and read handlers
   (`Sources/wikid/DaemonGRPCAdmissionCoordinator.swift:203`).
4. Keep the transport-neutral caller parameters below the app–daemon
   handlers. Staging cleanup keys on the connection identifier. Upload and
   receipt ownership keys on the login. Do not mint another stand-in
   `SessionContext`.
5. Migrate the test fixtures. `WikiApiAuthorizationTests` keeps its
   assertions and runs on both listeners through the new resolver.
6. Audit every seam after the migration. Confirm receipts, uploads, and
   stream ownership key on the login.
7. Add a coexistence test. Two proxy callers open uploads, submit jobs, and
   watch streams at the same time. Their receipts, uploads, and streams stay
   distinct. `WikiApiJobEventHub.streamCount(callerLogin:wikiID:)`
   (`WikiApiJobEventHub.swift:336`) asserts the stream half.

### Step 2 — The framing codec

1. Add a codec with no I/O in `Sources/WikiDaemonGRPC/`. It encodes and
   decodes gRPC-Web frames: one flag byte, a 4-byte big-endian length, then
   the payload. `0x00` marks a data frame. `0x80` marks a trailers frame.
2. The codec works incrementally. It accepts body chunks as they arrive and
   emits frames as they complete. It never buffers a whole body to translate
   one frame. The base64 translation is incremental in both directions.
3. The codec parses a trailers block field by field. `grpc-status` holds
   the status code. `grpc-message` holds the percent-encoded message. The
   client percent-decodes it. `grpc-status-details-bin` holds the
   base64-encoded detail bytes. The client base64-decodes them.
4. The codec produces a trailers-only response. It places the same trailer
   fields in HTTP response headers.
5. The codec bounds each frame payload before it allocates. Unary bodies
   account for the 5-byte frame header and the base64 padding of the text
   framing. A long-lived watch stream carries no cumulative byte bound.
6. Cover the codec with unit tests. Test against hand-written known wire
   vectors, not only round-trips. Deliver split and padded chunks. Cover
   base64 padding edges.

### Step 3 — The gRPC-Web listener

1. Add `Sources/WikiDaemonGRPC/GRPCWebListener.swift`. Declare `swift-nio`
   as a direct package dependency, from 2.96.0. Attach `NIOHTTP1`,
   `NIOPosix`, and `NIOCore` to `WikiDaemonGRPC`. `Package.resolved` holds
   2.101.3 today. The transport requires 2.96.0 or later. Do not pin an
   exact version.
2. The listener serves HTTP/1.1 on a loopback TCP port. Its lifecycle
   mirrors `ApplicationServerListener`: `start()` once,
   `waitUntilServing(timeout:)`, `listeningPort()`, and an idempotent
   `stop()`. It starts after the application listener reports readiness,
   including the ephemeral-port case. It stops before the application
   listener stops.
3. The listener accepts `POST /wiki.api.v1.WikiApi/<Method>`. It accepts
   `application/grpc-web+proto` and `application/grpc-web-text`. It rejects
   any other content type with the typed failure. It rejects a
   binary-framed `WatchJobs` explicitly, because streaming always uses
   the text framing.
4. The listener validates the caller credential (P3) before it reads the
   body.
5. It forwards each call with the generated `WikiApi` client
   (`WikiAPIGRPC`, `service.grpc.swift`) over a loopback connection to the
   application listener. It uses the response handlers, not the unary
   default, so it forwards the endpoint status and metadata with the rich
   status bytes. It sets the proxy credential and the asserted login as
   metadata. It strips every client-supplied identity header first
   (contract `:118`). It performs exactly one base64 pass over the body in
   the text framing.
6. It consumes stream parts inside the response handler. It propagates
   writer backpressure. It cancels the upstream call when the HTTP client
   disconnects.
7. **Response forms.** The listener commits its HTTP response headers when
   the upstream response headers arrive.
   - A failure the listener knows before the upstream commits response
     headers answers trailers-only. The listener places `grpc-status`,
     `grpc-message`, and `grpc-status-details-bin` in its response headers.
     No body follows.
   - A failure after the upstream commits response headers answers with
     the body trailer block. Unary replies return one data frame and one
     trailers frame. Streaming replies return data frames as they arrive,
     then the trailers frame.
   - The response framing matches the request framing for unary calls.
     Streaming replies always use the text framing.
8. The listener classifies its own rejections as transport failures: wrong
   caller credential, unknown method, unsupported content type, and upstream
   connect failure. They carry no `ErrorDetail` (contract `:116`).
9. The implementation determines which typed failures the application
   listener answers before it commits response headers. The U44 and U46
   fixtures pick one failure of each form. If one form is unreachable, the
   listener gains an explicit rule that produces it, and this plan records
   the mechanism.
10. The listener enforces the 4 MiB bound on the encoded message. The text
    framing inflates the HTTP body by four thirds. Bound the unary body too.

### Step 4 — `wikid` wiring

1. Add the `--grpc-web-port <n>` flag. It requires
   `--serve-application-api`. An invalid combination fails at startup with
   a typed error. The listener is off without the flag.
2. The listener reuses the proxy credential source
   (`WIKID_APPLICATION_API_PROXY_CREDENTIAL` or `_FILE`).
3. The caller credential map loads from a file named by
   `--grpc-web-callers <path>` or `WIKID_GRPC_WEB_CALLERS_FILE`. One line
   binds one login to one secret. The flag help documents the format. An
   ambiguous map fails startup.
4. Test the flags. A run without the new flags behaves exactly as today.
   Invalid combinations fail with the typed error.

### Step 5 — The reference client

1. Add a Swift gRPC-Web client for tests. It speaks HTTP/1.1. It uses a
   streaming `URLSession` API, not a data task that waits for the whole
   body. It performs binary unary calls, text unary calls, and text
   server-streaming calls.
2. It decodes `ErrorDetail` from a trailer block and from a trailers-only
   response. It registers `ErrorDetail` with its `Any` resolver.
3. It carries the caller credential and sends it in the tier-facing header.

### Step 6 — The five scenario tests

1. Add `Tests/WikiFSAppTests/WikiApiConformanceWebTests.swift`. Follow the
   harness pattern: `.serialized`, a time limit, the real daemon shape
   in-process, and unit tags in the test titles.
2. Start the application listener and the gRPC-Web listener on ephemeral
   ports in the fixture.
3. **U18.** Build a durable two-phase fixture. Phase one runs the server
   with one wiki. Bring the server down. Phase two reopens the durable
   server state. The phone caller submits a document through the binary
   framing, with an upload. The browser caller lists jobs and reads pages
   through the text framing. The browser caller finds the converted output
   and the wiki changes by listing, then fetches the real content. No ID
   is copied between callers.
4. **U26.** Trigger one typed failure. Decode the `ErrorDetail` from native
   gRPC and from gRPC-Web. Both carry the same detail.
5. **U43.** A browser caller watches a job through the text framing. The
   test issues one controlled job change, so the stream delivers one
   `JobEvent`. The test then ends the upstream watch through a server-side
   path, not by dropping the HTTP connection. The stream delivers the
   final status in the trailers frame, then the body ends.
6. **U43 follow-up.** Add a late-error case through the listener. A stream
   delivers one message, then a typed failure. This keeps the
   message-then-fail semantics of the already-covered U45 honest through
   the new transport.
7. **U44.** Trigger one typed unary failure that answers with the body
   trailer block. Decode the `ErrorDetail` from the binary framing and
   from the text framing. Both trailer blocks carry the same detail. The
   test asserts the raw shape: response headers without status, then a
   body trailers frame.
8. **U46.** Trigger one typed unary failure that answers trailers-only.
   The response headers carry `grpc-status` and the same detail. No body
   follows. The test asserts the raw shape.
9. Add the new suite to CI. Extend the serialized "WikiApi socket suites"
   filter (`.github/workflows/ci.yml:220`) with
   `WikiApiConformanceWebTests`. The opt-in runner's `--expect` argument
   fails the step when the suite is missing, so CI proves discovery.

### Step 7 — Records

Records that land with this plan's pull request:

1. This plan's row in `PLAN.md`.
2. The progress note. It follows the template that
   `DocumentationContractTests.progressEntriesFollowTemplate` enforces.

Records that land with the implementation:

3. Update the contract's conformance preamble
   (`application-protocol-v1.md:772`): all 55 scenarios have a passing
   real-path test. Name the five new tests. Record the actual CI result in
   the same change, before the preamble claims 55 of 55.
4. Write the implementation progress note with the real gate results.
5. Run a post-implementation review against this plan. Fix or rebut every
   finding before the pull request that marks 55 of 55.

## Test plan

| Layer | Test |
| --- | --- |
| Codec | Known wire vectors, split and padded chunks, trailer parsing, trailers-only production, base64 edges. |
| Listener | Caller credential failures answer the same public status and detail. Content-type rejection. Binary `WatchJobs` rejection. The 4 MiB bound. Unary and streaming forwarding. Identity header stripping. Flag combinations and shutdown order. |
| Coexistence | Two proxy callers keep distinct uploads, receipts, and streams. |
| Conformance | U18, U26, U43, U44, U46 through the real gRPC-Web listener and the real application listener. |
| Regression | `make test`. `WikiApiAuthorizationTests` unchanged on both listeners. The socket conformance suites unchanged. CI runs the new suite through the serialized step. |

Memory protocol: run one compile or test at a time. Gate on `memory_pressure`
free percentage at or above 40. Build with `-j 2`.

## Acceptance criteria

- **AC.1** The contract's conformance preamble states that all 55 scenarios
  have a passing real-path test, names the five tests, and lands with the
  recorded CI result. Determined by review of the preamble change and by
  `DocumentationContractTests` passing.
- **AC.2** Each of the five scenarios passes through the real gRPC-Web
  listener and the real application listener. Determined by the five tests
  in `WikiApiConformanceWebTests`, each titled with its unit tag, and by
  the CI serialized step running the suite.
- **AC.3** Two proxy callers coexist. Determined by the coexistence test:
  distinct uploads, receipts, and streams, asserted with
  `WikiApiJobEventHub.streamCount(callerLogin:wikiID:)`.
- **AC.4** D10 stays true. Determined by `WikiApiAuthorizationTests`
  passing on both listeners after the resolver migration, with its
  assertions unchanged.
- **AC.5** The daemon behavior does not change without the new flags.
  Determined by the flag tests and by `make build` and `make test` passing.

## Risks

- **gRPC-Web framing subtleties.** Base64 padding, trailers-only detection,
  and half-close semantics are easy to get wrong. The codec tests use
  hand-written wire vectors, so an encoder and decoder defect cannot hide
  behind a matching round-trip.
- **The response-form split.** U44 and U46 need one typed failure of each
  response form. The application listener's header timing decides which
  failures land where. Step 3 item 9 resolves this during implementation,
  and the plan records the mechanism.
- **The `swift-nio` dependency.** Declare it directly, from 2.96.0. The
  transport resolves 2.101.3 today. An exact pin would break resolution.
- **The seam change ripples.** Step 1 changes the authorization and jobs
  seams. Migrate the authorization tests in the same change, so D10 proof
  never lapses.
- **Scenario U18 needs a durable restart in-process.** The harness must
  tear down and rebuild the server components over real durable state,
  the way the restart scenarios in the 2026-12-29 conformance run do on the
  socket.
- **CORS headers are absent.** The listener sends none. A real browser
  cannot call it until a later change adds them. That change lands with
  the first browser client, not here.

## Non-goals

- TLS termination and the deployment edge proxy.
- CORS response headers.
- A real browser or phone client (D8 of the plan of record).
- Public search, editing, or chat. Those are Phase 5 territory.
- Any schema or wire change. The listener is transport only.
