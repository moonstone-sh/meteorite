# Meteorite Docs

Meteorite's root `README.md` is the public landing page. The guided
documentation and API reference live at
[meteorite.moonstone.sh](https://meteorite.moonstone.sh). This directory owns
durable product docs, design notes, roadmaps, maintenance records, and
historical archive material.

## Product Docs

- `examples.md` — copyable route and app shapes; not init templates.
- `deployment.md` — release layout, deployment model, backends and how many connections each serves at once, and non-goals.
- `benchmarks.md` — benchmark methodology, scripts, and result interpretation.
- `ipc-unix-socket.md` — Unix-socket IPC backends (`ipc_unixsocket`, `ipc_unixsocket_http`): concurrency, peer credentials, usage notes.
- `websockets.md` — WebSocket routes (`app:ws`), the `ctx.ws` API, topics and `ctx:publish`, limits, heartbeats and backend support.
- `lifecycle.md` — start-up and shutdown hooks (`app:on_start`, `app:on_stop`), timers (`app:every`, `app:after`, `ctx:after`, `ctx:every`), named tasks and outgoing WebSockets (`app:ws_client`, `ctx:ws_connect`).
- `EMBEDDED_LUA.md` — `embed_lua` / `-Dembed-lua`: compile the route, plugin and task Lua files into the binary so the server runs from any working directory.
- `streaming.md` — streamed responses (`ctx:stream`, `ctx:send_file`), Server-Sent Events (`ctx:sse`), disconnects and backpressure.
- `event-loop.md` — the `event_loop` connection strategy: how it works, choosing a strategy, measurements.
- `unix-socket.md` — `fast_http` on a Unix-domain socket (a named pipe on Windows) alongside (or instead of) TCP; `ctx:peer()` for local clients.
- `multipart.md` — multipart uploads (`multipart = {...}` routes, `ctx:form()`): limits, temp files, errors.
- `typed-route-contexts.md` — how route handlers get a specific `c` type in the editor, the `.luarc.json` prerequisite, and why no LuaLS plugin is needed.
- `release-compiler-contract.md` — release compiler contract, validation gates, and implementation checklist.
- `release-process.md` — tag preparation, source-package verification, checksum, and publishing sequence.
- `release-notes/` — versioned user-facing release notes.

## Architecture And Design Notes

- `architecture/composition-lifecycle-decisions.md` — canonical scope, pipeline, plugin, and lifecycle decisions.
- `design/route-contract.md` — canonical route contract and pipeline lowering model.
- `design/openapi.md` — OpenAPI 3.1 generation design.
- `design/unix-socket-backend-discovery.md` — Unix-socket backend discovery and migration notes.
- `design/stateful-hmr-supervisor.md` — stateful live-reload supervisor design.

## Roadmaps

- `roadmap/v0.1-ga.md` — v0.1 support matrix, release gates, CI runner contract, and deferred scope.
- `roadmap/web-standards.md` — HTTP/web standards coverage and future work.
- `roadmap/hono-parity.md` — Hono comparison and parity roadmap.
- `roadmap/ipc-unix-socket-http.md` — HTTP-over-Unix-socket roadmap.

## Maintenance And Archive

- `maintenance/composition-lifecycle-implementation-audit.md` — scope and lifecycle implementation audit record.
- `maintenance/composition-lifecycle-doc-review.md` — public composition guide verification matrix.
- `maintenance/release-candidate-audit-2026-07-17.md` — current v0.1 GA gate audit.
- `maintenance/release-candidate-audit-2026-07-14.md` — latest v0.1 service-layer release audit result.
- `maintenance/docs-stabilization.md` — docs tree stabilization record.
- `archive/` — historical validation, claim-safety, and framework-guidance artifacts.
