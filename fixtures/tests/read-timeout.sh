#!/usr/bin/env bash
# Read and idle timeouts of the concurrent backends
# (zig/backends/read_timeout.zig, fixtures/tests/read_timeout_client.py):
# fast_http under every strategy over TCP with the app's read_timeout_ms /
# idle_timeout_ms (the -D defaults are set far longer, so the limits observed
# are the app's), ipc_unixsocket_http on its socket, and ipc_unixsocket with
# -Dfast-http-read-timeout-ms / -Dfast-http-idle-timeout-ms. POSIX hosts.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"
export MOONSTONE_HOME="${MOONSTONE_HOME:-$ROOT/.moonstone-home}"
PORT="${TIMEOUT_FIXTURE_PORT:-18438}"
READ_MS=1000
IDLE_MS=2000
OUT="$(mktemp -d)"
chmod 700 "$OUT"
source "$ROOT/fixtures/tests/cleanup.sh"
# Pass e.g. METEORITE_TEST_TARGET=x86_64-linux-gnu where the host linker needs it.
target_args=()
[[ -n "${METEORITE_TEST_TARGET:-}" ]] && target_args=(-Dtarget="$METEORITE_TEST_TARGET")

build() { # name app backend extra-args...
  local name="$1" app="$2" backend="$3"
  shift 3
  zig build \
    -Dgraph-input="fixtures/apps/$app/src/main.lua" \
    -Dgraph-output=".meteorite/graph/read-timeout-$name" \
    -Dmode=hybrid -Dbackend="$backend" -Dfast-http-workers=4 "${target_args[@]}" "$@" \
    -- "$OUT/$name" >"$OUT/build-$name.log" 2>&1 || { cat "$OUT/build-$name.log" >&2; exit 1; }
}

wait_up() { # check-command...
  for _ in $(seq 1 100); do
    "$@" >/dev/null 2>&1 && return 0
    sleep 0.1
  done
  echo "server did not come up" >&2
  exit 1
}

stop() {
  kill "$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
}

run_client() { # log client-args...
  local log="$1"
  shift
  python3 -I fixtures/tests/read_timeout_client.py "$@" || { tail -20 "$OUT/$log" >&2; exit 1; }
}

# fast_http over TCP, every strategy; the app sets the limits.
for strategy in threaded_probe pool event_loop; do
  build "$strategy" timeout-service fast_http -Dfast-http-strategy="$strategy" \
    -Dfast-http-read-timeout-ms=600000 -Dfast-http-idle-timeout-ms=600000
  TIMEOUT_FIXTURE_PORT="$PORT" "$OUT/$strategy" >"$OUT/$strategy.log" 2>&1 &
  SERVER_PID=$!
  register_pid "$SERVER_PID"
  wait_up curl -fsS "http://127.0.0.1:$PORT/health"
  run_client "$strategy.log" http "$PORT" "$READ_MS" "$IDLE_MS"
  stop
  echo "ok   fast_http $strategy: read and idle timeouts"
done

# ipc_unixsocket_http (its default strategy), same app.
SOCK="$OUT/http.sock"
build alias timeout-service ipc_unixsocket_http -Dunix-socket-path="$SOCK" \
  -Dfast-http-read-timeout-ms=600000 -Dfast-http-idle-timeout-ms=600000
"$OUT/alias" >"$OUT/alias.log" 2>&1 &
SERVER_PID=$!
register_pid "$SERVER_PID"
wait_up curl -fsS --unix-socket "$SOCK" http://x/health
run_client alias.log http "$SOCK" "$READ_MS" "$IDLE_MS"
stop
echo "ok   ipc_unixsocket_http: read and idle timeouts"

# ipc_unixsocket; the limits come from the build options.
NATIVE_SOCK="$OUT/native.sock"
build native ipc-native-service ipc_unixsocket -Dunix-socket-path="$NATIVE_SOCK" \
  -Dfast-http-read-timeout-ms="$READ_MS" -Dfast-http-idle-timeout-ms="$IDLE_MS"
"$OUT/native" >"$OUT/native.log" 2>&1 &
SERVER_PID=$!
register_pid "$SERVER_PID"
wait_up test -S "$NATIVE_SOCK"
run_client native.log native "$NATIVE_SOCK" "$READ_MS" "$IDLE_MS"
stop
echo "ok   ipc_unixsocket: read and idle timeouts"

rm -rf "$OUT"
echo "PASS: read and idle timeouts"
