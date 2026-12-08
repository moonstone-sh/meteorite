# fast_http on a Unix socket

A `fast_http` server can listen on a Unix-domain socket as well as on TCP, or
instead of it. Both listeners serve the same routes, WebSockets, SSE, streams
and uploads, under every connection strategy (`threaded_probe`, `pool`,
`event_loop`).

On Windows the same options give a named pipe with the client's user SID
(see "Windows: a named pipe" below).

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

Linux, macOS and the BSDs listen on a Unix-domain socket. Windows listens on
a named pipe with the same options (next section).

## Windows: a named pipe

On Windows the local listener is a named pipe. The app declares it the same
way, and the path (usually from `path_env`) is a pipe path:

```lua
local app = m.app({
  name = "node",
  port = 7777,
  unix_socket = { path_env = "NODE_SOCKET" }, -- NODE_SOCKET=\\.\pipe\node-<user>
  -- tcp = false,
})
```

- The path is `\\.\pipe\<name>` (case-insensitive prefix, a name without
  `\`, at most 256 characters). A `path` declared in Lua may be either form;
  each server checks the one it gets for its OS, so a Windows server given a
  Unix path exits at start-up with `NotAPipePath`, and a Unix server given a
  pipe path with `RelativeSocketPath`.
- The same routes, WebSockets, SSE, streams and uploads are served on TCP and
  the pipe, under every strategy that exists on Windows (`threaded_probe`,
  `pool`; `event_loop` runs as `pool` there, docs/event-loop.md).
  `ipc_unixsocket_http` works too, on the pipe from `-Dunix-socket-path`.
  `ipc_unixsocket` (native frames) stays Unix-only.
- **Access.** The pipe has a protected DACL that grants only the server's
  user: other users cannot open it (`ERROR_ACCESS_DENIED`), as `0600` keeps
  them off a Unix socket. `mode` maps as follows: any "other" bit (`0606`,
  `0666`, ...) also grants Authenticated Users read/write (not the right to
  create pipe instances); the group bits have no Windows equivalent and are
  ignored, so `0600` and `0660` are both owner-only. Remote clients
  (SMB) are always refused (`PIPE_REJECT_REMOTE_CLIENTS`).
- **One server per pipe.** The first pipe instance is created with
  `FILE_FLAG_FIRST_PIPE_INSTANCE`: a second server on the same path, or
  anything that created that pipe first, makes the server exit with
  `AddressInUse`. Pipes vanish with their process, so there is nothing stale
  to replace (`-Dunix-socket-unlink-stale` does not apply).
- The start-up log prints `Listening: npipe://\\.\pipe\<name>`.

### Who is connecting (Windows)

`ctx:peer()` is `nil` over TCP and, over the pipe, a table with:

| Field | Value |
|-------|-------|
| `sid` | The client's user SID as a string (`"S-1-5-21-...-1001"`), read from the client's token (`ImpersonateNamedPipeClient`). |
| `same_user` | `true` when that SID is the server's own user. |
| `pid` | The client's process id (`GetNamedPipeClientProcessId`), when Windows reports it. |

`uid` and `gid` are absent (nil). On Unix the table is unchanged (`uid`,
`gid`, `pid`; no `sid` or `same_user`). A guard that works on both:

```lua
local function same_user(ctx)
  local peer = ctx:peer()
  if not peer then return false end            -- TCP
  if peer.same_user ~= nil then return peer.same_user end  -- Windows pipe
  return peer.uid == my_uid                    -- Unix socket
end
```

The SID comes from the client's token, so a client thread impersonating
another user is identified as that user. A client that opens the pipe with an
anonymous impersonation level (`SECURITY_SQOS_PRESENT | SECURITY_ANONYMOUS`)
cannot be identified and is disconnected before any request is read.

`-Drequire-peer-credentials` applies to pipe connections: every pipe client
has a peer, so it admits them all unless `-Dpeer-allow-uid` /
`-Dpeer-allow-gid` are set, which no pipe client matches (they have no uid or
gid): a refused client gets `403 unauthorized peer`. Use `same_user` or `sid`
in handlers for Windows policies.

### How it works

The HTTP server reads and writes sockets (requests, WebSocket sessions, SSE,
streams, the accept loop's poll), so each pipe client is relayed to a socket
(`zig/backends/windows_pipe.zig`):

1. A thread waits for pipe clients (`ConnectNamedPipe`), keeping one free
   instance ready.
2. For each client a thread reads its first bytes (Windows identifies a pipe
   client only after a read), takes its token's user SID and its pid, and
   connects to a loopback port the server listens on beside TCP (the
   "relay", polled by the accept loop like the Unix socket listener).
3. It writes a preamble on that connection: a random secret created at
   start-up (never leaves the process) and the client's identity, then the
   client's bytes. From then on two threads copy bytes in each direction.
4. The server reads the preamble before the first request. A connection to
   the relay port without the secret (any other local process) is closed
   unanswered and counted in `unauthorized_peers`; it never reaches a route.

Each pipe connection costs two threads and one copy of every byte. That suits
the local API of a desktop app or CLI, not a high-volume front end.

Named pipes rather than Windows' AF_UNIX: AF_UNIX (Windows 10 1803+) has no
`SO_PEERCRED`, and Zig 0.16 drives sockets through AFD directly, where
Winsock's peer-pid ioctl is not available; a pipe gives the client's token
(the user, not only a pid that could be reused), a DACL set at creation and
first-instance exclusivity.

Like the rest of `fast_http` on Windows, read and idle timeouts do not apply
(docs/WINDOWS.md): a pipe client that sends nothing holds its relay threads
and, under `pool`, a worker. The relay port is a loopback TCP port, so any
local process can connect to it: without the secret it never reaches a route,
but, as on the TCP port, a connection that sends less than a preamble (42
bytes) and stays open holds a worker under `pool` (a thread under
`threaded_probe`) until it closes.

## Testing

`moon run test-unix-socket` (`fixtures/tests/unix-socket.sh`) builds
`fixtures/apps/unix-service` for each strategy and runs
`fixtures/tests/unix_socket_client.py`: the same routes over TCP and the
socket, keep-alive, peer credentials, a local-only route, WebSocket echo,
SSE, a 4 MiB stream and concurrent clients over the socket. It then checks the
socket's lifecycle (a second instance refused, a stale socket replaced, a
regular file refused and left alone, removal on shutdown) and a `tcp = false`
build.

On Windows, `tests/windows/local_listener.py` (the Windows workflow) builds
`fixtures/apps/pipe-service` under every strategy and checks the same routes
over TCP and the pipe, keep-alive, `ctx:peer()` (SID, pid, `same_user`), a
same-user route, WebSocket echo, SSE, a 4 MiB stream and concurrent clients;
then the pipe's DACL, a second server refused, the relay port refusing
connections without the secret, the peer policy, `tcp = false`,
`release-static`, and with a temporary local account: refused by default,
identified as another user (`same_user = false`) under `mode = "0666"`.

