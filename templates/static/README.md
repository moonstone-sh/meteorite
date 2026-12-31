# {{name}}

A static Meteorite service: Lua declares the graph at build time, but request
handling is pure Zig and `moon run scripts/build.lua` emits a server without the Lua runtime.

## Commands

```bash
moon sync
moon run scripts/graph.lua
moon run scripts/build.lua     # local dev binary at dist/server
./dist/server       # runs dist/server
moon run scripts/release.lua   # static deploy directory at dist/release
```

Deploy with `dist/release/bin/server`. Static releases contain the server, manifest, and frozen static assets without a runtime `.moonstone/env` dependency.
