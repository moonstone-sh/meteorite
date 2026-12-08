# Streaming responses and Server-Sent Events

Handlers can write a response body as they produce it instead of returning
it whole: large files with bounded memory, generated output, and
Server-Sent Events (SSE) for live updates. Buffered responses
(`ctx:text`, `ctx:json`, returned tables) are unchanged and remain the
default.

## How a stream behaves

- **Headers go out first.** Starting a stream sends the status and headers;
  they cannot change afterwards.
- **Fixed length or chunked.** When the length is known (a file, or
  `length = n`) the response carries `content-length` and the body must be
  exactly that long; otherwise it is `transfer-encoding: chunked`. A
  fixed-length stream that ends short closes the connection, since the
  client was promised more bytes.
- **Backpressure.** A write returns once the socket has accepted the bytes,
  so a slow client slows its producer down; nothing piles up in memory.
- **Disconnects.** Once the client has gone away, writes return
  `false, "closed"` in Lua (`error.ClientDisconnected` in Zig). Stop
  producing when you see it. The connection is then closed. A write that
  is blocked on a client that stopped reading and then hung up fails within
  about half a second (POSIX): a watchdog shuts the socket down, instead of
  waiting for TCP's zero-window probes, which can be minutes apart.
- **The stream ends with the handler.** If the handler returns without
  closing it, Meteorite ends it (terminating chunk, SSE unsubscribed), and
  the handler's return value is ignored.
- **HEAD** requests get the headers only.

## Files

```lua
app:get("/worlds/:id/download", { params = { id = m.slug() } }, function(ctx)
  local ok, reason = ctx:send_file("worlds/" .. ctx.params.id .. ".zip", {
    download_name = ctx.params.id .. ".zip", -- content-disposition: attachment
    headers = { ["cache-control"] = "no-store" },
  })
  if not ok and reason == "not found" then return ctx:text(404, "no such world") end
end)
```

`ctx:send_file(path[, { content_type, download_name, headers }])` streams
the file through a 64 KiB buffer with its size as `content-length`; a 64 MiB
file raises the server's peak memory by well under 1 MiB. The content type
is guessed from the extension when not given. It returns `true`,
`false, "not found"` (nothing was sent; answer as you like) or
`false, "closed"`.

The path is opened as given, relative to the server's working directory.
Which files a route may serve is the handler's decision: never pass request
input through unchecked (`m.slug()` above keeps it to one path segment).

## Generic streams

```lua
app:get("/export", function(ctx)
  local w = ctx:stream(200, "text/csv", { headers = { ["x-export"] = "v1" } })
  for row in rows() do
    if not w:write(row .. "\n") then return end -- client left
  end
  w:close()
end)
```

`ctx:stream(status, content_type[, { headers, length }])` returns a writer
with `write(chunk)` and `close()`, both returning `true` or
`false, "closed"`. With `length`, the body must add up to exactly that.

The older globals `stream_begin(status, content_type)`,
`stream_write(chunk)` and `stream_end()` still work; they raise on a
disconnect.

## Server-Sent Events

```lua
app:get("/packs/:id/events", { params = { id = m.slug() } }, function(ctx)
  local sse = ctx:sse({ keepalive_ms = 15000, retry_ms = 3000 })
  sse:subscribe("pack:" .. ctx.params.id)
  sse:send("connected", { event = "hello", id = ctx:header("last-event-id") or "0" })
  while true do
    local data, topic = sse:next() -- waits; keep-alives go out meanwhile
    if not data then return end    -- topic is then "closed" or "lagging"
    if not sse:send(data, { event = topic }) then return end
  end
end)

-- Anywhere else, HTTP or WebSocket:
ctx:publish("pack:" .. id, json)
```

`ctx:sse([{ keepalive_ms, retry_ms }])` starts a `text/event-stream`
response (`cache-control: no-cache`, `x-accel-buffering: no`) and returns:

| method | |
| --- | --- |
| `send(data[, { event, id, retry }])` | one event; multi-line data becomes several `data:` lines. `true` or `false, "closed"` |
| `comment([text])` | a comment line (ignored by clients) |
| `subscribe(topic)` / `unsubscribe(topic)` | topics are the same hub as WebSockets (`docs/websockets.md`) |
| `next([timeout_ms])` | the next published message: `data, topic, kind`; or `nil, "timeout"`, `nil, "closed"`, `nil, "lagging"` |
| `closed()` | whether the client is gone |

While `next` waits it sends a comment whenever nothing was written for
`keepalive_ms` (default 15 s), which keeps proxies from timing the stream
out, and checks about once a second whether the client has left, so an idle
producer notices a disconnect within a second (on Windows, at the next
keep-alive). Publishers never wait for a slow stream: messages queue per
stream (256 messages or 1 MiB); past that the stream ends with
`nil, "lagging"` and the browser reconnects, sending `Last-Event-ID`.
`ctx:publish` from an SSE handler skips its own stream.

`next(timeout_ms)` without subscriptions is also a plain wait that notices a
disconnect, handy for pacing a producer.

## Zig handlers

The typed route context has the same operations:

```zig
pub fn download(ctx: anytype) !void {
    ctx.sendFile("data/world.zip", .{ .download_name = "world.zip" }) catch |err| switch (err) {
        error.FileNotFound => return ctx.text(404, "not found"),
        else => return err,
    };
}

pub fn events(ctx: anytype) !void {
    const sse = try ctx.sse(.{ .keepalive_ms = 15_000 });
    try sse.subscribe("news");
    while (true) {
        const message = sse.next(null) catch return orelse continue; // error: client gone
        sse.send(message.data, .{ .event = message.topic }) catch return;
    }
}
```

`streamBegin(status, content_type, content_length, headers)`,
`streamWrite(bytes)`, `streamEnd()`, `sendFile(path, options)` and
`sse(options)` (an `Sse` with `send`, `comment`, `subscribe`,
`unsubscribe`, `next`, `closed`).

## Backends

| backend | files and streams | SSE |
| --- | --- | --- |
| `fast_http` (`threaded_probe`, default) | yes | yes; one thread per stream |
| `fast_http` (`pool`) | yes | yes; long-lived streams share the pool's `workers - 1` cap with WebSockets (`503` past it) |
| `fast_http` (`event_loop`) | yes | yes; a stream keeps its worker, under the same `workers - 1` cap (WebSockets do not count: they are parked) |
| `ipc_unixsocket_http` | as `fast_http` (it is `fast_http` on a Unix socket) | as `fast_http` |
| `std_http` | yes | no: it serves one connection at a time (`error.SseNeedsConcurrentBackend`) |
| `ipc_unixsocket` | no (`StreamingUnsupported`) | no |

The read and idle timeouts of the concurrent backends (docs/deployment.md)
bound reading a request, not writing a response: a stream or an SSE response
that runs (or stays quiet) longer than them is not cut.

## Testing

`moon run test-streaming` (`fixtures/tests/streaming.sh`) builds
`fixtures/apps/stream-service` for each strategy and runs
`fixtures/tests/streaming_client.py`: a 64 MiB file through a slow reader
with the server's peak memory measured, HEAD, download names, chunked and
fixed streams with connection reuse, SSE events, keep-alives and
`Last-Event-ID`, publishing from HTTP, and producers (file, chunked, idle SSE,
sending SSE, Lua and Zig) stopping when the client leaves. Set
`METEORITE_TEST_TARGET=x86_64-linux-gnu` where the host linker needs it.
