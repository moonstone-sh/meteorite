# Lifecycle: start-up and shutdown hooks, timers, tasks, WebSocket clients

Code that runs outside a request: once when the server listens, on
shutdown, on a timer, or for the events of a WebSocket the app opened itself.
Since 0.11.0. Lua only (hybrid builds); a `release-static` build that declares
any of it fails with a diagnostic naming the declaration.

```lua
local app = m.app({ name = "node" })

app:on_start(function(ctx)
  ctx:log("info", "listening")
  ctx:after(0, "dial", "peer-a")           -- start work at once
end)

app:on_stop(function(ctx)
  ctx:publish("peers", "bye")
end)

app:every(10000, function(ctx)             -- first run 10 s after start-up
  ctx:publish("peers", "heartbeat")
end, { name = "heartbeat" })

app:after(500, function(ctx) end)          -- once, 500 ms after start-up

app:task("dial", function(ctx)             -- run by ctx:after / ctx:every
  local id, err = ctx:ws_connect("peer", "ws://10.0.0.2:7700/v1/peer", {
    headers = { ["x-node"] = "a" },
    state = { peer = ctx.task.data },      -- ws:get("peer") in the client's events
  })
end)

app:ws_client("peer", {
  websocket = { max_message_bytes = 64 * 1024, ping_interval_ms = 10000, idle_timeout_ms = 30000 },
  connect_timeout_ms = 5000,
}, function(ctx)
  local ws = ctx.ws
  if ws.event == "open" then ws:send("hello")
  elseif ws.event == "message" then -- ws.data, ws.kind
  elseif ws.event == "error" then  -- ws.error: why the connect failed
  elseif ws.event == "close" then  -- ws.code, ws.reason; retry with ctx:after
    ctx:after(2000, "dial", ws:get("peer"))
  end
end)
```

## Declarations

| | runs |
| --- | --- |
| `app:on_start(fn)` | once, after the listeners are bound and before the first connection is accepted; hooks run in declaration order on the main thread, then declared timers start |
| `app:on_stop(fn)` | once, on graceful shutdown (SIGINT/SIGTERM), in declaration order, after timers stop and before WebSocket clients are closed |
| `app:every(ms, fn[, opts])` | every `ms` from start-up; `opts.delay_ms` sets the first run (default `ms`; `0`: at once) |
| `app:after(ms, fn[, opts])` | once, `ms` after start-up |
| `app:task(name, fn)` | when `ctx:after(ms, name[, data])` or `ctx:every(ms, name[, data])` says |
| `app:ws_client(name, [opts,] fn)` | for each event of connections opened with `ctx:ws_connect(name, url)` |

Timer options: `name` (shown in `ctx.task.name` and in error logs), `data`
(a string, `ctx.task.data`). Names of tasks and clients are identifier-like
(`[A-Za-z_][A-Za-z0-9_.:-]*`, at most 64 characters) and unique per kind.
Handlers are inline functions (lifted like route handlers: no upvalues) or
`m.lua("module")`. Every option is checked at build time.

## `ctx` outside a request

Hooks, timers, tasks and client events get a `ctx` with the methods of a
route context that make sense without a request: `ctx:log` (with a fresh
`request_id` per call), `ctx:get` / `ctx:set` (local to this call),
`ctx:publish`, the helpers below, and `ctx.task`:

| field | |
| --- | --- |
| `ctx.task.kind` | `"start"`, `"stop"`, `"timer"`, `"task"` or `"ws_client"` |
| `ctx.task.name` | the timer, task or client name (`""` for unnamed hooks and timers) |
| `ctx.task.id` | the timer id (for `ctx:cancel`), or the connection id for client events |
| `ctx.task.data` | the timer's `data` |

Request accessors (`ctx:param`, `ctx:header`, `ctx:body`, ...) return
nothing; streaming, SSE, redirects and cookies raise. A returned string or
`ctx:text`/`ctx:json`/`ctx:bytes` is ignored, except in a client's message
event, where it is sent back as the reply, as in an `app:ws` route.

These methods work in every context, routes and WebSocket events included:

| method | |
| --- | --- |
| `ctx:after(ms, task[, data])` | runs the task once after `ms`; returns a timer id |
| `ctx:every(ms, task[, data])` | runs the task every `ms` (first after `ms`); returns a timer id |
| `ctx:cancel(id)` | `true` when the timer was pending or running (it will not run again) |
| `ctx:ws_connect(client, url[, {headers, state}])` | opens a WebSocket, returns its id at once; `nil, "too many connections"` beyond the client's `max_connections`, `nil, "shutting down"` during shutdown |
| `ctx:ws_send(id, data[, "text"\|"binary"])` | sends to any WebSocket by id, server sessions included; `false, "closed"` when it is not open |
| `ctx:ws_close(id[, code[, reason]])` | starts closing it; `false` when it is not open |

An unknown task or client name, a malformed URL, `wss://`, reserved or
malformed headers, and a message over `max_message_bytes` raise Lua errors.

## Where it runs

| strategy | start/stop hooks | timers and tasks | client events |
| --- | --- | --- | --- |
| `event_loop` | main thread | the event loop's workers | the event loop's workers; open connections are parked between messages like server sessions |
| `pool`, `threaded_probe`, `std_http` | main thread | a task pool of 2 threads (never a connection's worker) | a thread per connection |

Each call gets a Lua state as route handlers do (per call for the default
profile, the worker's state for `optimized`, the shared one for
`single_owner`). Nothing is shared between calls but what the app puts in
topics, files or its own services: use `ctx:publish`, WebSocket ids and timer
`data` to pass things on.

A timer runs at most once at a time: if a run takes longer than the interval,
missed runs are skipped and the cadence kept (no burst). Timers start after
all start hooks have run, so a hook that takes long delays them.

## Errors

An error in a hook, timer, task or client handler is logged and nothing else
stops: the next hook runs, a repeating timer keeps its schedule, the server
keeps serving.

```
lifecycle error kind=timer name=heartbeat id=3 error=LuaRuntimeError: main.lua:12: boom
```

A failing client handler closes that connection with `1011`, as a failing
`app:ws` handler does.

## WebSocket clients

`ctx:ws_connect` reserves an id, starts connecting on its own thread and
returns. The client then sees the events of a server route, with the same
`ctx.ws` (`event`, `data`, `kind`, `code`, `reason`, `id`, `send`, `close`,
`subscribe`, `unsubscribe`, `get`, `set`) and one more event:

- `open` once the handshake succeeded;
- `message` for each text or binary message;
- `error` when the connection could not be made, with `ws.error` (`"connection
  refused"`, `"cannot resolve host"`, `"connect timed out"`, `"handshake refused
  (4xx)"`, `"bad sec-websocket-accept"`, ...), always followed by `close` with
  code `1006`, as in browsers;
- `close` once, with the code the peer sent (or `1006` for a connection that
  dropped, `1005` for a close without a code).

Limits are those of server routes (`websocket = {...}`, same options and
defaults, docs/websockets.md): `max_message_bytes`, `max_frame_bytes`
(`1009`), `ping_interval_ms` (the client pings), `idle_timeout_ms`,
`send_timeout_ms`, and `max_connections` per client declaration (open plus
connecting). `connect_timeout_ms` (default `10000`) bounds the TCP connect and
the handshake together.

The client sends masked frames, refuses masked frames from the server
(`1002`), validates `Sec-WebSocket-Accept`, and refuses a response that picks
an extension or subprotocol. `headers` adds handshake headers (`Host`,
`Upgrade`, `Connection`, `Content-Length`, `Transfer-Encoding` and
`Sec-WebSocket-*` are reserved); `state` seeds the connection's `ws:get`
values. Only `ws://`: there is no TLS client.

Client connections are in the topic hub: `ws:subscribe(topic)` delivers
`ctx:publish` to them, and `ctx:ws_send(id, ...)` reaches them from any
handler.

## Shutdown

On SIGINT/SIGTERM, after the server stops accepting: timers stop (no new
runs; running ones get up to 2 s to finish), the stop hooks run, client
connections are closed with `1001` (up to 2 s for their close events), then
the server waits for requests in flight as before. A second signal exits at
once.

## Testing

`moon run test-lifecycle` (`fixtures/tests/lifecycle.sh`) builds
`fixtures/apps/lifecycle-service` for `threaded_probe`, `pool`, `event_loop`
(also with the `optimized` and `single_owner` Lua profiles) and with the Unix
listener next to TCP, and runs `fixtures/tests/lifecycle_client.py`: hook
order and failures, timer cadence and cancellation, timers that raise, and a
client against the server's own routes and a scripted peer (text, binary,
replies, ping/pong, close handshakes both ways, `1009`, `1002`, `1006`,
refused and stalled handshakes, `max_connections`, shutdown). Unit tests:
`zig/server/scheduler.zig`, `zig/server/ws_client.zig`, `tests/lifecycle.lua`.
