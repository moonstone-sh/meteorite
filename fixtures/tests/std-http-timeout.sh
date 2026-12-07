#!/usr/bin/env bash
# std_http serves one connection at a time; its read timeout
# (-Dstd-http-timeout-ms) bounds how long a silent or slow client holds the
# others up (fixtures/tests/std_http_timeout_client.py). POSIX hosts.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"
export MOONSTONE_HOME="${MOONSTONE_HOME:-$ROOT/.moonstone-home}"
PORT="${STD_HTTP_FIXTURE_PORT:-18437}"
TIMEOUT_MS=1000
OUT="$(mktemp -d)"
source "$ROOT/fixtures/tests/cleanup.sh"
# Pass e.g. METEORITE_TEST_TARGET=x86_64-linux-gnu where the host linker needs it.
target_args=()
[[ -n "${METEORITE_TEST_TARGET:-}" ]] && target_args=(-Dtarget="$METEORITE_TEST_TARGET")

zig build \
  -Dgraph-input=fixtures/apps/std-http-service/src/main.lua \
  -Dgraph-output=.meteorite/graph/std-http-timeout \
  -Dmode=hybrid -Dbackend=std_http -Dstd-http-timeout-ms="$TIMEOUT_MS" "${target_args[@]}" \
  -- "$OUT/server" >"$OUT/build.log" 2>&1 || { cat "$OUT/build.log" >&2; exit 1; }

STD_HTTP_FIXTURE_PORT="$PORT" "$OUT/server" >"$OUT/server.log" 2>&1 &
pid=$!
register_pid "$pid"
for _ in $(seq 1 100); do
  curl -fsS "http://127.0.0.1:$PORT/health" >/dev/null 2>&1 && break
  sleep 0.1
done
grep -q "one connection at a time" "$OUT/server.log" || { echo "FAIL startup log does not state the limitation" >&2; exit 1; }

python3 -I fixtures/tests/std_http_timeout_client.py "$PORT" "$TIMEOUT_MS" || { tail -20 "$OUT/server.log" >&2; exit 1; }
kill "$pid" 2>/dev/null || true
wait "$pid" 2>/dev/null || true
rm -rf "$OUT"
echo "PASS: std_http read timeout"
