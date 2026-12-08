#!/usr/bin/env bash
# Compares the fast_http strategies (threaded_probe, pool, event_loop) for
# ipc_unixsocket_http, over its Unix socket, on a Zig handler that answers
# "ok" (fixtures/apps/capacity-service /zig), release-hybrid build:
#   1, 8 and 64 keep-alive clients, and 1 client opening a new connection
#   per request.
# Each strategy is built with an explicit -Dfast-http-strategy. Records req/s,
# p50/p99 latency and success rate. Needs oha (bench/README.md).
# Usage: bench/unix-strategies.sh [--duration SECONDS] [--workers N] [--rounds N]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
export MOONSTONE_HOME="${MOONSTONE_HOME:-$ROOT/.moonstone-home}"
DURATION=10
WORKERS=8
ROUNDS=1
while [[ $# -gt 0 ]]; do
  case "$1" in
  --duration) DURATION="$2"; shift 2 ;;
  --workers) WORKERS="$2"; shift 2 ;;
  --rounds) ROUNDS="$2"; shift 2 ;;
  *) echo "usage: bench/unix-strategies.sh [--duration SECONDS] [--workers N] [--rounds N]" >&2; exit 2 ;;
  esac
done
OHA="${OHA:-$(command -v oha || true)}"
[[ -x "$OHA" ]] || { echo "oha not found (set OHA=/path/to/oha); see bench/README.md" >&2; exit 1; }
OUT="bench/results/unix-strategies-$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$OUT"
SOCK="$(mktemp -d)/bench.sock"
source "$ROOT/fixtures/tests/cleanup.sh"
target_args=()
[[ -n "${METEORITE_TEST_TARGET:-}" ]] && target_args=(-Dtarget="$METEORITE_TEST_TARGET")

summary="$OUT/summary.md"
{
  echo "# ipc_unixsocket_http strategies"
  echo
  echo "- commit: $(git rev-parse --short HEAD) $(git diff --quiet || echo '(dirty)')"
  echo "- cpu: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2- | xargs) ($(nproc) threads); kernel $(uname -r)"
  echo "- build: release-hybrid (ReleaseFast), fixture capacity-service (Zig /zig), workers=$WORKERS (pool, event_loop)"
  echo "- load: oha $("$OHA" --version | awk '{print $2}') --unix-socket, ${DURATION}s per run, $ROUNDS round(s), same machine"
  echo
  echo "| strategy | scenario | round | req/s | p50 ms | p99 ms | success | timed out (5 s) |"
  echo "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |"
} >"$summary"

run_load() { # strategy scenario round oha-args...
  local strategy="$1" scenario="$2" round="$3"
  shift 3
  local json="$OUT/$strategy-$(printf '%s' "$scenario" | tr -c 'a-zA-Z0-9' '-')-$round.json"
  "$OHA" -z "${DURATION}s" -t 5s --no-tui --output-format json --unix-socket "$SOCK" "$@" http://localhost/zig >"$json" 2>/dev/null || true
  python3 -I - "$json" "$strategy" "$scenario" "$round" >>"$summary" <<'PY'
import json, sys
path, strategy, scenario, round_ = sys.argv[1:]
try:
    d = json.load(open(path)); s = d["summary"]; p = d["latencyPercentiles"]
    rps = f"{s['requestsPerSec']:.0f}"; p50 = f"{(p['p50'] or 0) * 1000:.3f}"; p99 = f"{(p['p99'] or 0) * 1000:.3f}"
    ok = f"{s['successRate'] * 100:.1f}%"
    # Requests unanswered after oha's 5 s timeout (pool: clients queued
    # behind busy workers). successRate leaves them out.
    late = (d.get("errorDistribution") or {}).get("timeout", 0)
except Exception as e:
    rps = p50 = p99 = late = "-"; ok = f"failed ({type(e).__name__})"
print(f"| {strategy} | {scenario} | {round_} | {rps} | {p50} | {p99} | {ok} | {late} |")
PY
  tail -1 "$summary"
}

for strategy in threaded_probe pool event_loop; do
  bin="$OUT/server-$strategy"
  zig build \
    -Dgraph-input=fixtures/apps/capacity-service/src/main.lua \
    -Dgraph-output=".meteorite/graph/bench-unix-$strategy" \
    -Dmode=release-hybrid -Dhybrid-profile=optimized -Dbackend=ipc_unixsocket_http "${target_args[@]}" \
    -Dunix-socket-path="$SOCK" -Dfast-http-strategy="$strategy" -Dfast-http-workers="$WORKERS" \
    -- "$bin" >"$OUT/build-$strategy.log" 2>&1 || { cat "$OUT/build-$strategy.log" >&2; exit 1; }
done

for round in $(seq 1 "$ROUNDS"); do
  for strategy in threaded_probe pool event_loop; do
    echo "== $strategy (round $round)"
    "$OUT/server-$strategy" >"$OUT/server-$strategy-$round.log" 2>&1 &
    pid=$!
    register_pid "$pid"
    for _ in $(seq 1 100); do curl -fsS --unix-socket "$SOCK" http://localhost/zig >/dev/null 2>&1 && break; sleep 0.1; done
    curl -fsS --unix-socket "$SOCK" http://localhost/__meteorite/info | grep -q "\"connection_strategy\":\"fast_http_$strategy\""
    run_load "$strategy" "1 client, keep-alive" "$round" -c 1
    run_load "$strategy" "8 clients, keep-alive" "$round" -c 8
    run_load "$strategy" "64 clients, keep-alive" "$round" -c 64
    run_load "$strategy" "1 client, new connection per request" "$round" -c 1 --disable-keepalive
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
done
echo
echo "summary: $summary"
