#!/usr/bin/env bash
# Run a test command; on failure, cool down and try once more.
#
# GitHub's macOS runner pool is intermittently starved, and this suite
# carries timing-sensitive contracts: gate margins, concurrency
# high-water marks, and wall-clock boot budgets. A starved chunk fails
# on a different test every run (2026-12-15: four runs, four different
# tests, all green locally). A fresh attempt usually lands green. The
# retry never masks a deterministic failure: a broken change fails both
# attempts and the job stays red.
#
# Usage: scripts/ci-retry.sh <command...>
# Env:   CI_RETRY_ATTEMPTS (default 2), CI_RETRY_COOLDOWN_SECONDS (default 120)
set -u

attempts="${CI_RETRY_ATTEMPTS:-2}"
cooldown="${CI_RETRY_COOLDOWN_SECONDS:-120}"

if [ "$#" -eq 0 ]; then
  echo "usage: $0 <command...>" >&2
  exit 64
fi

rc=1
attempt=1
while [ "$attempt" -le "$attempts" ]; do
  echo "::group::attempt $attempt of $attempts: $*"
  "$@"
  rc=$?
  echo "::endgroup::"
  if [ "$rc" -eq 0 ]; then
    exit 0
  fi
  if [ "$attempt" -lt "$attempts" ]; then
    echo "attempt $attempt exited $rc; cooling down ${cooldown}s before the retry"
    sleep "$cooldown"
  fi
  attempt=$((attempt + 1))
done

echo "all $attempts attempts failed; last exit $rc" >&2
exit "$rc"
