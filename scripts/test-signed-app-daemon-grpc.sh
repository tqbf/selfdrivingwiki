#!/usr/bin/env bash
# Signed cold-launch smoke (AC.1, plans/app-daemon-wire-contract.md).
# Requires a developer Mac with signing/local.config.
# Builds and opens the signed app via make run. SMOKE_SKIP_INSTALL=1 opens
# the existing /Applications copy instead. The app drives its own bundled
# XPC connection; unified logs verify connect, event registration, and
# reconnect to a new daemon after a verified TERM. TCP is audited both
# before and after the restart. No standalone XPC client is used.
# Run this when replacing the installed app is acceptable.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="Self Driving Wiki"
INSTALLED_APP="/Applications/$APP_NAME.app"
DAEMON_EXE="$INSTALLED_APP/Contents/XPCServices/wikid.xpc/Contents/MacOS/wikid"
WAIT_SECONDS=60

log() { printf '%s\n' "$*"; }
fail() { printf 'test-signed-app-daemon-grpc: FAIL: %s\n' "$*" >&2; exit 1; }

(cd "$REPO_ROOT" && python3 signing/preflight.py) \
  || fail "signing preflight failed (see signing/README.md)"
log "== building the signed app"
(cd "$REPO_ROOT" && make build) || fail "make build failed"

verified_daemon() {
  local pid="$1" expected="$2" exe
  exe=$(ps -p "$pid" -o comm= 2>/dev/null) || return 1
  [[ "$exe" = "$expected" ]]
}

daemon_pids() {
  local pid
  for pid in $(pgrep -x wikid); do
    if verified_daemon "$pid" "$DAEMON_EXE"; then
      printf '%s\n' "$pid"
    fi
  done
  return 0
}

term_daemon() {
  local pid="$1" expected="$2"
  verified_daemon "$pid" "$expected" && kill -TERM "$pid" 2>/dev/null
}

# A stale daemon can keep the search-socket flock across app reinstalls.
log "== stopping stale daemons (verified executable path)"
for pid in $(pgrep -x wikid); do
  term_daemon "$pid" "$DAEMON_EXE" || term_daemon "$pid" "$REPO_ROOT/build/wikid" || true
done
for _ in $(seq 1 20); do
  pgrep -x wikid >/dev/null 2>&1 || break
  sleep 0.5
done
for pid in $(pgrep -x wikid); do
  if verified_daemon "$pid" "$DAEMON_EXE" || verified_daemon "$pid" "$REPO_ROOT/build/wikid"; then
    kill -KILL "$pid" 2>/dev/null || true
  fi
done

wait_for() {
  local description="$1" deadline=$((SECONDS + WAIT_SECONDS))
  shift
  until "$@"; do
    (( SECONDS < deadline )) || fail "timed out after ${WAIT_SECONDS}s waiting for $description"
    sleep 0.25
  done
}

no_installed_daemon() { [[ -z "$(daemon_pids)" ]]; }
wait_for "no installed wikid before app launch" no_installed_daemon

mkdir -p "$REPO_ROOT/tmp" || fail "cannot create scratch directory"
STREAM_LOG=$(mktemp "$REPO_ROOT/tmp/signed-app-daemon-grpc.XXXXXX") || fail "cannot create log capture"
log "== capturing unified log in $STREAM_LOG"
/usr/bin/log stream --style compact --predicate 'subsystem == "com.selfdrivingwiki.debug"' \
  >"$STREAM_LOG" 2>&1 &
# The stream is this shell's only background job. Signal it by jobspec,
# not by a cached numeric PID. The log stays on disk for diagnosis.
stop_stream() {
  kill -TERM %+ 2>/dev/null || true
  wait %+ 2>/dev/null || true
}
trap stop_stream EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
wait_for "unified log stream startup (see $STREAM_LOG)" grep -q '^Filtering the log data' "$STREAM_LOG"

if [ "${SMOKE_SKIP_INSTALL:-0}" = "1" ]; then
  log "== SMOKE_SKIP_INSTALL=1: opening the existing /Applications copy"
  [ -d "$INSTALLED_APP" ] \
    || fail "no installed app at $INSTALLED_APP (run without SMOKE_SKIP_INSTALL first)"
  open -n "$INSTALLED_APP" || fail "app launch failed"
else
  log "== make run (installs the signed app, stops the running instance, opens it)"
  (cd "$REPO_ROOT" && make run) || fail "make run failed"
fi

# Look only at messages from the requested process, after the given line
# number. Return the line number so the next check can enforce ordering.
find_marker() {
  LC_ALL=C awk -v after="$1" -v process="$2" -v marker="$3" '
    NR > after && index($0, " " process) && index($0, marker) { print NR; exit }
  ' "$STREAM_LOG"
}

wait_for_marker() {
  local description="$1" after="$2" process="$3" marker="$4" line
  local deadline=$((SECONDS + WAIT_SECONDS))
  while (( SECONDS < deadline )); do
    line=$(find_marker "$after" "$process" "$marker")
    if [[ -n "$line" ]]; then
      printf '%s\n' "$line"
      return 0
    fi
    sleep 0.25
  done
  fail "timed out after ${WAIT_SECONDS}s waiting for $description: $marker (see $STREAM_LOG)"
}

find_daemon() {
  local pid
  for pid in $(daemon_pids); do
    if [[ "$pid" != "${1:-}" ]]; then
      found_pid="$pid"
      return 0
    fi
  done
  return 1
}

tcp_audit() {
  local phase="$1" pid="$2"
  verified_daemon "$pid" "$DAEMON_EXE" || fail "no verified daemon PID $pid for TCP audit ($phase)"
  if lsof -nP -a -p "$pid" -iTCP 2>/dev/null | grep -E 'TCP .* (LISTEN|ESTABLISHED)'; then
    fail "daemon PID $pid holds a TCP socket ($phase) — contract violation"
  fi
  log "TCP audit ($phase): clean for PID $pid"
}

wait_for "on-demand installed wikid PID after app launch" find_daemon
initial_pid="$found_pid"
log "PASS: on-demand wikid started (PID $initial_pid)"
tcp_audit "before drive" "$initial_pid"

wait_for_marker "app connected" 0 "$APP_NAME[" '→ connected' >/dev/null || exit 1
log "PASS: app connected"
wait_for_marker "wikid event sink registration" 0 "wikid[$initial_pid:" 'event sink registered' >/dev/null || exit 1
log "PASS: wikid event sink registered"

checkpoint=$(awk 'END {print NR+0}' "$STREAM_LOG")
term_daemon "$initial_pid" "$DAEMON_EXE" || fail "could not TERM verified wikid PID $initial_pid"
log "PASS: sent TERM to verified wikid PID $initial_pid"

reconnecting=$(wait_for_marker "app reconnecting after TERM" "$checkpoint" "$APP_NAME[" 'reconnecting') || exit 1
log "PASS: app entered reconnecting after TERM"
wait_for "new installed wikid PID (not $initial_pid)" find_daemon "$initial_pid"
log "PASS: new wikid PID $found_pid (was $initial_pid)"
# XPC can recover on the same connection without a new health-state
# transition. A sink registration received by the replacement daemon
# confirms recovery; the app's fire-and-forget retry does not.
wait_for_marker "event sink registration on replacement wikid PID $found_pid" \
  "$reconnecting" "wikid[$found_pid:" 'event sink registered' >/dev/null || exit 1
log "PASS: app connected again (replacement wikid registered the event sink)"

tcp_audit "after drive" "$found_pid"
stop_stream
trap - EXIT
log "== AC.1 signed smoke PASSED"
