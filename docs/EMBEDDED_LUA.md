# Embedded Lua

A hybrid server loads Lua at run time: the handlers the graph step lifted
from inline functions (`.meteorite/lua/inline/route_N.lua`,
`.meteorite/lua/plugins/*.lua`, `.meteorite/lua/tasks/task_N.lua`) and the
files `m.lua(...)` routes, plugins and tasks name. By default it reads them
from disk, relative to its working directory, so the binary has to run from
the project (or from a release root that ships them,
[release-compiler-contract.md](release-compiler-contract.md)), and an edit
shows after a reload without a rebuild.

`embed_lua` compiles them into the binary instead:

```zig
_ = meteorite.addService(b, .{ ..., .mode = "release-hybrid", .embed_lua = true });
```

```sh
zig build -Dembed-lua=true ...        # Meteorite's own build.zig
```

- The graph step (`METEORITE_EMBED_LUA=1`, set by the build) writes
  `pub const embedded_lua` into `graph.zig`: each file's run-time path and its
  bytes (`src/codegen/graph_zig.lua`). Without the option the table is empty.
- Every runtime loads through `zig/bridge/lua_chunks.zig`: the compiled-in
  copy when there is one, named `@<path>` as `luaL_loadfile` would name it
  (tracebacks read the same), else the file.
- A reload loads the same compiled-in copy: editing an embedded file needs a
  rebuild.
- Not embedded: modules the handlers `require`. They resolve through
  `package.path`/`package.cpath` as before (the project's `src/` and
  `.moonstone/env` relative to the working directory, then `LUA_PATH` and
  `LUA_CPATH`). A server whose handlers require application modules needs
  them on one of those paths.

Tested by `fixtures/tests/lifecycle.sh` (the `embedded_*` variants run the
server from an empty directory) and `tests/embedded_lua.lua`.
