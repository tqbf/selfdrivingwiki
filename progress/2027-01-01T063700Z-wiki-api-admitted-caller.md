---
timestamp: 2027-01-01T063700Z
title: The admitted caller at the wiki.api.v1 boundary
branch: feature/wiki-api-admitted-caller
status: ready-for-review
---

# The admitted caller at the wiki.api.v1 boundary

## Progress

Step 1 of `plans/application-server-grpc-web.md` is implemented: no `wiki.api.v1`
seam takes `DaemonSessionStore.SessionContext` any more. One admitted caller
(`WikiApiServiceProvider.JobCaller`: `login` + transport connection identifier)
is resolved per request at the provider boundary and every seam speaks it.

The resolver is the new `WikiApiAuthorizer` (`Sources/WikiDaemonGRPC/
WikiApiAuthorizer.swift`), mounted alongside — not inside — `SessionAuthorizer`
so the app–daemon service keeps its own `SessionContext` unchanged. The socket
shape wraps `DaemonSessionStore.validate` and carries the real socket
connection identifier with the local account login (D9); the trusted-proxy
shape wraps `TrustedProxyAuthenticator`, which now returns the asserted caller
and no longer mints a session context (the constant "trusted-proxy"
`credentialHex` is deleted with the minting methods). `SessionAuthorizer` keeps
only its store/validator semantics for `AppDaemonServiceProvider`; its
trusted-proxy init was used by no other caller and is removed.

Migrated seams: `WikiApiServiceProvider.Reads`/`Uploads`/`Jobs` closures, all
provider handlers and `WatchJobs`, `WikiApiJobEngine` and
`WikiApiJobOperations` (submit/cancel/retry/resolve/productionEngine/
stageAndCreateSource), the coordinator's `enqueueRequest` signature and read
wiring, and `main.swift`'s read adapters and enqueue closures. The one
SessionContext left in the wiki.api.v1 stack is `daemonScopeContext`
(`WikiApiJobOperations.swift`): the admitted caller re-expressed in the
app–daemon Handlers vocabulary at the boundary, carrying the caller's real
connection identifier; its credential field is empty and nothing below reads
it (stream registration — the only credentialHex consumer — is an
app–daemon-service-only path).

Seam ownership audit (seam → key):

| Seam | Keyed on | Evidence |
| --- | --- | --- |
| Submission receipts (`submissionReceipt`/`recordSubmissionReceipt`) | caller login (`CallerID`) | `WikiApiJobOperations.submit` |
| Submission dedupe key `wiki-api-<kind>/<login>/<wiki>/<submission>` | caller login | `submissionDedupeKey` |
| Retry receipts | caller login | `WikiApiJobOperations.retry` (`retryCaller`) |
| Upload sessions (`begin`/`write`/`finish`/`sealedBytes`) | caller login (foreign caller fails `REASON_UPLOAD_NOT_FOUND`) | `WikiApiUploadSessions.resolvedSession` |
| Watch stream ownership (`openStream(callerLogin:)`) | caller login | provider `watchJobs`; `streamCount(callerLogin:wikiID:)` |
| Daemon payload staging + store dispatch scope | connection identifier | `daemonScopeContext` → `storeOperationData(connectionID:)`; socket = real connection id, proxy = asserted login (unchanged from the previous stand-in) |
| Admission (`WikiApiAuthorizer`) | login + connection identifier, one per request | `WikiApiAuthorizer.swift` |

New coexistence test: `ApplicationServerProxyTests.twoProxyCallersCoexist`
("Two proxy callers coexist: distinct uploads, receipts, and streams") — two
asserted logins through the loopback listener use the SAME upload request id
and submission id; uploads stay distinct, one caller cannot seal the other's
upload, submissions produce two jobs, each `FindSubmission` sees only its own,
and both watch streams register with `streamCount(callerLogin:wikiID:) == 1`
each. Test fixtures migrated with assertions unchanged
(`WikiApiAuthorizationTests`, `WikiApiSocketTests`, `WikiApiJobSocketTests`,
`WikiApiUploadSocketTests`, `WikiApiSessionClientTests`, the conformance
suites, `QueueContentSubmissionTests`, `GRPCStoreDispatchTests`,
`AppDaemonAdmissionTests`, `AppDaemonEventFamiliesTests`); the
`CallerBox` caller-isolation knob now rides the resolver's `localLogin`
closure, which is what receipts actually key on.

## Verification

Memory-gated per protocol (`memory_pressure | grep percentage`, one compile at
a time, `-j 2`):

1. `swift build -j 2` — `Build complete! (35.55 sec)` (gate re-run after the
   last source fix: 69–71% free before each compile).
2. `swift test -j 2 --filter 'WikiApiAuthorizationTests|ApplicationServerProxyTests'`
   — `Test run with 11 tests in 2 suites passed after 0.141 seconds.` Both
   suites green: `Suite "Application server trusted proxy" passed`,
   `Suite "WikiApi authorization across listeners" passed`.
3. `swift test -j 2 --filter 'twoProxyCallersCoexist'` — `Test "Two proxy
   callers coexist: distinct uploads, receipts, and streams" passed after
   0.054 seconds.` (`Test run with 1 test in 1 suite passed`.)
4. `make test` (full suite) — `✓ tests pass`, exit 0.

Audit greps: no `"trusted-proxy"` literal anywhere in Sources or Tests; the
only `credentialHex` in the wiki.api.v1 stack is the documented empty-field
`daemonScopeContext` conversion; `git diff` on `AppDaemonServiceProvider.swift`
and `DaemonSessionStore.swift` is empty (the app–daemon service is unchanged).
