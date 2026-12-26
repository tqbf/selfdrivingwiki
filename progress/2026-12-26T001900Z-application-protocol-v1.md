---
timestamp: 2026-12-26T001900Z
title: Application protocol v1 contract
branch: feature/application-protocol-v1
status: complete
---

# Application protocol v1 contract

## Progress

The client-facing application protocol `wiki.api.v1` is now a Buf-gated
Protobuf package under `Protocol/wiki-api/`, with the contract document at
[`plans/application-protocol-v1.md`](../plans/application-protocol-v1.md).
This change delivers the interface only: no server behavior, no Rust, and
no change to the private app-daemon protocol `wikid.appdaemon.v1`.

The schema has seven files: shared identifiers and content references
(`common.proto`), job change events (`events.proto`), capabilities, wikis,
sources, pages, and reads (`wiki.proto`), upload sessions (`upload.proto`),
the job model with submissions, job operations, and conflict resolution
(`job.proto`), typed error reasons and details (`error.proto`), and the
19-operation `WikiApi` service (`service.proto`). Generated Swift is
messages only (no service codegen), committed under
`Protocol/wiki-api/generated/swift/`, and carried by a new SwiftPM target
`WikiAPIContract` that depends on `SwiftProtobuf` alone. The baseline
records both `image.binpb` and a plain FileDescriptorSet `image.json`.

`scripts/app-daemon-proto.sh` selects the schema module with
`PROTO_MODULE` (`app-daemon` default, `wiki-api`), resolving every
module-specific value in one place. The check pipeline is module-neutral:
Swift drift, descriptor drift (wiki-api), Buf lint, the breaking check
against the committed baseline, and three schema-edit controls — unchanged
and additive copies must pass, and a breaking copy must be rejected with
output naming the edited message and field (`GetCapabilitiesReply.contract_version`
for wiki-api, `WikiDescriptor.home_page_id` for app-daemon). Each control
edit asserts its target line occurs exactly once and that exactly one line
changed. The pinned toolchain and its lock stay shared with app-daemon.
New make targets: `generate-wiki-api-proto`, `check-wiki-api-proto`,
`update-wiki-api-proto-baseline`. CI runs `make check-wiki-api-proto`
after the app-daemon gate in the required `swift` job.

The contract settles the interface decisions a server needs: every list is
paged with opaque cursors; content out is never inline (`ReadContent`
only); uploads write by offset with digest-verified sealing; one
`SubmitJob` covers both intents with replayable caller+wiki+`SubmissionId`
keys; a merge conflict enters `AWAITING_INPUT` (not a failure), resolves
per target against an opaque revision token, and the last resolution
republishes without a new agent run; `NEEDS_REVIEW` stays separate for
unprovable outcomes; and the restart-recovery table fixes what each
recorded state means. Identity is outside the protocol: no request carries
a caller field, verified by a recursive descriptor walk in the tests.

`WikiAPIContractTests` ("Wiki API contract", 11 tests in `Tests/WikiFSTests/`)
pins the surface to the committed descriptor: the 19 methods with exact
input/output types and streaming flags, all eight enums with members and
numbers, the shape of the key messages including the pinned field numbers,
the no-caller-identity walk, eight descriptor mutations that the checker
must reject, generated-message round trips, the shared `swift_prefix`,
operation coverage and scenario-row coverage of the contract document, the
PLAN.md link, and the CI wiring of the new gate (including four altered
workflow copies that must fail). The suite is `#if os(macOS)`-wrapped and
joins the `WikiFSCoreTests` target's macOS-conditional edges, so CI's main
Swift step picks it up without a `SKIP` entry.

## Verification

`make check-app-daemon-proto` passed (drift, lint, breaking, controls:
unchanged and additive pass; breaking rejected naming
`WikiDescriptor.home_page_id`), as did the explicit
`PROTO_MODULE=app-daemon scripts/app-daemon-proto.sh check`. An unknown
module (`PROTO_MODULE=other`) fails with a module error and exit 1.

`make check-wiki-api-proto` passed (Swift drift, descriptor drift, lint,
breaking, controls: unchanged and additive pass; breaking rejected naming
`GetCapabilitiesReply.contract_version`). `make -j2 check-app-daemon-proto
check-wiki-api-proto` passed with both gates green; no temporary check
root remained under `tmp/` after any run.

`swift test --filter WikiAPIContractTests` passed: 11 tests in the
"Wiki API contract" suite, no issues. `swift build --target WikiAPIContract`
passed. On macOS after `make prompts version`, bare `swift build` passed
and bare `swift test` ran the full suite to completion with every test
passing (exit 0). `make build` built and signed the app, and `make test`
passed the full suite.
