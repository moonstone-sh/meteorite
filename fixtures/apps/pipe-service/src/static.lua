-- release-static: Zig handlers only, on TCP and the named pipe
-- (tests/windows/local_listener.py).
local m = require("meteorite")

local app = m.app({
  name = "pipe-static-service",
  port = 18447,
  port_env = "PIPE_FIXTURE_PORT",
  unix_socket = { path_env = "PIPE_FIXTURE_PATH" },
})

app:get("/zig", "handlers.health")

return app
