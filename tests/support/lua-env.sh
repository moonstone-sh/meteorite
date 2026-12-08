# shellcheck shell=bash
# Interpreters and module paths for tests that run Lua outside `moon exec`.
#
# Source after setting ROOT to the Meteorite checkout. Defines:
#   BALLAD_ROOT       sibling Ballad checkout (METEORITE_BALLAD_ROOT overrides)
#   BALLAD_LUA        Ballad's own interpreter, from its synced environment
#   METEORITE_LUA     interpreter for Meteorite's CLI: the project environment's
#                     `lua` (METEORITE_TEST_LUA overrides, e.g. luajit)
#   LUA_PROJECT_PATH  Meteorite sources, its Ballad plugin, Ballad sources and
#                     both environments' Lua modules
#   BALLAD_LUA_CPATH  C modules for BALLAD_LUA (Ballad's ABI only)
#   METEORITE_LUA_CPATH  C modules for METEORITE_LUA (the project's ABI only)
#
# Each interpreter gets the C modules built for its own ABI. Pure-Lua modules
# are shared. Nothing here assumes a Lua version: Ballad and Meteorite each
# carry the runtime their environment was synced for.

BALLAD_ROOT="${METEORITE_BALLAD_ROOT:-$ROOT/../ballad}"
if [[ ! -f "$BALLAD_ROOT/src/main.lua" ]]; then
  echo "expected a Ballad checkout at $BALLAD_ROOT (set METEORITE_BALLAD_ROOT)" >&2
  exit 1
fi
BALLAD_ROOT="$(cd "$BALLAD_ROOT" && pwd)"

# Print the single Lua version directory (5.1, 5.4, ...) of an environment.
meteorite_env_lua_version() {
  local env_dir="$1" found="" dir
  for dir in "$env_dir"/share/lua/*/; do
    [[ -d "$dir" ]] || continue
    dir="${dir%/}"
    dir="${dir##*/}"
    if [[ -n "$found" && "$found" != "$dir" ]]; then
      echo "$env_dir has modules for several Lua versions ($found, $dir); run moon sync there" >&2
      return 1
    fi
    found="$dir"
  done
  if [[ -z "$found" ]]; then
    return 1
  fi
  printf '%s\n' "$found"
}

BALLAD_ENV="$BALLAD_ROOT/.moonstone/env"
if [[ ! -x "$BALLAD_ENV/bin/lua" ]] || ! BALLAD_LUA_VERSION="$(meteorite_env_lua_version "$BALLAD_ENV")"; then
  echo "Ballad checkout $BALLAD_ROOT has no synced environment; run: (cd \"$BALLAD_ROOT\" && moon sync)" >&2
  exit 1
fi
BALLAD_LUA="$BALLAD_ENV/bin/lua"

METEORITE_ENV="$ROOT/.moonstone/env"
METEORITE_LUA_VERSION=""
if [[ -n "${METEORITE_TEST_LUA:-}" ]]; then
  METEORITE_LUA="$METEORITE_TEST_LUA"
elif [[ -x "$METEORITE_ENV/bin/lua" ]]; then
  METEORITE_LUA="$METEORITE_ENV/bin/lua"
  METEORITE_LUA_VERSION="$(meteorite_env_lua_version "$METEORITE_ENV" || true)"
else
  echo "Meteorite checkout $ROOT has no synced environment; run: (cd \"$ROOT\" && moon sync)" >&2
  exit 1
fi

meteorite_lua_dirs() {
  local share="$1"
  printf '%s/?.lua;%s/?/init.lua' "$share" "$share"
}

LUA_PROJECT_PATH="${ROOT}/src/ballad_plugin/?.lua;${ROOT}/src/ballad_plugin/?/init.lua;${ROOT}/src/?.lua;${ROOT}/src/?/init.lua"
LUA_PROJECT_PATH+=";${BALLAD_ROOT}/dist/ballad/libexec/ballad/lua/?.lua;${BALLAD_ROOT}/dist/ballad/libexec/ballad/lua/?/init.lua"
LUA_PROJECT_PATH+=";$(meteorite_lua_dirs "$BALLAD_ENV/share/lua/$BALLAD_LUA_VERSION")"
LUA_PROJECT_PATH+=";${BALLAD_ROOT}/src/?.lua;${BALLAD_ROOT}/src/?/init.lua"
if [[ -n "$METEORITE_LUA_VERSION" ]]; then
  LUA_PROJECT_PATH+=";$(meteorite_lua_dirs "$METEORITE_ENV/share/lua/$METEORITE_LUA_VERSION")"
fi
LUA_PROJECT_PATH+=";;"

BALLAD_LUA_CPATH="$BALLAD_ENV/lib/lua/$BALLAD_LUA_VERSION/?.so"
if [[ -n "$METEORITE_LUA_VERSION" && "$METEORITE_LUA_VERSION" == "$BALLAD_LUA_VERSION" ]]; then
  BALLAD_LUA_CPATH+=";$METEORITE_ENV/lib/lua/$METEORITE_LUA_VERSION/?.so"
fi
BALLAD_LUA_CPATH+=";;"

if [[ -n "$METEORITE_LUA_VERSION" ]]; then
  METEORITE_LUA_CPATH="$METEORITE_ENV/lib/lua/$METEORITE_LUA_VERSION/?.so;;"
else
  # An explicit METEORITE_TEST_LUA brings its own C modules (or none).
  METEORITE_LUA_CPATH=";;"
fi

# Lua 5.2+ prefer LUA_PATH_5_x / LUA_CPATH_5_x over LUA_PATH / LUA_CPATH, and
# `moon run` / `moon exec` export them for the project's own ABI. Drop them so
# the paths chosen here apply to whichever interpreter runs.
METEORITE_VERSIONED_LUA_VARS=()
for meteorite_lua_suffix in 5_2 5_3 5_4 5_5; do
  METEORITE_VERSIONED_LUA_VARS+=(-u "LUA_PATH_$meteorite_lua_suffix" -u "LUA_CPATH_$meteorite_lua_suffix")
done
unset meteorite_lua_suffix

# Run Ballad from the sibling checkout on its own interpreter.
run_ballad() {
  env "${METEORITE_VERSIONED_LUA_VARS[@]}" LUA_PATH="$LUA_PROJECT_PATH" LUA_CPATH="$BALLAD_LUA_CPATH" \
    "$BALLAD_LUA" "$BALLAD_ROOT/src/main.lua" "$@"
}

# Run Lua with Ballad's interpreter and paths (scripts that load Ballad modules).
run_ballad_lua() {
  env "${METEORITE_VERSIONED_LUA_VARS[@]}" LUA_PATH="$LUA_PROJECT_PATH" LUA_CPATH="$BALLAD_LUA_CPATH" \
    "$BALLAD_LUA" "$@"
}

# Run Lua (a script path, or nothing for stdin) with Meteorite's interpreter.
run_meteorite_lua() {
  env "${METEORITE_VERSIONED_LUA_VARS[@]}" LUA_PATH="$LUA_PROJECT_PATH" LUA_CPATH="$METEORITE_LUA_CPATH" \
    "$METEORITE_LUA" "$@"
}
