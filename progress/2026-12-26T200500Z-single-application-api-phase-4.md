---
timestamp: 2026-12-26T200500Z
title: One application API Phase 4 — the application server behind the trusted proxy
branch: feature/single-api-application-server
status: implemented
---

# One application API Phase 4 — the application server behind the trusted proxy

## Progress

Phase 4 of [`plans/single-application-api.md`](../plans/single-application-api.md) mounts the same `WikiApiServiceProvider` on a second listener behind the trusted proxy. Decision D10 holds: both listeners run the same authorization code and the same tests.

`ApplicationServerListener` in `Sources/WikiDaemonGRPC/ApplicationServerListener.swift` serves plaintext HTTP/2 on a TCP socket bound to loopback. It mounts only `WikiApi`, never the app–daemon service. The daemon starts it with `--serve-application-api` and `--application-api-port <n>`. The proxy's shared credential comes from `WIKID_APPLICATION_API_PROXY_CREDENTIAL` or `WIKID_APPLICATION_API_PROXY_CREDENTIAL_FILE`, never from a command-line argument. The listener is off by default, so the daemon behavior does not change.

`TrustedProxyAuthenticator` in `Sources/WikiDaemonGRPC/TrustedProxyAuthenticator.swift` requires the shared credential in `x-wiki-proxy-credential` and the proxy's identity assertion in `x-wiki-proxy-caller`. Both key names are configuration with these defaults. The credential comparison runs in constant time. A missing or wrong credential, or a missing, empty, or duplicated assertion, fails `UNAUTHENTICATED` with exactly one typed `ErrorDetail`, and the failures are indistinguishable on the wire. The TLS-terminating proxy in front is a deployment concern. This change does not build it.

The principal now flows per request. The provider's principal seam takes the authenticated context of the call. The socket mount yields the local account with no display name (decision D9). The proxy mount yields the asserted login. `GetCapabilities` echoes the right one on each listener.

`SessionAuthorizer` gained an admission initializer, so both transports feed one access check. `WikiApiAuthorizationTests` in `Tests/WikiFSTests/WikiApiAuthorizationTests.swift` is written once and parameterized over the socket listener and the loopback listener. A read that names a resource from another wiki answers `NOT_FOUND` on both listeners.

## Known gaps

- grpc-swift-2 cannot serve gRPC-Web. The listener serves native HTTP/2 only. A gRPC-Web tier needs a translating proxy in front of the loopback listener, which matches the trusted-proxy model.
- A proxy-admitted call reuses `DaemonSessionStore.SessionContext`: the asserted login is stored in `connectionID` and a constant label in `credentialHex`. This is harmless while `WikiApi` serves no stream. Before `WatchJobs` streams on the proxy listener, give the authenticated caller a dedicated context type, because stream registration keys on `credentialHex`.

## Verification

`ApplicationServerProxyTests` covers a valid credential with an assertion, a missing credential, a wrong credential, a missing assertion, custom metadata keys, and a mismatched seam reply. `WikiApiAuthorizationTests` runs the same assertions on both listeners. `swift test --filter 'WikiApiSocketTests|ApplicationServer|Authorization'` passes 41 tests in 8 suites. `make build` and `make test` pass.
