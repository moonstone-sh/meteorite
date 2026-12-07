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
  (one supervisor thread for all sessions).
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
with `pool`).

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
Intel i9-7900X (20 threads), Linux 7.2, release-hybrid, 8 workers for
`pool` and `event_loop`, 10 s per row, client and server on one machine:

| strategy | scenario | req/s | p50 ms | p99 ms | success | threads | RSS MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| threaded_probe | 64 clients, Zig | 96,518 | 0.07 | 4.97 | 100% | 66 | 23 |
| threaded_probe | 64 clients, Lua | 19,828 | 2.80 | 9.60 | 100% | 66 | 42 |
| threaded_probe | 1000 clients, Zig | 74,393 | 9.67 | 29.04 | 100% | 762 | 252 |
| threaded_probe | 64 clients, Zig, 4000 idle held | 106,052 | 0.05 | 6.31 | 100% | 4067 | 1664 |
| pool | 64 clients, Zig | 183,623 | 0.06 | 0.07 | 100% | 10 | 9 |
| pool | 64 clients, Lua | 19,770 | 0.39 | 0.62 | 100% | 10 | 15 |
| pool | 1000 clients, Zig | 131,825 | 0.08 | 0.58 | 62.8% | 10 | 34 |
| pool | 64 clients, Zig, 4000 idle held | — | — | — | 0% | 10 | 34 |
| event_loop | 64 clients, Zig | 556,622 | 0.11 | 0.20 | 100% | 12 | 7 |
| event_loop | 64 clients, Lua | 20,299 | 3.15 | 3.43 | 100% | 12 | 9 |
| event_loop | 1000 clients, Zig | 546,424 | 1.81 | 2.68 | 100% | 12 | 9 |
| event_loop | 64 clients, Zig, 4000 idle held | 548,235 | 0.11 | 0.19 | 100% | 13 | 38 |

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
- The Lua rows are bound by the fixture's Lua execution (about 20,000 req/s
  whatever the strategy; see `docs/benchmarks.md` for the Lua-state
  settings used in tuned Lua benchmarks), not by the strategy.
- `pool` and `event_loop` keep one request arena per worker; `threaded_probe`
  maps one per request, which costs it throughput at high request rates.

## Testing

Every acceptance suite that builds `fast_http` servers runs `event_loop`
too: `test-websocket`, `test-streaming`, `test-multipart` (each also on
`threaded_probe` and `pool`) and `test-capacity`. `fixtures/tests/web-standards.sh`
takes the strategy from `METEORITE_TEST_STRATEGY` (default `pool`).
