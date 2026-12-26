---
timestamp: 2026-12-26T183500Z
title: One application API Phase 2 — WikiApi service stubs in a separate target
branch: feature/single-api-wiki-api-stubs
status: implemented
---

# One application API Phase 2 — WikiApi service stubs in a separate target

## Progress

Phase 2, item 1 of [`plans/single-application-api.md`](../plans/single-application-api.md) generates the service stubs for `PROTO_MODULE=wiki-api` into a separate SwiftPM target. `WikiAPIContract` stays messages-only.

`run_codegen` in `scripts/app-daemon-proto.sh` runs a second protoc invocation for the `wiki-api` arm with the pinned `protoc-gen-grpc-swift-2`. The invocation feeds `service.proto` alone, so no empty stub files land beside the messages. It passes `ExtraModuleImports=WikiAPIContract`, because the pinned plugin assumes that messages and stubs share one Swift module and the messages live in `WikiAPIContract`. The generated `Protocol/wiki-api/generated/swift/wiki/api/v1/service.grpc.swift` declares the `WikiAPIWikiApi` namespace with 19 method descriptors.

The new target `WikiAPIGRPC` in `Package.swift` holds only the generated stub and depends on `WikiAPIContract`, `GRPCCore`, and `GRPCProtobuf`. `WikiAPIContract` keeps its dependencies and its contents.

`make generate-wiki-api-proto` regenerates the module. `make check-wiki-api-proto` fails when a schema edit lands without regeneration. `Protocol/wiki-api/README.md` and `plans/application-protocol-v1.md` describe the new layout.

## Verification

`WikiAPIContractTests` gains three tests. `serviceStubDeclaresExactlyTheSchemaOperations` compares the generated method descriptors with the `rpc` declarations in `service.proto`. `generatedStubTreeHoldsExactlyOneServiceFile` checks the generated tree. `wikiAPIContractTargetHasNoGRPCDependency` reads the target block in `Package.swift`.

`swift test --filter 'WikiAPIContractTests|AppDaemonProtoCoverageTests'` passes 19 tests in 2 suites. `make check-app-daemon-proto` and `make check-wiki-api-proto` pass. A SHA-256 comparison proved that every previously committed generated file is unchanged. `make build` and `make test` pass.
