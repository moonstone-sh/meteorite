#!/usr/bin/env bash
# fast_http on TCP and a Unix-domain socket at once (docs/unix-socket.md):
# fixtures/tests/unix_socket_client.py under every strategy, then the socket's
# lifecycle (second instance, stale socket, foreign file, cleanup) and a
# tcp = false build. POSIX hosts.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"
export MOONSTONE_HOME="${MOONSTONE_HOME:-$ROOT/.moonstone-home}"
PORT="${UNIX_FIXTURE_PORT:-18435}"
OUT="$(mktemp -d)"
chmod 700 "$OUT"
SOCK="$OUT/node.sock"
source "$ROOT/fixtures/tests/cleanup.sh"
target_args=()
[[ -n "${METEORITE_TEST_TARGET:-}" ]] && target_args=(-Dtarget="$METEORITE_TEST_TARGET")

build() { # entry name strategy
  zig build \
    -Dgraph-input="fixtures/apps/unix-service/src/$1" \
    -Dgraph-output=".meteorite/graph/unix-$2" \
    -Dmode=hybrid "${target_args[@]}" \
    -Dfast-http-strategy="$3" -Dfast-http-workers=4 \
    -- "$OUT/$2" >"$OUT/build-$2.log" 2>&1 || { cat "$OUT/build-$2.log" >&2; exit 1; }
}

start() { # binary log
  LOG="$2"
  UNIX_FIXTURE_PORT="$PORT" UNIX_FIXTURE_SOCKET="$SOCK" "$OUT/$1" >"$OUT/$2" 2>&1 &
  SERVER_PID=$!
  register_pid "$SERVER_PID"
  for _ in $(seq 1 100); do
    [[ -S "$SOCK" ]] && curl -fsS --unix-socket "$SOCK" http://x/health >/dev/null 2>&1 && return 0
    sleep 0.1
  done
  echo "server did not come up" >&2
  tail -20 "$OUT/$2" >&2
  exit 1
}

# Graceful shutdown must exit 0 (a listen config freed wrongly panics here).
stop() {
  kill "$SERVER_PID" 2>/dev/null || true
  local status=0
  wait "$SERVER_PID" 2>/dev/null || status=$?
  if [[ "$status" -ne 0 ]]; then
    echo "FAIL server exited $status on SIGTERM" >&2
    tail -20 "$OUT/$LOG" >&2
    exit 1
  fi
}

fail() {
  echo "FAIL $1" >&2
  exit 1
}

for strategy in threaded_probe pool event_loop; do
  echo "== unix socket: $strategy"
  build main.lua "$strategy" "$strategy"
  start "$strategy" "server-$strategy.log"
  python3 -I fixtures/tests/unix_socket_client.py "$PORT" "$SOCK" || { tail -20 "$OUT/server-$strategy.log" >&2; exit 1; }
  stop
  [[ ! -e "$SOCK" ]] || fail "socket left behind after shutdown ($strategy)"
  echo "ok   socket removed on shutdown"
done

echo "== unix socket: lifecycle (event_loop)"
start event_loop lifecycle.log
if UNIX_FIXTURE_PORT=$((PORT + 10)) UNIX_FIXTURE_SOCKET="$SOCK" timeout 5 "$OUT/event_loop" >"$OUT/second.log" 2>&1; then
  fail "a second instance started on a live socket"
fi
grep -q "AddressInUse" "$OUT/second.log" || fail "second instance: expected AddressInUse, got: $(tail -3 "$OUT/second.log")"
curl -fsS --unix-socket "$SOCK" http://x/health >/dev/null || fail "first instance lost its socket"
echo "ok   a second instance is refused; the first keeps its socket"

kill -9 "$SERVER_PID"
wait "$SERVER_PID" 2>/dev/null || true
[[ -S "$SOCK" ]] || fail "expected a stale socket after kill -9"
start event_loop restart.log
echo "ok   a stale socket is replaced"
stop

echo "not a socket" >"$SOCK"
if UNIX_FIXTURE_PORT="$PORT" UNIX_FIXTURE_SOCKET="$SOCK" timeout 5 "$OUT/event_loop" >"$OUT/file.log" 2>&1; then
  fail "started over a regular file"
fi
grep -q "StalePathIsNotSocket" "$OUT/file.log" || fail "regular file: expected StalePathIsNotSocket, got: $(tail -3 "$OUT/file.log")"
[[ "$(cat "$SOCK")" == "not a socket" ]] || fail "the regular file was changed"
rm -f "$SOCK"
echo "ok   a regular file at the path is refused and left alone"

echo "== unix socket: tcp = false"
build unix_only.lua only event_loop
start only only.log
[[ "$(curl -fsS --unix-socket "$SOCK" http://x/health)" == "only unix" ]] || fail "socket-only server did not answer"
if curl -fsS --max-time 2 "http://127.0.0.1:18436/health" >/dev/null 2>&1; then fail "tcp = false still listens on TCP"; fi
grep -q "Listening: http" "$OUT/only.log" && fail "tcp = false printed a TCP listener"
echo "ok   tcp = false listens only on the socket"
stop

echo "== no unix_socket: clean shutdown"
zig build \
  -Dgraph-input=fixtures/apps/capacity-service/src/main.lua \
  -Dgraph-output=.meteorite/graph/unix-plain \
  -Dmode=hybrid "${target_args[@]}" \
  -Dfast-http-strategy=event_loop -Dfast-http-workers=4 \
  -- "$OUT/plain" >"$OUT/build-plain.log" 2>&1 || { cat "$OUT/build-plain.log" >&2; exit 1; }
CAPACITY_FIXTURE_PORT=$((PORT + 20)) "$OUT/plain" >"$OUT/plain.log" 2>&1 &
SERVER_PID=$!
LOG=plain.log
register_pid "$SERVER_PID"
for _ in $(seq 1 100); do curl -fsS "http://127.0.0.1:$((PORT + 20))/health" >/dev/null 2>&1 && break; sleep 0.1; done
stop
echo "ok   a TCP-only app exits 0 on SIGTERM"

echo "PASS: unix socket"
