# WebSockets

Meteorite serves RFC 6455 WebSockets from the same route graph as HTTP. A
WebSocket route is a `GET` route whose handler runs once per connection
event; topics let any handler, HTTP or WebSocket, publish to connected
clients.

## Routes

```lua
app:ws("/echo", function(ctx)
  local ws = ctx.ws
  if ws.event == "open" then
    ws:send("welcome")
  elseif ws.event == "message" then
    ws:send(ws.data, ws.kind) -- echo, keeping text or binary
  elseif ws.event == "close" then
    -- ws.code, ws.reason; the connection is already closing
  end
end)

-- Route options work as for app:get, plus `websocket` limits.
app:ws("/rooms/:room", {
  params = { room = m.slug() },
  websocket = { max_message_bytes = 64 * 1024, max_connections = 256 },
}, function(ctx) ... end)
```

`app:websocket` is an alias. The route is declared as `GET`, so path
patterns, scope plugins and route auth run before the upgrade; a request
that fails them gets the normal HTTP answer. Handlers can be Lua or Zig
(below), and routes can declare a pipeline.

The handler is called for three events:

| `ctx.ws.event` | fields | notes |
| --- | --- | --- |
| `"open"` | `id` | after the 101 response |
| `"message"` | `data`, `kind` (`"text"`/`"binary"`), `id` | one call per complete message (fragments are joined) |
| `"close"` | `code`, `reason`, `id` | the peer closed, the server closed, or the connection dropped (`1006`) |

Each event gets a fresh `ctx` (and, with the default Lua runtime, a fresh
Lua state), so Lua locals do not survive between events. Keep
per-connection state with `ws:get`/`ws:set`.

If a `message` handler returns a response (`return ctx:text(200, "...")`),
its body is sent back as a text message, or binary when the content type is
`application/octet-stream`. A handler error closes the connection with
`1011`.

## Zig handlers

Name a Zig handler as for any route; its typed context gains `ws()`:

```lua
app:ws("/zig", "handlers.room")
```

```zig
pub fn room(ctx: anytype) !void {
    const ws = ctx.ws();
    const event = ws.event(); // .kind (.open/.message/.close), .data, .message_kind, .close_code, .close_reason
    switch (event.kind) {
        .open => try ws.subscribe("room"),
        .message => _ = try ctx.publish("room", event.message_kind, event.data),
        .close => {},
    }
}
```

`WebSocket` offers `event`, `id`, `send(kind, data)`, `sendText(data)`,
`close(code, reason)`, `subscribe`, `unsubscribe`, `get` and `set`, the same
operations as the Lua API. `ctx.publish(topic, kind, data)` exists on every
route's typed context. Returning a staged response (`ctx.text(...)`) from a
message event sends its body as the reply.

## Pipelines

The canonical table form takes a pipeline, like `app:get`:

```lua
app:ws({
  route = "/guarded",
  websocket = { max_message_bytes = 4096 },
  pipeline = function(ctx)
    ctx:hook("pre_handler", { id = "guard", strat = "zig", symbol = "ws_guard_hook" })
    ctx:handle({ id = "handle", strat = "zig", symbol = "ws_guarded_handle" })
    ctx:hook("post_handler", { id = "after", strat = "zig", symbol = "ws_after_hook" })
  end,
})
```

The pipeline runs once per event (open, each message, close), stages in
declaration order, all with the event in context. Zig transform and hook
stages receive the raw context: `ctx.ws_event` (kind, data, message_kind,
close_code, close_reason) and `wsSend`, `wsClose`, `wsSubscribe`,
`wsUnsubscribe`, `wsGet`, `wsSet`, `wsId`, `publish`. A stage that closes the
connection ends the pipeline for that event, so a pre-handler hook can
reject a message before the handler sees it. A failing stage is logged with
its id and closes the connection with `1011`. Gating the upgrade itself is
the job of scope plugins and route auth, which run before it.

## `ctx.ws`

| method | |
| --- | --- |
| `ws:send(data[, "text"\|"binary"])` | send a message (text by default; text must be UTF-8) |
| `ws:close([code[, reason]])` | start the close handshake (default `1000`; codes 1000–1003, 1007–1011, 3000–4999) |
| `ws:subscribe(topic)` / `ws:unsubscribe(topic)` | join or leave a topic; a closed connection leaves all of them |
| `ws:get(key)` → string or nil | per-connection state |
| `ws:set(key, value)` | strings only (encode structured data yourself); 64 entries, 64 KiB per connection |

## Topics: `ctx:publish`

```lua
-- from a WebSocket handler: everyone in the room except the sender
ctx:publish("room:" .. ctx.params.room, ctx.ws.data)

-- from any HTTP handler
app:post("/rooms/:room/announce", function(ctx)
  local delivered = ctx:publish("room:" .. ctx.params.room, ctx:body())
  return ctx:text(200, tostring(delivered))
end)
```

`ctx:publish(topic, data[, "text"|"binary"])` returns how many connections
received the message. Server-Sent Events streams subscribe to the same
topics (`docs/streaming.md`). Topics are process-wide and in memory: they do not
cross processes or machines. Delivery happens outside the hub lock; a
connection whose send blocks longer than `send_timeout_ms` is closed.

## Limits and heartbeats

The `websocket` route option (all optional, positive integers):

| option | default | |
| --- | --- | --- |
| `max_message_bytes` | 1048576 | larger messages close with `1009` |
| `max_frame_bytes` | `max_message_bytes` | larger frames close with `1009` |
| `ping_interval_ms` | 25000 | the server pings this often |
| `idle_timeout_ms` | 60000 | no frame from the peer for this long closes the connection; must be above `ping_interval_ms` |
| `send_timeout_ms` | 10000 | a blocked send for this long closes the connection |
| `max_connections` | 1024 | per route; further upgrades get `503` |

Unknown options are build errors. Protocol errors close with the RFC codes:
`1002` (unmasked or malformed frames), `1007` (invalid UTF-8), `1009` (too
big). Requests that are not valid upgrades get `400`, or `426` with
`Sec-WebSocket-Version: 13` for an unsupported version.

## Backends and concurrency

- `fast_http`, `event_loop` strategy: sessions are parked between messages
  and hold no thread; thousands of connections on a fixed set of threads,
  limited by `max_connections`. Published messages are queued per session and
  written by a worker; a subscriber 256 messages or 4 MiB behind is
  disconnected. See `docs/event-loop.md`.
- `fast_http`, `threaded_probe` strategy (default): a thread per connection.
  Fine for hundreds of connections.
- `fast_http`, `pool` strategy: sessions run on pool workers; at least one
  worker stays free for HTTP, so WebSocket connections are capped at
  `workers - 1` (further upgrades get `503`). Size `-Dfast-http-workers`
  accordingly.
- `ipc_unixsocket_http` is `fast_http` on a Unix socket: as above, under its
  `-Dfast-http-strategy`.
- `std_http` serves one connection at a time and `ipc_unixsocket` speaks
  `meteorite.ipc.v0`, so WebSocket routes are a build error there.

The server's read and idle timeouts (`-Dfast-http-read-timeout-ms`,
`-Dfast-http-idle-timeout-ms`, docs/deployment.md) apply to the upgrade
request only; once upgraded, a session is governed by `idle_timeout_ms` and
`ping_interval_ms` above.

## Client connections

An app can open WebSockets itself: `app:ws_client(name, opts, handler)`
declares the handler and limits, `ctx:ws_connect(name, "ws://host:port/path")`
opens one from any handler, hook or timer. Its events have the shape above
(`open`, `message`, `close`), plus `error` (with `ws.error`) when the
connection could not be made, always followed by `close` with `1006`. Limits
are the route options of this page, with `max_connections` per client
declaration and a `connect_timeout_ms`. `ctx:ws_send(id, data[, kind])` and
`ctx:ws_close(id[, code, reason])` reach any WebSocket by id, server sessions
included. Only `ws://`. See docs/lifecycle.md.

## Testing

`moon run test-websocket` (`fixtures/tests/websocket.sh`) builds
`fixtures/apps/websocket-service` for each strategy and runs
`fixtures/tests/websocket_client.py`, a standard-library RFC 6455 client:
echo, fragmentation, close codes, topics, limits, heartbeats, and abrupt
disconnects. Set `METEORITE_TEST_TARGET=x86_64-linux-gnu` where the host
linker needs an explicit target.
