---
timestamp: 2027-01-02T080000Z
title: Log entry wire mapping
branch: feature/log-entry-wire-mapping
status: complete
---

# Log entry wire mapping

## Progress

The app showed an empty Change Log for every wiki that had log rows. The
durable data was correct. `wikictl log` style reads worked through the
JSON-socket path.

PR #1490 wired `recentLogEntries` through the wikid daemon over gRPC, but
two mapping layers stayed as loud stubs:

- The daemon reply mapper threw "log entry kind mapping pending (step-3
  parity)" for every entry (`GRPCStoreMapping+ListMappers.swift`).
- The client bridge threw "Log entry mapping is deferred" for any non-empty
  reply (`GRPCStoreTransport+List.swift`).

`WikiStoreModel` coerces a failed read to an empty list, and
`ChangeLogDetailView` shows "No Log Entries" for empty data. The result: a
transport failure looked like an empty log.

This branch replaces both stubs with complete mappings. The entry id, the
timestamp, the kind (`ingest`, `query`, `lint`), the title, and the note map
across the wire. The proto schema already carried the `LogEntry.Kind` enum,
so no wire change was needed. The client bridge rejects an unspecified or
unknown kind and a missing id or timestamp, so the mapping stays loud and
never lossy.

The Change Log in the app populates again after this branch merges and the
app rebuilds. The `recentLogEntries` failure fallback in `WikiStoreModel`
still coerces a genuine transport failure to an empty list; that follow-up
is out of scope here.

## Verification

- `make build` passed.
- Two new parity tests passed:
  `recentLogEntriesMapAllKindsAndWrapperFields` (daemon direction) and
  `clientBridgeMapsAllLogEntryEnumsAndOptionalFields` (client direction),
  both in `GRPCStoreDispatchTests.swift`.
- `make test` passed.
- The pre-commit SwiftLint hook passed with zero violations.
