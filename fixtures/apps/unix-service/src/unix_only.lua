-- tcp = false: only the Unix socket (fixtures/tests/unix-socket.sh).
local m = require("meteorite")

local app = m.app({
  name = "unix-only-service",
  port = 18436,
  tcp = false,
  unix_socket = { path_env = "UNIX_FIXTURE_SOCKET" },
})

app:get("/health", function(ctx)
  return ctx:text(200, "only unix")
end)

return app
