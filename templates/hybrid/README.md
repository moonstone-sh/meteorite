# {{name}}

A hybrid Meteorite service with both inline Lua handlers and transportable Zig
handlers.

## Commands

```bash
moon sync
moon run scripts/dev.lua       # live reloads inline Lua edits where possible
moon run scripts/build.lua     # local dev binary at dist/server
./dist/server       # runs dist/server
moon run scripts/release.lua   # same-host hybrid deploy directory at dist/release
```

Deploy with `dist/release/bin/server`. Cross-target hybrid release is not fully unlocked until Moonstone provides upstream Lua runtime/package source provenance.
