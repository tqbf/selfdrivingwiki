---
timestamp: 2026-12-28T041000Z
title: One application API — the extraction-queue controls move off XPC onto gRPC
branch: feature/single-api-xpc-queue-controls
status: implemented
---

# One application API — the extraction-queue controls move off XPC onto gRPC

## Progress

This slice of [`plans/single-application-api.md`](../plans/single-application-api.md) closes the queue-control part of the XPC gap. Four queue controls still rode XPC because the gRPC control requests could not name the extraction lane: `cancelAllInFlight`, `pauseQueue`, `resumeQueue`, and `haltQueue`. All four now ride gRPC for every lane.

**Schema (additive).** In `Protocol/app-daemon/proto/wikid/appdaemon/v1/queue.proto`, the `kind` field of `PauseQueueRequest`, `ResumeQueueRequest`, and `HaltQueueRequest` changes its type from `QueueKind` to the existing `QueueWorkKind` at the same field number, 1. The numeric values 0 to 2 are identical on the wire, and `QueueWorkKind` already names the extraction lane as 3. `CancelAllInFlightRequest` gains an optional wiki id. When it is present, the call cancels the running items of that wiki only. When it is absent, the call cancels every running item across all wikis and lanes, which is the scope the app's queue command and quit path rely on.

**Daemon and app.** The four handlers honor the extraction lane. `GRPCQueueEngineProxy` routes the four controls through `GRPCQueueCommandClient` for every lane. The proxy's public API did not change, and the Activity window's buttons drive the same methods.

## Verification

`GRPCQueueControlSocketTests` drives pause, resume, halt, and cancel-all through a live socket for the extraction lane and the other lanes. `QueueControlXPCSourceContractTests` proves, with comments stripped, that the four controls no longer reference the XPC workload client. The socket suite is registered in both lines of the CI workflow.

`make build`, `make test`, `WIKIFS_APP_TESTS=1 swift build --build-tests`, the serialized socket split, and `make check-app-daemon-proto` pass. The breaking check accepts the enum type change at field 1.
