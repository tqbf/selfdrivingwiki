---
timestamp: 2026-12-28T042000Z
title: One application API — the app's event streams move off XPC onto gRPC
branch: feature/single-api-xpc-events
status: implemented
---

# One application API — the app's event streams move off XPC onto gRPC

## Progress

This slice of [`plans/single-application-api.md`](../plans/single-application-api.md) closes the event part of the XPC gap. Every event stream between the app and its daemon now rides the gRPC `SubscribeEvents` stream. No app code registers an XPC event sink.

**Queue and chat event families on gRPC.** `Protocol/app-daemon/proto/wikid/appdaemon/v1/events.proto` gains `EVENT_FAMILY_QUEUE = 18` and `EVENT_FAMILY_CHAT = 19`, and `DaemonEvent` gains the arms `QueueEvent queue = 5` and `ChatEvent chat = 6`. The reserved range 2 to 16 stays reserved, and 20 to 50 is now reserved too. `QueueEvent` mirrors the XPC envelope field for field: the kind, the item id, the error, log and debug URLs, the queue kind and run state, the pending permission, and the structured payloads as JSON bytes with the same encodings the envelope ships. `ChatEvent` carries the chat id and the versioned sync update. The daemon serves both families from the same sources that feed the XPC firehose. Each family has its own sequence counter.

**The app consumes gRPC.** `GRPCQueueEventFeed` in `Sources/WikiCtlCore/GRPCQueueEventFeed.swift` consumes the queue and chat families with a bounded reconnect backoff, and it re-admits the session after a stream rejection. `DaemonQueueEventSink` attaches to that feed. `DaemonStoreEventRouter` consumes the registry family through `startRegistryEvents`. Its store leg is unchanged: store-commit events already rode the gRPC store stream. The two `registerEventSink` call sites are gone.

**The completion wait.** `waitForCompletion` in `GRPCQueueEngineProxy` subscribes to the sink before it reads the snapshot, so a fast completion cannot be missed. It maps terminal events the way the XPC path did, keeps the 30-second bound, and propagates cancellation. Its callers did not change.

**Rust peer and corpus.** The Rust conformance peer serves and verifies the three non-store families in both roles. The corpus gains a queue-completed case and a chat sync-update case.

## Verification

`AppDaemonEventFamiliesTests` runs 6 tests against live sockets: lifecycle parity with the XPC envelope fixtures, chat demultiplexing, a registry reload, the wait payload with timeout and cancellation, and survival across a re-subscribe. The suite is registered in both lines of the CI workflow.

`make build`, `make test`, `WIKIFS_APP_TESTS=1 swift build --build-tests`, the serialized socket split, `make check-app-daemon-proto`, and `make app-daemon-interop` pass. The hosted speech pipeline, queue store, and chat coordinator suites pass.

An independent verifier later confirmed the combined result against a standard fixed before the work started: the queue lifecycle reaches the sink through gRPC with the same events the XPC envelope fixtures carry, the wait honors its timeout and cancellation, and a re-subscribed stream still delivers later events.
