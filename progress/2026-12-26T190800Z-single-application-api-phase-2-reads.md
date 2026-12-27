---
timestamp: 2026-12-26T190800Z
title: One application API Phase 2 — WikiApi reads on the daemon socket
branch: feature/single-api-wiki-api-provider
status: implemented
---

# One application API Phase 2 — WikiApi reads on the daemon socket

## Progress

Phase 2, items 2 and 3 of [`plans/single-application-api.md`](../plans/single-application-api.md) serve the `wiki.api.v1` reads on the daemon's Unix socket.

`WikiApiServiceProvider` in `Sources/WikiDaemonGRPC/WikiApiServiceProvider.swift` is one component that does not know which process runs it. It takes its store read seams and its principal supplier through its initializer. It serves `GetCapabilities`, `ListWikis`, `GetSource`, `GetPage`, `ListPages`, and `ReadContent`. The other 13 operations answer `UNIMPLEMENTED` with a typed `ErrorDetail` until the upload and job operations land. On the socket, the principal is the local account that runs the daemon and carries no display name (decision D9).

`SessionAuthorizer` in `Sources/WikiDaemonGRPC/SessionAuthorizer.swift` is the one authorization check for both services (decision D10). The app–daemon provider and every `WikiApi` handler go through it. A missing or invalid bearer fails `UNAUTHENTICATED` with a typed `ErrorDetail`. `DaemonGRPCListener.start()` passes both providers to `GRPCServer`. The socket-only transport did not change.

Every failure carries exactly one `wiki.api.v1` `ErrorDetail` (decision D6). An unknown wiki, page, or source answers `NOT_FOUND`. `ReadContent` rejects a zero limit with `INVALID_ARGUMENT` and a limit over 2 MiB with `RESOURCE_EXHAUSTED`. The `WikiDaemonGRPC` target in `Package.swift` gains dependencies on `WikiAPIContract` and `WikiAPIGRPC`, which the generated protocol needs to link.

## Verification

`WikiApiSocketTests` in `Tests/WikiFSTests/WikiApiSocketTests.swift` runs 11 tests against a live Unix socket with bounded waits: the socket principal, the registry, a fixture page, page rows, a source, content bytes, the missing-bearer failure, the same authorization on both services, unknown resources, the content bounds, and a not-yet-served operation.

`swift test --filter 'WikiApiSocketTests|AppDaemonProtoCoverageTests'` passes 16 tests in 2 suites. `make build` and `make test` pass.
