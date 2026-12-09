# pipe-service

Windows local listener fixture: `fast_http` on TCP and on a named pipe at
once (`unix_socket = { path_env = "PIPE_FIXTURE_PATH" }`), with `ctx:peer()`
reporting the pipe client's SID, pid and `same_user`. `src/pipe_only.lua` is
the `tcp = false` variant, `src/static.lua` a `release-static` one and
`src/shared.lua` a `mode = "0666"` one (other users may connect) and
`src/ipc_http.lua` an app for `-Dbackend=ipc_unixsocket_http`. Run by
`tests/windows/local_listener.py` in the Windows workflow; see
docs/unix-socket.md ("Windows").
