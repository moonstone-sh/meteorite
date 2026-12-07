#!/usr/bin/env bash
# WebSocket acceptance: builds fixtures/apps/websocket-service for each
# backend/strategy and runs fixtures/tests/websocket_client.py against it.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"
export MOONSTONE_HOME="${MOONSTONE_HOME:-$ROOT/.moonstone-home}"
PORT="${WS_FIXTURE_PORT:-18431}"
OUT="$(mktemp -d)"
source "$ROOT/fixtures/tests/cleanup.sh"
# Pass e.g. METEORITE_TEST_TARGET=x86_64-linux-gnu where the host linker needs it.
target_args=()
[[ -n "${METEORITE_TEST_TARGET:-}" ]] && target_args=(-Dtarget="$METEORITE_TEST_TARGET")

run_variant() {
  local name="$1"
  shift
  echo "== websocket: $name"
  zig build \
    -Dgraph-input=fixtures/apps/websocket-service/src/main.lua \
    -Dgraph-output=".meteorite/graph/websocket-$name" \
    -Dmode=hybrid "${target_args[@]}" "$@" \
    -- "$OUT/server-$name" >"$OUT/build-$name.log" 2>&1 || { cat "$OUT/build-$name.log" >&2; exit 1; }
  WS_FIXTURE_PORT="$PORT" "$OUT/server-$name" >"$OUT/server-$name.log" 2>&1 &
  local pid=$!
  register_pid "$pid"
  for _ in $(seq 1 100); do
    curl -fsS "http://127.0.0.1:$PORT/health" >/dev/null 2>&1 && break
    sleep 0.1
  done
  python3 -I fixtures/tests/websocket_client.py "$PORT" || { tail -20 "$OUT/server-$name.log" >&2; exit 1; }
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

run_variant threaded
run_variant pool -Dfast-http-strategy=pool -Dfast-http-workers=8
run_variant event_loop -Dfast-http-strategy=event_loop -Dfast-http-workers=8
# Sequential backends refuse WebSocket routes at build time.
if zig build -Dgraph-input=fixtures/apps/websocket-service/src/main.lua -Dgraph-output=.meteorite/graph/websocket-std \
  -Dmode=hybrid "${target_args[@]}" -Dbackend=std_http -- "$OUT/server-std" >"$OUT/build-std.log" 2>&1; then
  echo "std_http build should refuse WebSocket routes" >&2
  exit 1
fi
grep -q "needs a concurrent backend" "$OUT/build-std.log" || { cat "$OUT/build-std.log" >&2; exit 1; }
echo "== websocket: std_http refused at build time"
echo "PASS: websocket acceptance"
