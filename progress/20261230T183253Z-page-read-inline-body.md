---
timestamp: 2026-12-30T183253Z
title: Page reads and renderer inputs over the gRPC store
branch: bugfix/page-read-unknown-error
status: done
---

# Page reads and renderer inputs over the gRPC store

## Progress

After the store cutover, pages opened blank and renderers fell back to source.

Blank pages: the `wiki.api.v1` read returns the body inline, and its reply handle id is
the head VERSION id, never a staged payload. The lazy gRPC store transport took only `.reply`
and dropped the body, so `getPage` read a handle the daemon never staged, and grpc-swift
mapped it to `.unknown`. The new `sendWithPageBody(_:)` requirement carries the body.

Renderer fallback (Mermaid, Excalidraw, JSON Canvas, SVG): the wire rejects inline artifacts,
so `rendererInputByteCount` failed for `.inlineArtifact` inputs. The store answers that case
locally from `artifact.bytes.count`. The `wire` catch-all maps unhandled handler errors to
`AppDaemonFailure(code: .storeUnexpected)` and logs them.

A regression followed the transport fix: `GRPCStoreTransport.send` called the one-argument
`sendWithPageBody`, which bound to the protocol default and recursed into `send`. A debugger
stack on a 255 GB test helper showed the loop. An exact-arity method breaks the cycle.

Open machine note: `make test` wedges because LaunchServices is degraded on this machine.

## Verification

- Live: the operator opened Testbed wiki pages with this build. The renderer fix has a test,
  and its live check follows the next `make run`.
- Gates on `ec330159`: `make build`, the opt-in test build, the CI socket split (13 suites,
  66 and 63 tests), and both proto checks pass.
- `GRPCStoreDispatchTests` passes 22 tests. `RemoteWikiStoreTests` runs 28 tests with the one
  known pre-existing failure `pendingAndRemovedRequirementsRejectTyped` (on main too).
- Independent review approved with no findings.
- CI's `swift` job owns the `make test` gate (machine note above).
