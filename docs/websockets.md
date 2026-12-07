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
that fails them gets the normal HTTP answer. Route pipelines are not
supported on WebSocket routes yet (build error).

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
received the message. Topics are process-wide and in memory: they do not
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

A connection holds one thread for its lifetime.

- `fast_http`, `threaded_probe` strategy (default): a thread per connection.
  Fine for hundreds of connections.
- `fast_http`, `pool` strategy: sessions run on pool workers; at least one
  worker stays free for HTTP, so WebSocket connections are capped at
  `workers - 1` (further upgrades get `503`). Size `-Dfast-http-workers`
  accordingly.
- `std_http` and the Unix-socket backends serve one connection at a time, so
  WebSocket routes are a build error there.

An event-loop strategy for many idle connections is planned.

## Testing

`moon run test-websocket` (`fixtures/tests/websocket.sh`) builds
`fixtures/apps/websocket-service` for each strategy and runs
`fixtures/tests/websocket_client.py`, a standard-library RFC 6455 client:
echo, fragmentation, close codes, topics, limits, heartbeats, and abrupt
disconnects. Set `METEORITE_TEST_TARGET=x86_64-linux-gnu` where the host
linker needs an explicit target.
