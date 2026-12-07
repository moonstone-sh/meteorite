#!/usr/bin/env bash
# Compares the fast_http connection strategies (threaded_probe, pool,
# event_loop) on fixtures/apps/capacity-service, release-hybrid build:
#   1. 64 keep-alive clients on a Zig handler (the strategy's own overhead)
#   2. 64 keep-alive clients on an inline Lua handler
#   3. 1000 keep-alive clients on the Zig handler
#   4. 64 clients on the Zig handler while 2000 idle keep-alive + 2000 idle
#      WebSocket connections are held open
# Records req/s, p50/p99 latency, success rate, server threads and RSS.
# Needs oha (bench/README.md). Linux (reads /proc).
# Usage: bench/strategies.sh [--duration SECONDS] [--workers N]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
export MOONSTONE_HOME="${MOONSTONE_HOME:-$ROOT/.moonstone-home}"
DURATION=10
WORKERS=8
while [[ $# -gt 0 ]]; do
  case "$1" in
  --duration) DURATION="$2"; shift 2 ;;
  --workers) WORKERS="$2"; shift 2 ;;
  *) echo "usage: bench/strategies.sh [--duration SECONDS] [--workers N]" >&2; exit 2 ;;
  esac
done
OHA="${OHA:-$(command -v oha || true)}"
[[ -x "$OHA" ]] || { echo "oha not found (set OHA=/path/to/oha); see bench/README.md" >&2; exit 1; }
PORT="${CAPACITY_FIXTURE_PORT:-18434}"
OUT="bench/results/strategies-$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$OUT"
source "$ROOT/fixtures/tests/cleanup.sh"
target_args=()
[[ -n "${METEORITE_TEST_TARGET:-}" ]] && target_args=(-Dtarget="$METEORITE_TEST_TARGET")
ulimit -n 16384 2>/dev/null || true

BASE="http://127.0.0.1:$PORT"
summary="$OUT/summary.md"
{
  echo "# fast_http strategies"
  echo
  echo "- commit: $(git rev-parse --short HEAD) $(git diff --quiet || echo '(dirty)')"
  echo "- cpu: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2- | xargs) ($(nproc) threads); kernel $(uname -r)"
  echo "- build: release-hybrid, fixture capacity-service (Zig /zig, inline Lua /health), workers=$WORKERS (pool, event_loop)"
  echo "- load: oha $("$OHA" --version | awk '{print $2}'), ${DURATION}s per run, same machine"
  echo
  echo "| strategy | scenario | req/s | p50 ms | p99 ms | success | server threads (mid-run) | RSS MiB (mid-run) |"
  echo "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |"
} >"$summary"

threads() { ls "/proc/$1/task" | wc -l; }
rss_mib() { awk '/VmRSS/ {printf "%d", $2/1024}' "/proc/$1/status"; }

run_load() { # strategy scenario connections pid path
  local json="$OUT/$1-$(printf '%s' "$2" | tr -c 'a-zA-Z0-9' '-').json"
  "$OHA" -z "${DURATION}s" -c "$3" -t 5s --no-tui --output-format json "$BASE$5" >"$json" 2>/dev/null &
  local load=$!
  # Threads and RSS halfway through the run.
  sleep "$(awk -v d="$DURATION" 'BEGIN { print d / 2 }')"
  local mid_threads mid_rss
  mid_threads="$(threads "$4")"
  mid_rss="$(rss_mib "$4")"
  wait "$load" || true
  python3 -I - "$json" "$1" "$2" "$mid_threads" "$mid_rss" >>"$summary" <<'PY'
import json, sys
path, strategy, scenario, threads, rss = sys.argv[1:]
try:
    d = json.load(open(path)); s = d["summary"]; p = d["latencyPercentiles"]
    rps = f"{s['requestsPerSec']:.0f}"; p50 = f"{(p['p50'] or 0) * 1000:.2f}"; p99 = f"{(p['p99'] or 0) * 1000:.2f}"
    ok = f"{s['successRate'] * 100:.1f}%"
except Exception as e:
    rps = p50 = p99 = "-"; ok = f"failed ({type(e).__name__})"
print(f"| {strategy} | {scenario} | {rps} | {p50} | {p99} | {ok} | {threads} | {rss} |")
PY
  tail -1 "$summary"
}

for strategy in threaded_probe pool event_loop; do
  echo "== $strategy"
  bin="$OUT/server-$strategy"
  zig build \
    -Dgraph-input=fixtures/apps/capacity-service/src/main.lua \
    -Dgraph-output=".meteorite/graph/bench-strategy-$strategy" \
    -Dmode=release-hybrid -Dhybrid-profile=optimized "${target_args[@]}" \
    -Dfast-http-strategy="$strategy" -Dfast-http-workers="$WORKERS" \
    -- "$bin" >"$OUT/build-$strategy.log" 2>&1 || { cat "$OUT/build-$strategy.log" >&2; exit 1; }
  CAPACITY_FIXTURE_PORT="$PORT" "$bin" >"$OUT/server-$strategy.log" 2>&1 &
  pid=$!
  register_pid "$pid"
  for _ in $(seq 1 100); do curl -fsS "$BASE/health" >/dev/null 2>&1 && break; sleep 0.1; done

  run_load "$strategy" "64 clients, Zig" 64 "$pid" /zig
  run_load "$strategy" "64 clients, Lua" 64 "$pid" /health
  run_load "$strategy" "1000 clients, Zig" 1000 "$pid" /zig

  ready="$OUT/hold-$strategy.ready"
  python3 -I bench/strategy_hold.py "$PORT" 2000 2000 "$ready" &
  hold=$!
  register_pid "$hold"
  for _ in $(seq 1 300); do [[ -s "$ready" ]] && break; sleep 0.1; done
  read -r held_http held_ws <"$ready" || { held_http=0; held_ws=0; }
  run_load "$strategy" "64 clients, Zig, holding $held_http/2000 keep-alive + $held_ws/2000 WebSocket" 64 "$pid" /zig
  kill "$hold" 2>/dev/null || true
  wait "$hold" 2>/dev/null || true
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
done
echo
echo "summary: $summary"
