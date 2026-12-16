#!/usr/bin/env bash
#
# benchmark-app-daemon-grpc.sh — the local paired benchmark for the
# app↔daemon transport budget (AC.6). NOT a hosted-CI gate: run on a QUIET
# developer Mac and record both runs in the progress note before cutover.
#
# Budget (approved plan): cold connect, page open, search, and queue round
# trip over gRPC must stay within the greater of 1.25× the XPC baseline or
# the measured noise floor.
#
#   1. Checks host load before the run.
#   2. Runs AppDaemonTransportBudgetTests once to sample both transports.
#   3. Compares the paired JSON files in tmp/benchmark-app-daemon-grpc/.
# The harness uses an in-process XPC exporter and a Unix-socket gRPC listener.
# It does not require a signed app or replace the signed smoke test.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$REPO_ROOT/tmp/benchmark-app-daemon-grpc"

log() { printf '%s\n' "$*"; }
fail() { printf 'benchmark-app-daemon-grpc: FAIL: %s\n' "$*" >&2; exit 1; }

# The one-minute load is the first number inside the braces on macOS.
CPUS="$(sysctl -n hw.ncpu)" || fail "cannot read CPU count"
LOAD="$(sysctl -n vm.loadavg | awk '{print $2}')" || fail "cannot read load average"
if ! awk -v load="$LOAD" -v cpus="$CPUS" 'BEGIN { exit !(length(load) && cpus > 0 && load < cpus) }'; then
  fail "load average $LOAD is not below CPU count $CPUS — run on a quiet Mac"
fi

log "quiet machine: load $LOAD / $CPUS cpus"
cd "$REPO_ROOT" || fail "cannot open repository root"
mkdir -p "$OUT" || fail "cannot create $OUT"
rm -f "$OUT/xpc-samples.json" "$OUT/grpc-samples.json" || fail "cannot clear old samples"
WIKIFS_APP_TESTS=1 scripts/test-optin-app-tests-reconciled.sh \
  --expect 'App-daemon transport budget' --filter AppDaemonTransportBudget || fail "measurement suite failed"

log "comparing paired transport samples (ms)"
python3 - "$OUT" <<'PY'
import json
import math
from pathlib import Path
from statistics import median
import sys

operations = {"coldConnect": 3, "pageOpen": 20, "search": 20, "queueRoundTrip": 5}


def read_samples(transport):
    path = Path(sys.argv[1]) / f"{transport}-samples.json"
    with path.open() as file:
        report = json.load(file)
    if report["transport"] != transport:
        raise ValueError(f"{path.name}: wrong transport")
    samples = report["samplesMs"]
    for operation, minimum in operations.items():
        values = samples[operation]
        if (not isinstance(values, list) or len(values) < minimum
                or len(values) != report["iterationCounts"][operation]
                or any(type(value) not in (int, float) or not math.isfinite(value) or value < 0 for value in values)):
            raise ValueError(f"{path.name}: invalid {operation} samples")
    return report


def p95(samples):
    ordered = sorted(samples)
    rank = (len(ordered) - 1) * 0.95
    lo, hi = math.floor(rank), math.ceil(rank)
    return ordered[lo] + (ordered[hi] - ordered[lo]) * (rank - lo)


try:
    xpc, grpc = (read_samples(transport) for transport in ("xpc", "grpc"))
    if xpc["timestamp"] != grpc["timestamp"] or xpc["iterationCounts"] != grpc["iterationCounts"]:
        raise ValueError("sample files are not a pair")
except (OSError, ValueError, KeyError, TypeError, OverflowError) as error:
    sys.exit(f"benchmark-app-daemon-grpc: FAIL: {error}")

print(f"sampling host: load {xpc['loadAverage']:.2f} / {xpc['hostCPUCount']} cpus")
print(f"{'Operation':<17} {'XPC p50':>9} {'XPC p95':>9} {'gRPC p50':>9} {'Budget':>9}  Result")
breaches = []
for operation in operations:
    baseline = xpc["samplesMs"][operation]
    xpc_median, xpc_p95 = median(baseline), p95(baseline)
    grpc_median = median(grpc["samplesMs"][operation])
    noise = max(1.0, xpc_p95 - xpc_median)
    budget = max(1.25 * xpc_median, xpc_median + noise)
    passed = grpc_median <= budget
    result = "PASS" if passed else "FAIL"
    print(f"{operation:<17} {xpc_median:9.3f} {xpc_p95:9.3f} {grpc_median:9.3f} {budget:9.3f}  {result}")
    if not passed:
        breaches.append(f"{operation} by {grpc_median - budget:.3f} ms")
if breaches:
    sys.exit("benchmark-app-daemon-grpc: FAIL: budget exceeded: " + ", ".join(breaches))
print("benchmark-app-daemon-grpc: PASS: all operations within budget")
PY
