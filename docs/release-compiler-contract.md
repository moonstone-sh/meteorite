# Meteorite Release Compiler Contract

Meteorite release export should be treated as a compiler contract over one normalized application graph. Lua may construct the graph in every release mode; the mode only changes which runtime execution nodes the final graph is allowed to retain and what target artifacts must be materialized.

## Contract Modes

### Static

`meteorite.release({ mode = "static" })` validates the graph as a Zig-only runtime artifact.

Allowed:

- Lua DSL code that runs on the host to produce the graph.
- Lua plugins/macros that expand entirely into graph facts or Zig/static references during graph construction.
- Generated Zig route tables, handler bindings, static route constants, and compile-time-known limits.

Forbidden:

- inline Lua route handlers retained in the emitted graph;
- `m.lua(...)` file/module route handlers retained in the emitted graph;
- scoped plugin runtime `execute` functions retained in the graph;
- plugin handlers that lower to Lua runtime handlers;
- any other runtime node that requires an embedded Lua interpreter after export.

Failure must list each retained Lua runtime node with source location and suggest either `mode = "hybrid"` or replacing the non-graphable Lua with Zig/graph-expanded equivalents.

### Hybrid

`meteorite.release({ mode = "hybrid" })` validates the same graph as a mixed Zig + Lua runtime artifact.

Allowed:

- all static-mode graph construction behavior;
- retained inline Lua route handlers;
- retained Lua file/module handlers;
- retained scoped Lua plugin execution nodes.

Required when Lua runtime nodes remain:

- materialize the target Lua runtime, not the developer machine's host runtime;
- materialize target-compatible pure Lua modules;
- rebuild/materialize target-compatible Lua C modules for the selected runtime ABI;
- emit artifact-local runtime metadata so the server can set `LUA_PATH` and `LUA_CPATH` without depending on the host `.moonstone/env`.

For same-host development exports, the current implementation can package the materialized `.moonstone/env` Lua module trees. For cross-target exports, the compiler must require Moonstone store facts for target runtime source/module source before building.

## API Shape

```lua
local release = meteorite.release({
  mode = "hybrid", -- or "static"
  target = "aarch64-linux-gnu", -- e.g. Raspberry Pi 5
  optimize = "ReleaseFast",
  runtime = {
    id = "lua@5.4.7",
    abi = "lua54",
    source_payload_path = "/store/.../lua-5.4.7.tar.gz",
  },
})
```

`mode` selects validation over the normalized graph. It should not select a separate graph builder.

### Lua payload (`lua_modules = "inputs"`)

By default a hybrid release ships every Lua package's module tree
(`lua_modules = "packages"`). To ship only what the server needs, pass an
upstream node that produces Lua modules, for example a Quaver build, as the
release's input:

```lua
local quaver = p:use(require("quaver.ballad"))
local sources = p.source.files({ "**/*.lua" }, { root = ".moonstone/env/share/lua/5.4" })
local payload = quaver.optimize(sources, { mode = "strict", format = "files", entry = "app.handlers.home" })
local release = m.release(payload, {
  mode = "hybrid",
  backend = "fast_http",
  lua_modules = "inputs",
  lua_externals = { "lfs" }, -- optional: modules the server's environment provides
})
```

- Every `.lua` asset whose path is a module path (`a/b.lua`, optionally
  under `lua/`) ships as `lua/a/b.lua`. Other assets, such as reports, are
  ignored. Flavor-tagged files (`x@lua54.lua`) fail: select variants first.
- Handler files, lifted inline chunks, and project modules they require still
  ship from the project. When the payload provides a project module, the
  payload's copy ships instead, since `src/?.lua` precedes `lua/?.lua` on the
  server's path.
- Lua C modules still come from `packages`; a Lua payload can't carry them.
- **Closure check:** every literal `require` in the shipped Lua must resolve
  to a shipped module, a shipped C module, a standard library, or an entry of
  `lua_externals`. Otherwise the release fails, before the server build, with
  each missing module and the file that requires it. Dynamic requires are not
  checked.
- `meteorite-release.json` records `lua_modules = { source, modules, externals }`.

Meteorite does not know what produced the payload, so the payload node must
emit plain module files. Quaver's `format = "files"` does; a single-file bundle
does not fit handlers that the server loads by path.

## Moonstone/Ballad Store Contract

The Moonstone Ballad plugin should expose runtime and package facts from the Moonstone store:

- selected runtime identity, version, ABI, and target support;
- host runtime executable path used only for graph construction;
- runtime binary artifact path in the content-addressed store;
- runtime source payload path in the content-addressed store;
- runtime headers/libs metadata when materialized;
- pure Lua module payloads selected by the project lock;
- Lua C-module source payloads and ABI metadata selected by the project lock.

Meteorite consumes those facts as compiler inputs. Static mode may ignore target Lua materialization because the validated graph cannot retain Lua runtime nodes. Hybrid mode must fail if retained Lua nodes exist and the required target Lua facts are unavailable.

## Current Implementation Status

Implemented now:

- `meteorite.release` creates one normalized graph and validates it as `static` or `hybrid`.
- Static mode fails before Zig build when retained Lua runtime execution nodes are present.
- Hybrid mode records release-contract metadata in `meteorite-release.json`.
- Hybrid cross-target mode fails early when retained Lua runtime nodes exist but no Lua runtime source payload is supplied.
- Hybrid same-host mode packages lifted inline chunks, explicit Lua handler/module sources, discovered project-local `require(...)` dependencies, and current Moonstone Lua module/C-module trees, or a closure-checked Lua payload from an input node (`lua_modules = "inputs"`, verified by `fixtures/tests/lua-payload-release.sh`).
- Lua file handlers (`m.lua(ref, { path = ... })`) compile in the optimized and single-owner hybrid runtimes, which previously indexed only inline chunks (`unknown inline Lua route`).
- `meteorite.release({ project = moonstone.project(...) })` consumes Moonstone runtime/package store facts automatically.
- Cross-target hybrid release invokes `scripts/build-target-lua.sh` to build PUC Lua from `runtime.source_payload_path` with `zig cc` and passes the result to Zig via `-Dlua-root`.
- Cross-target hybrid release schedules per-package Lua C-module rebuilds through `scripts/build-lua-cmodule.sh` when C-module packages expose `source_payload_path` and `rockspec_payload_path`.

Cross-target PUC Lua compilation is verified for the v0.1 Linux matrix:

- `scripts/build-target-lua.sh` successfully cross-compiles PUC Lua 5.4.7 for `aarch64-linux-gnu` using `zig cc` from the upstream source archive.
- `scripts/build-target-lua.sh` also successfully cross-compiles PUC Lua 5.4.7
  for `x86_64-linux-gnu`; both targets pass `tests/release-gate.sh`.
- Static release cross-compilation (e.g. `zig build install-server -Dmode=release-static -Dtarget=aarch64-linux-gnu`) produces a statically linked ELF binary.
- Hybrid release cross-compilation with a target-built `liblua.a` produces a binary with the target Lua runtime linked in.
- The full chain works: Moonstone store source provenance (`source_kind = "puc_lua_source"`, `source_payload_path`) → Ballad `hydrate_runtime()` → Meteorite `release_contract.validate_target_lua()` → `build-target-lua.sh` → `zig build -Dlua-root=...`.
- Fixed `build-target-lua.sh` find depth: `-maxdepth 2` → `-maxdepth 3` so `lua-<ver>/src/lua.c` is discovered in standard upstream source archives.

Known limitations:

- LuaJIT cross-target hybrid releases fail explicitly today; support needs a separate target matrix and host `buildvm` stage.
- Lua C-module rebuilds currently rely on package rockspecs and a local `luarocks` executable; packages without existing source/rockspec payloads, or with unsupported source archive formats, fail during contract validation with package-specific diagnostics.
- Moonstone runtime/package descriptors should consistently publish source payloads for all production-supported hybrid targets.
- `build.zig` preserves absolute `-Dgraph-input`, `-Dgraph-output`, and `-Dlua-root` paths when joining project-local build options.

## Responsibility-Structure Cleanup Checklist

Meteorite should be organized by compiler/runtime responsibility, not by historical growth. Large mixed-purpose files should be split until each module owns one clear concern.

- [x] Unroll Lua source into `src/{core,codegen,ballad,cli,utils}` with public Meteorite facades.
- [x] Finish splitting `src/codegen/emitter.lua` into focused compiler modules:
  - [x] static asset compiler/scanner/manifest builder;
  - [x] Zig graph type/table emitter;
  - [x] handler binding/stub sync;
  - [x] partition hash/diff reporting;
  - [x] build report/LSP aid generation.
- [x] Finish splitting `src/meteorite.lua` into:
  - [x] public DSL/app construction;
  - [x] route macros such as `m.site`;
  - [x] handler factories such as `m.file` and `m.dir`;
  - [x] schema/validator exports.
- [x] Split `src/ballad/` into:
  - [x] release contract validation;
  - [x] release manifest generation;
  - [x] Moonstone runtime/package asset collection;
  - [x] zig task argument construction.
- [x] Move user-facing Zig project layout from `native/` to `zig/` and keep `native_task` wording only where Ballad/Moonstone APIs require it.
- [x] Keep Meteorite init templates execution-mode focused:
  - [x] minimal Lua-first hybrid app;
  - [x] static Zig-handler app;
  - [x] hybrid Lua + Zig app;
  - [x] CRUD moved to `docs/examples.md` instead of `meteorite init`.
- [x] Remove the Meteorite template from Moonstone; Meteorite owns Meteorite project scaffolding.
- [x] Add CLI discovery/readiness commands:
  - [x] `meteorite help` / `--help` and command-specific help;
  - [x] `meteorite doctor` readiness checks.
- [x] Split `zig/bridge.zig` into Lua runtime responsibilities:
  - [x] Lua state lifecycle;
  - [x] cached inline handler refs and live reload epochs;
  - [x] Lua context API bindings;
  - [x] Lua context table and handler argument construction;
  - [x] embedded Lua context helper source strings;
  - [x] Lua return-value response handling;
  - [x] capability bridge calls;
  - [x] debug/dev-only state.
- [x] Split `zig/meteorite.zig` into server responsibilities:
  - [x] request dispatch/router integration;
  - [x] static file serving;
  - [x] request validation/limits;
  - [x] cached Date header clock;
  - [x] diagnostics/meta endpoints.
- [x] Replace shell-based static scanning with a portable Lua/Zig filesystem walker.
- [x] Replace manually concatenated JSON release manifests with the local JSON encoder.
- [x] Add scenario tests for:
  - [x] `meteorite init` minimal/static/hybrid local developer flow;
  - [x] `meteorite help` and `meteorite doctor` smoke coverage;
  - [x] inline Lua live reload with two or more edits;
  - [x] static release export after deleting source `site/dist`;
  - [x] native hybrid release packaging pure Lua modules;
  - [x] native hybrid release packaging Lua C modules;
  - [x] cross-target hybrid release with target Lua source provenance (`fixtures/tests/cross-target.sh`);
  - [x] cross-target hybrid release with rebuilt Lua C modules;
- [x] no host absolute paths or `.moonstone/env` leaks in static release text metadata.
- [x] Ensure Moonstone Lua runtime packages expose upstream source provenance, not prebuilt runtime blobs, so Meteorite can cross-build transportable hybrid releases such as `aarch64-linux-musl`.
- [x] Document the dev workflow and release ownership boundary (`meteorite dev`, Ballad-owned release via `meteorite.ballad`).
- [x] Document the stable v0.1 deploy layout contract as a concise contract section.

## Fixture Publication Checklist

Fixtures should be shaped like small public examples, not incidental local scratch projects. Each fixture needs a distinct goal, a stable command surface, and no committed generated artifacts.

- [x] Move app fixtures under `fixtures/apps/<name>` with fixture-local `partiture.lua` files.
- [x] Add `fixtures/README.md` with fixture goals, standards, and publication rules.
- [x] Add fixture-local READMEs documenting purpose, coverage, and ownership.
- [x] Split benchmark routes into `fixtures/apps/bench-service` so showcase stays demo-focused.
- [x] Update benchmark scripts and root `moon exec -- bash bench/run.sh` commands to use `bench-service`.
- [x] Remove committed fixture build outputs and ignore only fixture-root generated artifacts.

## Target Hybrid Build Flow

1. Host Lua evaluates the Meteorite app and produces the normalized graph.
2. Meteorite validates the graph using the selected release mode.
3. If hybrid retains Lua nodes, Meteorite asks Moonstone/Ballad for target runtime and module source facts.
4. Meteorite builds target Lua with `zig cc` and selected Zig target flags.
5. Meteorite builds the server against the target Lua headers/library when needed.
6. Meteorite collects release files:
   - `bin/server`;
   - target-built `liblua` if dynamically linked;
   - lifted inline Lua chunks;
   - external Lua handler/plugin files;
   - pure Lua package modules;
   - target-built Lua C modules.
7. Meteorite emits artifact-local runtime metadata and uses it at startup for `LUA_PATH`/`LUA_CPATH`.

## Stable v0.1 Deploy Layout Contract

A release export is a self-contained directory tree. It must be movable to another path on the same target platform without depending on the source checkout, `.meteorite/graph/`, `.moonstone/env/`, `.zig-cache/`, or `dist/server` from the developer machine.

Required root files and directories:

```text
dist/release/
├── bin/
│   └── server
├── meteorite-release.json
├── static/              # only when static assets are retained
├── lua/                 # hybrid only: pure Lua modules and lifted chunks
├── lib/                 # hybrid only: Lua C modules and runtime libs when needed
└── runtime/source/      # cross-target hybrid only: source provenance artifacts
```

The release manifest is the source of truth for the layout. It records:

- `format = "meteorite.release.v0"`;
- release `mode`, target ABI, backend transport/protocol, and graph hash;
- retained Lua runtime node count and details;
- static asset entries with request path, artifact path, content type, length, ETag, cache policy, and compressed variants;
- target Lua runtime status, source kind, and packaged source artifact path when applicable;
- backend socket configuration for Unix-socket transports.

Static release guarantees:

- no retained Lua runtime execution nodes;
- no required Lua runtime tree;
- no source-checkout dependency after copying the release directory;
- static assets are copied into the release artifact rather than served from source paths.

Hybrid release guarantees:

- lifted inline Lua chunks and Lua handler/module sources needed at request time are copied into the release artifact;
- same-host releases may package the host Moonstone runtime/module trees as artifact-local `lua/` and `lib/` trees;
- cross-target releases must use target-compatible Lua runtime/module artifacts or fail before producing a misleading deployable release;
- runtime lookup must be artifact-local through manifest/runtime metadata, not host `.moonstone/env` paths.

Non-goals for v0.1:

- serverless or edge packaging (explicitly rejected by release adapter validation today);
- built-in process supervision;
- TLS termination;
- container image generation;
- automatic schema/client SDK publication.

## Missing Runtime Source Diagnostic

Hybrid cross-target release should fail before build when retained Lua nodes require target Lua but Moonstone cannot provide source:

```text
meteorite.release({ mode = 'hybrid', target = 'aarch64-linux-gnu' }) failed the release compiler contract.

Hybrid mode may retain Lua runtime execution nodes, but cross-target release must materialize target Lua and target Lua modules.

Missing:
  source_payload_path

Hint: pass runtime = { source_payload_path = ... } from the Moonstone/Ballad plugin, set lua_source/runtime_source, or build static after replacing Lua runtime handlers/plugins.
```

## Contract Standardization

The route declaration system is being standardized around a single
graph-readable contract. See `src/core/contract.lua` for the implementation.

### Completed

- [x] Define canonical `RouteContract` with method, route, id, name, policy, pipeline, hooks, meta
- [x] Implement `PipelineBuilder` with `ctx:transform()`, `ctx:handle()`, `ctx:hook()`
- [x] Define `StageContract` with kind (transform|handle|hook), strat (inline_lua|lua|zig|rust)
- [x] Lower legacy `opts.handler` to pipeline stage (sugar)
- [x] Add strict route declaration validation (missing route, conflicting fields, duplicate ids)
- [x] Add Rust strategy rejection with clear message
- [x] Add hook phase model (pre_tree, post_match, pre_handler, post_handler, observe, error)
- [x] Add graph serialization for inspection (`contract.serialize()`)
- [x] Wire `contract.build()` into `meteorite.lua` `add_route`
- [x] Canonical table form works in static and hybrid modes
- [x] Legacy form compatibility preserved
- [x] Add `meteorite routes` command for graph inspection
- [x] Add `meteorite routes --graph` JSON output
- [x] Add migration hints for legacy route signatures
- [x] Tests: contract parser (23 tests, 73 assertions)

### Implemented

- [x] Transformer semantics: Zig transform stages run in pipeline order through generated stage bindings
- [x] Handler semantics: pipeline with no explicit handler (transform-only flagged in contract.build)
- [x] Hook phase enforcement: phase permissions at graph validation ()
- [x] Plugin model: `PluginContract`, graph mutation API ()
- [x] First-party plugin: cache ()
- [x] First-party plugin: idempotency ()
- [x] First-party plugin: cache (`src/core/plugins/cache.lua`)
- [x] First-party plugin: idempotency (`src/core/plugins/idempotency.lua`)
- [x] Pipeline stage representation in Zig graph types (PipelineStage in graph.zig, pipeline field on Route)
- [x] Native stage compilation contract for Zig stages (stage paths captured in graph, Zig stages call graph bindings)
- [x] Dev endpoint `/__meteorite/graph` for runtime graph inspection
- [x] Graph JSON snapshot tests (`tests/routes_graph.lua`)
- [x] Diagnostics: pipeline failure with route id, stage id, kind, strat, path, owner
- [x] Dev endpoint `/__meteorite/graph` for runtime graph inspection
- [x] Runtime transform execution (Zig transform stages run in pipeline order)
- [x] Runtime hook execution (Zig hooks run in phase-validated pipeline order)
- [x] Plugin wiring into meteorite.lua app:use (graph plugins registered, run_passes in normalize_app)
- [x] Documentation: canonical route contract, pipeline declaration, transform notation (`docs/design/route-contract.md`)
