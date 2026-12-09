# The event-loop strategy

`-Dfast-http-strategy=event_loop` serves `fast_http` connections with a
fixed set of threads, however many connections are open. Idle keep-alive
connections and WebSocket sessions wait in the kernel's readiness queue
(epoll on Linux, kqueue on macOS and the BSDs) instead of holding a thread.

```bash
zig build install-server -Dbackend=fast_http \
  -Dfast-http-strategy=event_loop -Dfast-http-workers=8
```

## How it works

- The main thread accepts connections and hands each one to a **loop
  thread** (1 + one per 16 CPUs). A new connection is parked there until the
  client sends something, so connecting and saying nothing costs no thread.
- When a parked connection becomes readable, the loop queues it for the
  **workers** (`-Dfast-http-workers`, default: the CPU count). A worker
  serves requests while bytes are buffered (pipelining included), then parks
  the connection again. Parked keep-alive connections keep only the socket,
  the peer address and a request count; request buffers and the request
  arena belong to the worker.
- **WebSocket sessions** are parked between messages. A worker handles the
  frames that arrived, runs the handler for each event (Lua handlers stay
  synchronous) and parks the session. Heartbeats and timeouts are unchanged
  (one supervisor thread for all sessions). Outgoing WebSockets
  (`ctx:ws_connect`, docs/lifecycle.md) are parked the same way once open;
  timers and tasks run as jobs of the same workers.
- **Publishing** to a topic never waits on a subscriber: messages for an
  event-loop session go into its queue and a worker writes them. A
  subscriber more than 256 messages or 4 MiB behind is disconnected (clients
  reconnect and catch up).
- **SSE streams, `ctx:stream`, `send_file` and multipart uploads** keep their
  worker while they run, as with `pool`: long-lived streams share a cap of
  `workers - 1`, so one worker always stays free for everything else.

Workers never block on a connection that has sent nothing. Once a request
or a WebSocket frame has started to arrive, the worker reads until it is
complete, so a client that sends very slowly holds its worker meanwhile (as
with `pool`), up to the read timeout: a request head must arrive within
`-Dfast-http-read-timeout-ms` (default 10 s) of its first byte. Parked
connections are closed by their loop after `-Dfast-http-idle-timeout-ms`
(default 5 s); WebSocket sessions keep their own idle timeout. Both can be
set by the app (`read_timeout_ms`, `idle_timeout_ms`); see
docs/deployment.md.

## Choosing a strategy

| strategy | threads | idle connections | notes |
| --- | --- | --- | --- |
| `threaded_probe` (default) | one per connection | each holds a thread (~0.4 MiB) | simple; fine for hundreds of connections |
| `pool` | fixed | each holds a worker for its whole life | further connections wait; WebSockets capped at `workers - 1` |
| `event_loop` | fixed | parked: ~0.5 KiB per keep-alive, ~35 KiB per WebSocket | thousands of connections; Linux, macOS, BSDs |

On other systems (Windows) `event_loop` builds and runs as `pool`.

## Measurements

`moon run test-capacity` (`fixtures/tests/capacity.sh`) holds 4000 idle
keep-alive and 4000 idle WebSocket connections with 4 workers and checks
that the server's thread count does not change, that new requests are still
answered at once, that parked connections are served again, that one
publish reaches every WebSocket, and that sessions still echo. With 10,000
of each, the server ran on 9 threads and 353 MiB.

`bench/strategies.sh` compares the three strategies (needs `oha`). One run,
Intel i9-7900X (20 threads), Linux 7.2, release-hybrid (Meteorite 0.7.1), 8 workers for
`pool` and `event_loop`, 10 s per row, client and server on one machine:

| strategy | scenario | req/s | p50 ms | p99 ms | success | threads | RSS MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| threaded_probe | 64 clients, Zig | 93,859 | 0.42 | 4.07 | 100% | 66 | 23 |
| threaded_probe | 64 clients, Lua | 95,857 | 0.07 | 6.36 | 100% | 66 | 34 |
| threaded_probe | 1000 clients, Zig | 76,397 | 9.42 | 28.02 | 100% | 764 | 245 |
| threaded_probe | 64 clients, Zig, 4000 idle held | 107,461 | 0.05 | 6.04 | 100% | 4067 | 1667 |
| pool | 64 clients, Zig | 193,341 | 0.05 | 0.06 | 100% | 10 | 11 |
| pool | 64 clients, Lua | 138,881 | 0.07 | 0.09 | 100% | 10 | 14 |
| pool | 1000 clients, Zig | 147,598 | 0.07 | 0.62 | 67.0% | 10 | 33 |
| pool | 64 clients, Zig, 4000 idle held | — | — | — | 0% | 10 | 33 |
| event_loop | 64 clients, Zig | 548,468 | 0.11 | 0.19 | 100% | 12 | 7 |
| event_loop | 64 clients, Lua | 351,626 | 0.18 | 0.25 | 100% | 12 | 8 |
| event_loop | 1000 clients, Zig | 544,463 | 1.83 | 2.64 | 100% | 12 | 8 |
| event_loop | 64 clients, Zig, 4000 idle held | 545,590 | 0.11 | 0.22 | 100% | 13 | 37 |

Reading it:

- With the same 8 workers, `event_loop` serves about three times what
  `pool` does: a `pool` worker belongs to one connection and waits through
  each client round trip, while event-loop workers take whichever connection
  is ready.
- `pool` only serves as many connections as it has workers; the rest wait,
  so at 1000 clients a third of the requests time out, and while 4000 idle
  connections are held nothing gets through.
- `threaded_probe` holds 4000 idle connections with 4000 threads and
  1.6 GiB; `event_loop` with 13 threads and 38 MiB.
- Inline Lua handlers (per-thread Lua states) reach about 65% of the Zig
  route under `event_loop`: each request still builds a `ctx` table of
  about 45 methods. Under `threaded_probe` and `pool` the transport is the
  limit, and Lua runs close to Zig.
- `pool` and `event_loop` keep one request arena per worker; `threaded_probe`
  maps one per request, which costs it throughput at high request rates.

## Testing

Every acceptance suite that builds `fast_http` servers runs `event_loop`
too: `test-websocket`, `test-streaming`, `test-multipart` (each also on
`threaded_probe` and `pool`) and `test-capacity`. `fixtures/tests/web-standards.sh`
takes the strategy from `METEORITE_TEST_STRATEGY` (default `pool`).
