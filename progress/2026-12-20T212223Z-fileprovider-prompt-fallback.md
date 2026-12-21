---
timestamp: 2026-12-20T21:22:23Z
title: File Provider prompt fallback
branch: fix/fileprovider-prompt-fallback
status: complete
---

# File Provider prompt fallback

## Progress

The File Provider uses the system prompt to project `CLAUDE.md` and `AGENTS.md`. Prompt loading now finds the embedded module bundle without the trapping SwiftPM accessor. The loader logs failures, returns a placeholder, and retries until it can cache real prompt text. The build rejects an extension that lacks the embedded system prompt.

## Verification

- `make build` passed and produced a signed extension.
- `make test` passed, including four prompt loader regression tests.
- Both extension copies of `system-prompt-default.md` matched the canonical source byte for byte.
