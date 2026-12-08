#!/usr/bin/env bash
# Streaming and SSE acceptance: builds fixtures/apps/stream-service per
# backend/strategy and runs fixtures/tests/streaming_client.py against it.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"
export MOONSTONE_HOME="${MOONSTONE_HOME:-$ROOT/.moonstone-home}"
PORT="${STREAM_FIXTURE_PORT:-18432}"
OUT="$(mktemp -d)"
FIXTURE=".meteorite/stream-fixture"
source "$ROOT/fixtures/tests/cleanup.sh"
# Pass e.g. METEORITE_TEST_TARGET=x86_64-linux-gnu where the host linker needs it.
target_args=()
[[ -n "${METEORITE_TEST_TARGET:-}" ]] && target_args=(-Dtarget="$METEORITE_TEST_TARGET")

mkdir -p "$FIXTURE"
head -c $((64 * 1024 * 1024)) /dev/urandom >"$FIXTURE/big.bin"
printf 'small file\n' >"$FIXTURE/small.txt"

start_server() {
  local name="$1"
  shift
  zig build \
    -Dgraph-input=fixtures/apps/stream-service/src/main.lua \
    -Dgraph-output=".meteorite/graph/stream-$name" \
    -Dmode=hybrid "${target_args[@]}" "$@" \
    -- "$OUT/server-$name" >"$OUT/build-$name.log" 2>&1 || { cat "$OUT/build-$name.log" >&2; exit 1; }
  STREAM_FIXTURE_PORT="$PORT" "$OUT/server-$name" >"$OUT/server-$name.log" 2>&1 &
  SERVER_PID=$!
  register_pid "$SERVER_PID"
  for _ in $(seq 1 100); do
    curl -fsS "http://127.0.0.1:$PORT/health" >/dev/null 2>&1 && return
    sleep 0.1
  done
}

stop_server() { # name
  # Shut down with an SSE stream open: the shutdown waits for it, and idle
  # pool workers are woken meanwhile (they once closed an undefined socket
  # there and panicked).
  curl -sN --max-time 3 "http://127.0.0.1:$PORT/events" >/dev/null 2>&1 &
  local sse=$!
  sleep 0.3
  kill "$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
  wait "$sse" 2>/dev/null || true
  if grep -q "panic" "$OUT/server-$1.log"; then
    echo "FAIL $1: the server panicked while shutting down" >&2
    grep -A8 "panic" "$OUT/server-$1.log" | head -20 >&2
    exit 1
  fi
}

for variant in "threaded" "pool -Dfast-http-strategy=pool -Dfast-http-workers=8" "event_loop -Dfast-http-strategy=event_loop -Dfast-http-workers=8"; do
  read -r name flags <<<"$variant"
  echo "== streaming: $name"
  # shellcheck disable=SC2086
  start_server "$name" $flags
  python3 -I fixtures/tests/streaming_client.py "$PORT" "$SERVER_PID" "$FIXTURE" || { tail -20 "$OUT/server-$name.log" >&2; exit 1; }
  stop_server "$name"
done

# std_http serves one connection at a time: files and streams work, SSE is refused.
echo "== streaming: std_http"
start_server std -Dbackend=std_http
[[ "$(curl -fsS "http://127.0.0.1:$PORT/fixed")" == "helloworld" ]]
[[ "$(curl -fsS "http://127.0.0.1:$PORT/files/download")" == "small file" ]]
[[ "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/events")" == "500" ]]
grep -q "SseNeedsConcurrentBackend" "$OUT/server-std.log"
stop_server std
echo "  ok    std_http: streams work, SSE refused (500, SseNeedsConcurrentBackend)"
echo "PASS: streaming acceptance"
