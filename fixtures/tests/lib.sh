#!/usr/bin/env bash

meteorite_test_setup() {
  ROOT="$(cd "$(dirname "${BASH_SOURCE[1]}")/../.." && pwd)"
  source "$ROOT/tests/support/lua-env.sh"
  export LUA_PATH="$LUA_PROJECT_PATH"
  cd "$ROOT"
  export MOONSTONE_HOME="$ROOT/.moonstone-home"
  mkdir -p fixtures/apps/basic-service/.moonstone/env/libexec
  ln -sfn "$ROOT" fixtures/apps/basic-service/.moonstone/env/libexec/meteorite
  if [[ -d "$ROOT/.moonstone/env/bin" ]]; then
    ln -sfn "$ROOT/.moonstone/env/bin" fixtures/apps/basic-service/.moonstone/env/bin
  fi
}

meteorite_test_trap() {
  local name="$1"
  trap 'status=$?; printf "FAIL: %s line %s: %s (exit %s)\\n" "$METEORITE_TEST_NAME" "$LINENO" "$BASH_COMMAND" "$status" >&2; exit "$status"' ERR
  METEORITE_TEST_NAME="$name"
}

meteorite_graph() {
  local input="$1"
  local output="$2"
  local mode="$3"
  local backend="$4"
  run_meteorite_lua src/cli/main.lua graph "$input" "$output" "$mode" "$backend"
}

meteorite_export_basic_service() {
  (
    cd "$ROOT/fixtures/apps/basic-service"
    run_ballad play partiture.lua
  ) >/tmp/meteorite-partiture-test.log
}
