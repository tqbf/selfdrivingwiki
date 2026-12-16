---
timestamp: 2026-12-16T011500Z
title: Paired transport budget harness and first AC.6 run
branch: feature/grpc-paired-benchmark
status: in-progress
---

# Paired transport budget harness and first AC.6 run

## Progress

- The AC.6 paired benchmark gate is now real. `AppDaemonTransportBudgetTests` (opt-in app tier, display name `App-daemon transport budget`) measures cold connect, page open, search, and a queue round trip over both transports against one in-process daemon fixture, and writes JSON samples to `tmp/benchmark-app-daemon-grpc/`.
- `make benchmark-app-daemon-grpc` now runs the harness, compares against the XPC baseline with the approved budget — the greater of 1.25 times the XPC median or the XPC median plus its p95 minus p50 noise floor, floored at 1 ms — and fails with a per-operation breach report.
- The first recorded run FAILED the budget on three operations. The machine met the quiet condition (one-minute load 4 on 10 CPUs):
  - cold connect: gRPC 6.727 ms vs XPC 1.271 (budget 2.271)
  - page open: gRPC 2.257 ms vs XPC 0.266 (budget 1.266)
  - queue round trip: gRPC 2.886 ms vs XPC 0.767 (budget 1.767)
  - search: gRPC 1.437 ms vs XPC 0.440 (budget 1.440) — passed by 0.003 ms
- Structural caveat: the XPC leg is an in-process exporter, so it excludes Mach IPC and process launch, while the gRPC leg includes the Unix-socket transport and HTTP/2 framing. The deltas bound the per-call transport overhead gRPC adds in this fixture. They are not a production latency distribution: debug build, compact fixture, four cold samples.
- Cutover stays blocked on this gate. The owner decides whether to accept the measured overhead as product-tolerable, optimize the gRPC path first, or hold at the development switch.
- Optimization round (post-reboot rerun, quiet machine): the gRPC `getPage` reply now carries the page body inline, so the client skips the staged-handle chunk reassembly. Measured page open dropped from 2.257 ms to 1.230 ms and passes; search passes at 1.427 ms. The two remaining failures are structural in this fixture: cold connect (6.685 ms, budget 2.170) is three sequential session RPCs plus socket connect, and the queue round trip (2.794 ms, budget 1.775) is two RPCs — passing either requires protocol changes (a combined session-establishment RPC; a snapshot carried in the enqueue reply), not local tuning.

## Verification

- `make build` and `make lint` exited 0.
- The harness suite passed twice through the reconciled opt-in runner.
- `make benchmark-app-daemon-grpc` reached the comparison phase and failed with the three breaches above. `bash -n` on the script and the comparator's missing-samples error path were also checked.
- `git diff --check` was clean.
- Optimization round: `make build`, `make test`, `make lint`, and the `GRPCStoreDispatchTests` opt-in run all exited 0 on the optimized tree, and `make benchmark-app-daemon-grpc` was rerun first-hand with the numbers above (page open and search pass; cold connect and queue round trip fail at their structural floors).

## Known limits

- Cold means a new client session, not a daemon restart or flushed caches.
- Unmeasured warmup iterations and alternating transport order reduce first-use and order bias; they do not remove them.
- Search measures a warm RPC, not per-search admission.
