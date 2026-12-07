# fast_http on a Unix socket

A `fast_http` server can listen on a Unix-domain socket as well as on TCP, or
instead of it. Both listeners serve the same routes, WebSockets, SSE, streams
and uploads, under every connection strategy (`threaded_probe`, `pool`,
`event_loop`).

The typical use is a local daemon: its own desktop app and CLI connect over
the socket, which the file system protects, while TCP stays for the network
(or is off).

```lua
local app = m.app({
  name = "node",
  port = 7777,
  unix_socket = {
    path = "/run/user/1000/node/node.sock", -- default path (absolute)
    path_env = "NODE_SOCKET",               -- overrides path at start-up
    mode = "0600",                          -- default: owner only
  },
  -- tcp = false,                           -- listen only on the socket
})
```

- `path` or `path_env` (or both) is required. The path is absolute and at most
  107 bytes (`sockaddr_un`). Per-user paths usually come from the environment
  (`$XDG_RUNTIME_DIR/...`), so `path_env` is the common choice.
- `mode` is octal permission bits, default `"0600"`.
- `tcp = false` drops the TCP listener; it needs a `unix_socket`.
- These options need the `fast_http` backend; other backends refuse them at
  build time. `ipc_unixsocket` and `ipc_unixsocket_http` keep their own
  socket options (`--unix-socket-path`, docs/ipc-unix-socket.md).
  `ipc_unixsocket_http` is this same server with `tcp = false`, its socket
  taken from those options (default mode `0660`).
- `-Drequire-peer-credentials` (and `-Dpeer-allow-uid` / `-Dpeer-allow-gid`)
  apply to connections over the socket: a refused peer gets `403` and the
  connection closes. TCP connections are not subject to them.

The server prints one `Listening:` line per listener:

```text
Listening: http://127.0.0.1:7777
Listening: unix:///run/user/1000/node/node.sock
```

## Who is connecting

`ctx:peer()` returns the peer's credentials for connections over the socket
and `nil` over TCP:

```lua
app:post("/v1/run", function(ctx)
  local peer = ctx:peer()
  if not peer then return ctx:text(403, "local clients only") end
  -- peer.uid, peer.gid, and peer.pid on Linux
  ...
end)
```

A route meant only for local clients must check this: with TCP on, every
route is also reachable over TCP. Linux reports `uid`, `gid` and `pid`
(`SO_PEERCRED`), macOS `uid` and `gid` (`getpeereid`). On other systems
`ctx:peer()` is `nil` on both listeners, so such a check fails closed.

## The socket file

- Created with at most `mode`'s permissions from the start (the umask is
  narrowed around `bind`), then set to exactly `mode`. Put it in a directory
  only its user can enter as well (`$XDG_RUNTIME_DIR` is `0700`).
- At start-up, a socket left behind by a crashed run is replaced. A socket
  that another process still accepts connections on is not: the server exits
  with `AddressInUse`, so a second instance cannot take over a running one.
  Anything that is not a socket (a regular file, a directory) is never
  deleted: the server exits with `StalePathIsNotSocket`.
- Removed on shutdown.

## Platforms

Linux, macOS and the BSDs. On Windows `fast_http` listens on TCP only; a
`unix_socket` makes the server exit at start-up with `UnixSocketUnsupported`.
Local clients there use loopback TCP with their own authentication.

## Testing

`moon run test-unix-socket` (`fixtures/tests/unix-socket.sh`) builds
`fixtures/apps/unix-service` for each strategy and runs
`fixtures/tests/unix_socket_client.py`: the same routes over TCP and the
socket, keep-alive, peer credentials, a local-only route, WebSocket echo,
SSE, a 4 MiB stream and concurrent clients over the socket. It then checks the
socket's lifecycle (a second instance refused, a stale socket replaced, a
regular file refused and left alone, removal on shutdown) and a `tcp = false`
build.
