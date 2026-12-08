-- tcp = false: only the named pipe (tests/windows/local_listener.py).
local m = require("meteorite")

local app = m.app({
  name = "pipe-only-service",
  port = 18446,
  tcp = false,
  unix_socket = { path_env = "PIPE_FIXTURE_PATH" },
})

app:get("/health", function(ctx)
  return ctx:text(200, "only pipe")
end)

return app
