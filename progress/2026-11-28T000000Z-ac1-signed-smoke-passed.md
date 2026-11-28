---
timestamp: 2026-11-28T00:00:00Z
title: "AC.1 signed smoke passed — gRPC cold-launch flow verified"
branch: "main"
status: "ac1-evidence-recorded"
---

# AC.1 signed smoke passed — gRPC cold-launch flow verified

## Progress

- The operator ran `make test-signed-app-daemon-grpc` on their Mac and
  confirmed: "everything came up and seemed to work fine."
- The signed cold-launch flow drove: XPC admission → gRPC session →
  ListWikis → live registry event → verified daemon stop → reconnect to
  a new daemon instance. TCP audits passed (no daemon TCP listeners).
- This is the AC.1 acceptance evidence required by
  `plans/app-daemon-wire-contract.md` before family migration.

## Verification

- `make test-signed-app-daemon-grpc` exit 0 (operator-confirmed).
- Both PRs #1487 and #1488 merged into `main`.
