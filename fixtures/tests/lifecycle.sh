#!/usr/bin/env bash
# Lifecycle acceptance (docs/lifecycle.md): builds fixtures/apps/lifecycle-service
# for each strategy and listener and runs fixtures/tests/lifecycle_client.py
# against it: start/stop hooks, timers, tasks and outgoing WebSockets.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"
export MOONSTONE_HOME="${MOONSTONE_HOME:-$ROOT/.moonstone-home}"
PORT="${LIFECYCLE_FIXTURE_PORT:-18441}"
PEER_PORT="${LIFECYCLE_PEER_PORT:-18442}"
OUT="$(mktemp -d)"
source "$ROOT/fixtures/tests/cleanup.sh"
# Pass e.g. METEORITE_TEST_TARGET=x86_64-linux-gnu where the host linker needs it.
target_args=()
[[ -n "${METEORITE_TEST_TARGET:-}" ]] && target_args=(-Dtarget="$METEORITE_TEST_TARGET")
ONLY="${LIFECYCLE_VARIANTS:-}"

run_variant() {
  local name="$1"
  shift
  if [[ -n "$ONLY" && " $ONLY " != *" $name "* ]]; then return; fi
  echo "== lifecycle: $name"
  zig build \
    -Dgraph-input=fixtures/apps/lifecycle-service/src/main.lua \
    -Dgraph-output=".meteorite/graph/lifecycle-$name" \
    -Dmode=hybrid "${target_args[@]}" "$@" \
    -- "$OUT/server-$name" >"$OUT/build-$name.log" 2>&1 || { cat "$OUT/build-$name.log" >&2; exit 1; }
  local log="$OUT/lifecycle-$name.log"
  local sock="$OUT/$name.sock"
  : >"$log"
  # LIFECYCLE_ELSEWHERE=1: run from an empty directory (an -Dembed-lua=true
  # build needs no .meteorite/lua beside it, docs/EMBEDDED_LUA.md).
  local cwd="$ROOT"
  if [[ "${LIFECYCLE_ELSEWHERE:-}" == "1" ]]; then cwd="$OUT/elsewhere-$name"; mkdir -p "$cwd"; fi
  (cd "$cwd" && LIFECYCLE_PORT="$PORT" LIFECYCLE_LOG="$log" LIFECYCLE_SOCKET="$sock" exec "$OUT/server-$name") >"$OUT/server-$name.log" 2>&1 &
  local pid=$!
  register_pid "$pid"
  for _ in $(seq 1 100); do
    curl -fsS "http://127.0.0.1:$PORT/health" >/dev/null 2>&1 && break
    sleep 0.1
  done
  if [[ "${LIFECYCLE_UNIX:-}" == "1" ]]; then
    curl -fsS --unix-socket "$sock" http://x/health >/dev/null || { echo "the Unix-socket listener did not answer" >&2; exit 1; }
  fi
  python3 -I fixtures/tests/lifecycle_client.py "$PORT" "$PEER_PORT" "$log" "$pid" || { tail -40 "$OUT/server-$name.log" >&2; exit 1; }
  wait "$pid" 2>/dev/null || true
  grep -q "lifecycle error kind=start" "$OUT/server-$name.log" || { echo "start hook error was not logged" >&2; tail -40 "$OUT/server-$name.log" >&2; exit 1; }
  grep -q "lifecycle error kind=timer name=faulty" "$OUT/server-$name.log" || { echo "timer error was not logged" >&2; exit 1; }
}

run_variant threaded
run_variant pool -Dfast-http-strategy=pool -Dfast-http-workers=8
run_variant event_loop -Dfast-http-strategy=event_loop -Dfast-http-workers=8
# The optimized profile keeps per-thread Lua states; single_owner shares one.
run_variant event_loop_optimized -Dfast-http-strategy=event_loop -Dfast-http-workers=8 -Dhybrid-profile=optimized
run_variant pool_single_owner -Dfast-http-strategy=pool -Dfast-http-workers=8 -Dhybrid-profile=single_owner
# TCP and a Unix-domain socket at once (docs/unix-socket.md), POSIX hosts.
export LIFECYCLE_UNIX=1
run_variant unix_threaded
run_variant unix_pool -Dfast-http-strategy=pool -Dfast-http-workers=8
run_variant unix_event_loop -Dfast-http-strategy=event_loop -Dfast-http-workers=8
unset LIFECYCLE_UNIX
# Embedded Lua (docs/EMBEDDED_LUA.md): the same checks with the server run
# from an empty directory, so a handler read from disk would fail.
export LIFECYCLE_ELSEWHERE=1
run_variant embedded_threaded -Dembed-lua=true
run_variant embedded_event_loop_optimized -Dembed-lua=true -Dfast-http-strategy=event_loop -Dfast-http-workers=8 -Dhybrid-profile=optimized
run_variant embedded_pool_single_owner -Dembed-lua=true -Dfast-http-strategy=pool -Dfast-http-workers=8 -Dhybrid-profile=single_owner
unset LIFECYCLE_ELSEWHERE
echo "PASS: lifecycle acceptance"
