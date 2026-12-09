# Meteorite IPC over Unix Sockets

Meteorite now has two Unix-socket backends with intentionally different semantics:

| Backend | Transport | Protocol | Authoring model |
|---|---|---|---|
| `ipc_unixsocket` | Unix domain stream socket | `meteorite.ipc.v0` | Native `app:message(...)` graph messages |
| `ipc_unixsocket_http` | Unix domain stream socket | HTTP/1.1 | Existing `app:get`, `app:post`, static files, CORS, cookies, redirects |

Use `ipc_unixsocket` for local IPC/message APIs. Use `ipc_unixsocket_http` when you need existing HTTP routes to remain HTTP-compatible while moving the listener from TCP to a Unix socket.

Both serve clients concurrently (since 0.9.0): a client that connects and sends nothing does not hold the others up.

## Concurrency

- `ipc_unixsocket_http` is `fast_http` listening only on the Unix socket from `--unix-socket-path` / `--unix-socket-mode` (`-Dunix-socket-path`, `-Dunix-socket-mode`, default `0660`). It runs under `-Dfast-http-strategy`: `event_loop` by default (since 0.9.0; docs/event-loop.md, measurements below), or `threaded_probe` / `pool` when the option is given and has everything `fast_http` has: keep-alive, streams, SSE, WebSockets, uploads, `ctx:peer()`. It is the same server as `m.app({ unix_socket = ..., tcp = false })` on `fast_http` (docs/unix-socket.md); the difference is only where the socket options come from (build options rather than the app). App `unix_socket` / `tcp` options are refused with this backend, as before.
- `ipc_unixsocket` runs `meteorite.ipc.v0` on the event-loop strategy (a pool where the OS has no epoll or kqueue): a connection waiting between frames is parked and holds no worker; frames are answered by `-Dfast-http-workers` workers (default: one per CPU). The wire format is unchanged: frames on one connection are answered in order, with their request ids.
- Both have read and idle timeouts (docs/deployment.md): a request head or frame must arrive within `-Dfast-http-read-timeout-ms` (default `10000`) of its first byte, and a connection with nothing under way is closed after `-Dfast-http-idle-timeout-ms` (default `5000`); the app can set them (`read_timeout_ms`, `idle_timeout_ms`). A connection out of time is closed without an answer. Until 0.9.0 a client that sent part of a request or frame and stopped held a worker or thread until it disconnected.

Before 0.9.0 both served one connection at a time with no idle timeout.

On Windows (since 0.10.0) `ipc_unixsocket_http` listens on a named pipe: `-Dunix-socket-path=\\.\pipe\<name>`; the pipe admits only the server's user, and `0660` stays owner-only there (docs/unix-socket.md, "Windows: a named pipe"). `ipc_unixsocket` remains Unix-only.

Both bind like `fast_http`'s Unix listener (`zig/backends/unix_listen.zig`): a socket left by a run that is gone is replaced, a live socket (another instance still listening) is refused with `AddressInUse`, any other file at the path is kept and refused with `StalePathIsNotSocket`, the socket is created with at most the requested mode's permissions, and it is deleted on shutdown. Until 0.9.0 both replaced a live socket.


### Why `event_loop` is the default

`bench/unix-strategies.sh --rounds 3` (0.9.0, Intel i9-7900X, 20 threads,
Linux 7.2, release-hybrid / ReleaseFast, 8 workers for `pool` and
`event_loop`, a Zig handler answering `ok`, oha over the socket on the same
machine, 10 s per run; median of 3 runs, p50/p99 medians too):

| clients | strategy | req/s | p50 ms | p99 ms | note |
| --- | --- | ---: | ---: | ---: | --- |
| 1 keep-alive | threaded_probe | 46,361 | 0.019 | 0.036 | |
| 1 keep-alive | pool | 60,991 | 0.014 | 0.030 | |
| 1 keep-alive | event_loop | 40,455 | 0.023 | 0.040 | |
| 8 keep-alive | threaded_probe | 112,685 | 0.061 | 0.210 | |
| 8 keep-alive | pool | 345,572 | 0.021 | 0.031 | |
| 8 keep-alive | event_loop | 235,128 | 0.031 | 0.054 | |
| 64 keep-alive | threaded_probe | 114,579 | 0.045 | 7.720 | |
| 64 keep-alive | pool | 219,093 | 0.041 | 0.059 | only 8 clients served: 56 got no answer within 5 s |
| 64 keep-alive | event_loop | 628,542 | 0.090 | 0.434 | |
| 1, new connection per request | threaded_probe | 14,366 | 0.063 | 0.120 | |
| 1, new connection per request | pool | 22,782 | 0.041 | 0.077 | |
| 1, new connection per request | event_loop | 22,627 | 0.041 | 0.078 | |

`pool` is fastest with few clients (about 10 µs less per request than
`event_loop`, which hands each readable connection from its loop thread to a
worker), but a keep-alive client holds a worker for as long as it stays
connected, so clients beyond the worker count wait (up to the idle timeout).
`event_loop` serves every client at any concurrency, holds no thread for idle
connections and scales best; `threaded_probe` spends a thread per connection.
A local IPC server typically has long-lived pooled clients, so `event_loop` is
the default; `-Dfast-http-strategy=pool` suits a known, small number of busy
clients.

## Backend Selection

CLI build selection:

```bash
meteorite build --backend ipc_unixsocket \
  --mode hybrid \
  --unix-socket-path /tmp/meteorite.sock \
  --unix-socket-mode 0660

meteorite build --backend ipc_unixsocket_http \
  --mode hybrid \
  --unix-socket-path /tmp/meteorite-http.sock
```

The same with `zig build`: `-Dbackend=ipc_unixsocket_http -Dunix-socket-path=/tmp/meteorite-http.sock` (add `-Dfast-http-strategy=pool` or `threaded_probe` to choose another strategy than `event_loop`).

For repeatable project defaults, put the same explicit arguments in a
Moonstone script or generated Ballad partiture. Meteorite no longer reads a
`[server]` manifest section. `meteorite doctor` reports project/tool health;
the selected socket path and mode are validated by the invocation that builds
or checks the target. Socket paths must be absolute. Stale unlinking only
removes an existing Unix-domain socket; regular files and other unsafe paths
are rejected.

## Native Message Naming

Native IPC does not privately derive route identity inside the backend. Message identity is graph-owned:

```lua
local m = require("meteorite")
local app = m.app()

app:message("users.get", {
  metadata = { id = m.u64() },
}, function(ctx)
  return ctx:json({ id = tonumber(ctx:param("id")) })
end)

return app
```

Message names are dot-separated identifiers such as `users.get`, `cache.invalidate`, or `worker.render.thumbnail`. The CLI accepts slash form as local tooling sugar:

```bash
meteorite ipc send --socket /tmp/meteorite.sock --route users/get --metadata id=42
```

The slash form is normalized to `users.get` by the CLI. The native backend itself dispatches exact graph message names and does not treat `GET /users/42` as a native message unless an explicit compatibility path is used.

## IPC Frame Basics

`ipc_unixsocket` uses deterministic length-prefixed frames. Request frames are little-endian:

```text
u32 frame_len
u16 version
u16 flags
u64 request_id
u16 route_len
u16 meta_len
u32 body_len
route bytes
metadata bytes
body bytes
```

Response frames carry:

```text
request_id
result_code
content_type
metadata
body
```

Result codes are Meteorite IPC result codes, not raw HTTP status codes: `ok`, `not_found`, `method_not_allowed`, `validation_error`, `payload_too_large`, `malformed_message`, `unauthorized_peer`, `busy`, `timeout`, and `internal_error`.

## Portable Context APIs

These APIs are portable across HTTP and native IPC when the route/message provides the relevant data:

```lua
ctx:param(name)
ctx:query(name)
ctx:body()
ctx:json_body()
ctx:text(body_or_status, ...)
ctx:json(value, ...)
ctx:bytes(status, content_type, body, ...)
ctx:set(key, value)
ctx:get(key)
ctx:log(level, message, fields, opts)
ctx:request_id()
```

Native IPC also exposes:

```lua
ctx:message()        -- current graph message name
ctx:metadata(name)   -- IPC metadata value
```

HTTP-only helpers remain HTTP-only under `ipc_unixsocket`: CORS, cookies, redirects, secure headers, raw HTTP headers, static files, ETag/cache helpers, conditional requests, `HEAD`, `OPTIONS`, and `405 Allow`. Use `ipc_unixsocket_http` when those semantics are required.

## Manual Testing

Native IPC:

```bash
meteorite ipc send --socket /tmp/meteorite.sock --message health.get
meteorite ipc send --socket /tmp/meteorite.sock --message users.get --metadata id=42 --json
meteorite ipc stats --socket /tmp/meteorite.sock
meteorite ipc inspect --socket /tmp/meteorite.sock
```

HTTP over Unix socket:

```bash
curl --unix-socket /tmp/meteorite-http.sock http://localhost/health
curl --unix-socket /tmp/meteorite-http.sock -I http://localhost/static/hello.txt
```

## Benchmark Requirements

IPC benchmark rows must report more than throughput. Claim-grade rows need accepted/completed counters, active/inflight counts, queue depth, max queue depth, worker queue max, budget rejections, backpressure, malformed/oversized/protocol errors, dropped/connection errors, and bytes read/written.

`ipc_unixsocket` exposes safe control messages for metadata and stats:

```text
meteorite.bench.meta
meteorite.bench.stats
meteorite.bench.stats.reset
```

The CLI wraps these as `meteorite ipc inspect` and `meteorite ipc stats` so native IPC benchmarks do not require HTTP endpoints.

## Deployment Notes

For systemd, launchd, or another supervisor:

- Put sockets in a supervisor-managed runtime directory such as `/run/meteorite/meteorite.sock` on Linux or a controlled app runtime directory on macOS.
- Use `mode = "0660"` and group ownership to limit local clients.
- Enable `unlink_stale = true` only for the intended socket path.
- Do not place sockets inside source/build directories.
- Treat `ipc_unixsocket_http` as HTTP from an application-security perspective, even though the transport is local.

Peer credential authorization is available on supported local Unix-socket platforms, but it complements filesystem permissions, process supervision, and OS user/group ownership rather than replacing them.

## Peer Credential Portability

Peer credentials are platform-specific IPC facts:

- Linux exposes Unix-socket peer credentials through `SO_PEERCRED` (`pid`, `uid`, `gid`).
- macOS and BSD-family systems expose similar but not identical local peer facts through platform-specific socket APIs such as `LOCAL_PEERCRED`/`getpeereid`.
- Unsupported targets must fail startup if peer credentials are required by config, rather than silently allowing all peers.
- `-Drequire-peer-credentials=true` is fail-closed: unsupported targets return `PeerCredentialsUnsupported` at startup instead of serving unauthenticated peers.
- Release manifests record peer policy fields (`require_peer_credentials`, `peer_allow_uid`, `peer_allow_gid`) under backend socket metadata for auditability.
- When peer credentials are required, supported targets read local peer identity and expose safe facts through `ctx:peer()` as `{ uid, gid, pid? }`.
- `-Dpeer-allow-uid` / `-Dpeer-allow-gid` narrow the policy to one uid and/or gid; a connection whose peer the kernel cannot report is refused.
- Unauthorized peers are rejected with the deterministic IPC `unauthorized_peer` result code (`ipc_unixsocket`) or `403 unauthorized peer` and a closed connection (`ipc_unixsocket_http`), and counted separately as `unauthorized_peers`.
- The policy applies to every connection over a Unix socket: `ipc_unixsocket`, `ipc_unixsocket_http`, and `fast_http`'s `unix_socket` listener. `fast_http` connections over TCP are not subject to it.
- Continue to deploy with filesystem permissions and supervisor-owned runtime directories; peer authorization is an additional local check, not a replacement for socket permissions.


---

## Native IPC Status And Plan

> Migrated from the former native IPC status document during docs stabilization.


Purpose: make `ipc_unixsocket` the native Meteorite message backend. It is not HTTP over a Unix socket and must not dispatch HTTP routes by method/path. It consumes first-class graph messages declared with `app:message`.

Last reviewed: 2026-07-11

## Architecture Principle

Meteorite has separate graph projections:

```text
HTTP authoring:     app:get('/users/:id', handler)       -> HTTP route graph -> std_http | fast_http | ipc_unixsocket_http (fast_http on a Unix socket)
Message authoring:  app:message('users.get', handler)    -> message graph    -> ipc_unixsocket
```

`ipc_unixsocket` owns native IPC semantics:

- Wire protocol: `meteorite.ipc.v0` length-prefixed frames.
- Dispatch identity: exact graph message name such as `users.get`.
- Parameters: explicit IPC metadata validated by the message graph.
- Query: explicit IPC metadata, not HTTP query syntax unless a future message schema names it.
- Result codes: Meteorite IPC result codes, not raw HTTP status semantics.

HTTP semantics are intentionally unavailable here: CORS, cookies, redirects, static files, conditional requests, `HEAD`, `OPTIONS`, and `405 Allow` are HTTP backend responsibilities.

## Phase N0 — Split Cleanup

- [x] Rename canonical backend value from legacy `unix_socket` to `ipc_unixsocket`.
- [x] Remove HTTP compatibility dispatch (`GET /path`) from native IPC.
- [x] Keep IPC frame parsing/writing and Unix socket binding work under `ipc_unixsocket`.
- [x] Runtime info reports `backend = "ipc_unixsocket"`, `transport = "unix"`, `protocol = "meteorite.ipc.v0"`.
- [x] Release manifests and build reports use `ipc_unixsocket`.

## Phase N1 — Message Authoring API

- [x] Add `app:message(name, handler)` and `app:message(name, options, handler)`.
- [x] Add canonical table form `app:message({ name = "users.get", metadata = ..., body = ..., pipeline = ... })`.
- [x] Validate message names as dot-separated identifiers.
- [x] Store message graph nodes separately from HTTP routes.
- [x] Preserve existing handler strategies: inline Lua, Lua file/module, Zig symbol/file, and pipeline stages.

## Phase N2 — Message Graph IR

- [x] Add generated message graph arrays/types distinct from route arrays/types.
- [x] Include message metadata validators, body validators, capabilities, runtime class, source location, and handler/pipeline.
- [x] Detect duplicate message names independently from HTTP route IDs.
- [x] Graph inspection reports `messages` separately from `routes`.
- [x] Release manifests include message entries without inventing HTTP projections.

Annotation: messages are now normalized into `graph.messages`, generated as `pub const messages`, emitted into `messages.zon`, and dispatched by native IPC without entering HTTP route buckets. Shared handler/codegen paths still reuse the route-shaped Zig node type internally until a deeper type rename is worthwhile.

Annotation: canonical table-form messages now lower through the canonical route contract with an internal message route projection, preserving metadata/body/pipeline fields while still landing in `graph.messages` instead of HTTP route buckets.

## Phase N3 — Native Dispatch And Context

- [x] Dispatch IPC frames only by exact `message.name`.
- [x] Populate `ctx:message()` from the matched message graph node.
- [x] Populate `ctx:metadata(name)` from IPC metadata.
- [x] Keep portable response/body helpers routed through the shared context vtable: `ctx:body`, `ctx:text`, `ctx:json`, `ctx:bytes`, `ctx:set`, `ctx:get`, `ctx:log`, `ctx:request_id`.
- [x] Gate HTTP response headers, cookies, and redirects with backend capability diagnostics.
- [x] Keep `ctx:header(name)` HTTP-only; native IPC uses `ctx:metadata(name)` instead.
- [x] Add IPC-specific coverage for `ctx:json_body` and richer metadata/body validation failures.

Annotation: N3 now has a native message-only dispatch path. `health.get` matches only `message.name = "health.get"`; slash aliases such as `health/get` and HTTP route text such as `GET /health` return `not_found`. Lua handlers can read `ctx:message()` and `ctx:metadata("id")`; `ctx:header("id")` returns nil on `ipc_unixsocket`. HTTP-only response headers, cookies, and redirects are rejected through backend capabilities; Lua pcall failures currently surface as deterministic `internal_error` IPC responses with the specific capability error logged by the route boundary.

Annotation: IPC fixture coverage now asserts malformed JSON, missing JSON fields, invalid JSON field types, successful `ctx:json_body()` parsing, and structured `meteorite.validation.*` response metadata for native IPC messages.

## Phase N4 — Validation And Observability

- [x] Validate message metadata through message schemas.
- [x] Map metadata validation failures to `validation_error` with IPC diagnostic metadata.
- [x] Count accepted/completed messages, malformed frames, oversized frames, protocol errors, early closes, bytes read/written, active connections, and inflight messages.
- [x] Provide IPC-safe stats/control messages without requiring HTTP.
- [x] Validate JSON/body domains through message schemas with IPC diagnostic metadata.

Annotation: message metadata validators now run before handler dispatch. Missing/invalid metadata emits validation diagnostics as IPC metadata keys (`meteorite.validation.domain`, `meteorite.validation.field`, `meteorite.validation.reason`) and maps to the IPC `validation_error` result code, while HTTP backends keep their existing `400` + `X-Meteorite-Validation-*` contract.

Annotation: IPC observability now uses request/message-level `accepted_total`, `completed_total`, `requests_served`, active/inflight counters, byte counters, malformed/oversized/protocol/early-close counters, and resettable audit counters. Native control messages `meteorite.bench.meta`, `meteorite.bench.stats`, and `meteorite.bench.stats.reset` expose the existing safe JSON metadata/stats path over IPC without requiring an HTTP endpoint.

Annotation: IPC JSON validation accepts `content_type=application/json` metadata as the transport-native equivalent of HTTP `Content-Type`. JSON body validation keeps the HTTP `json` validation domain for HTTP backends and emits `json_body` in IPC diagnostic metadata.

## Acceptance Tests

- [x] `app:message("health.get", ...)` serves over `ipc_unixsocket`.
- [x] Slash-style aliases such as `health/get` return `not_found` under `ipc_unixsocket`.
- [x] Missing/invalid metadata returns `validation_error` with IPC diagnostic metadata.
- [x] JSON body validation returns `validation_error` with `json_body` diagnostic metadata.
- [x] Native control messages expose stats/meta/reset over IPC.
- [x] `ipc_unixsocket_http` fixture builds and serves HTTP/1.1 routes over a Unix domain socket.
- [x] Idle connections do not hold other clients up, on both backends (`fixtures/tests/ipc_idle_client.py`).
- [x] Peer credential policy: an allowed uid is served; another uid gets `403` (`ipc_unixsocket_http`) or `unauthorized_peer` (`ipc_unixsocket`).

Annotation: `fixtures/tests/ipc-backends.sh` now builds and runs `fixtures/apps/ipc-native-service`, sends real `meteorite.ipc.v0` frames over a Unix socket, verifies message dispatch/validation/control-message behavior, and verifies the `ipc_unixsocket_http` fixture serves normal HTTP routes through `curl --unix-socket`.
