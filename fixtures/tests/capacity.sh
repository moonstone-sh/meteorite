#!/usr/bin/env bash
# Held connections under the event-loop strategy: thousands of idle keep-alive
# and WebSocket connections with a fixed number of server threads
# (fixtures/tests/capacity_client.py). Linux (reads /proc).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"
export MOONSTONE_HOME="${MOONSTONE_HOME:-$ROOT/.moonstone-home}"
PORT="${CAPACITY_FIXTURE_PORT:-18434}"
HTTP_CONNS="${CAPACITY_HTTP_CONNS:-4000}"
WS_CONNS="${CAPACITY_WS_CONNS:-4000}"
OUT="$(mktemp -d)"
source "$ROOT/fixtures/tests/cleanup.sh"
target_args=()
[[ -n "${METEORITE_TEST_TARGET:-}" ]] && target_args=(-Dtarget="$METEORITE_TEST_TARGET")

# Client and server each need a descriptor per connection.
need=$((HTTP_CONNS + WS_CONNS + 256))
if (( $(ulimit -n) < need )); then ulimit -n "$need" 2>/dev/null || { echo "ulimit -n $need not allowed (hard limit $(ulimit -Hn))" >&2; exit 1; }; fi

zig build \
  -Dgraph-input=fixtures/apps/capacity-service/src/main.lua \
  -Dgraph-output=.meteorite/graph/capacity-event-loop \
  -Dmode=hybrid "${target_args[@]}" \
  -Dfast-http-strategy=event_loop -Dfast-http-workers=4 \
  -- "$OUT/server" >"$OUT/build.log" 2>&1 || { cat "$OUT/build.log" >&2; exit 1; }
CAPACITY_FIXTURE_PORT="$PORT" "$OUT/server" >"$OUT/server.log" 2>&1 &
SERVER_PID=$!
register_pid "$SERVER_PID"
for _ in $(seq 1 100); do
  curl -fsS "http://127.0.0.1:$PORT/health" >/dev/null 2>&1 && break
  sleep 0.1
done

echo "== capacity: event_loop, 4 workers, $HTTP_CONNS keep-alive + $WS_CONNS WebSocket"
python3 -I fixtures/tests/capacity_client.py "$PORT" "$SERVER_PID" "$HTTP_CONNS" "$WS_CONNS" --expect-fixed-threads || { tail -20 "$OUT/server.log" >&2; exit 1; }
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
echo "PASS: capacity"
