-- mode = "0666": other users may open the pipe; ctx:peer() tells them apart
-- (tests/windows/local_listener.py).
local m = require("meteorite")

local app = m.app({
  name = "pipe-shared-service",
  port = 18448,
  port_env = "PIPE_FIXTURE_PORT",
  unix_socket = { path_env = "PIPE_FIXTURE_PATH", mode = "0666" },
})

app:get("/peer", function(ctx)
  local peer = ctx:peer()
  if not peer then return ctx:text(200, "tcp") end
  return ctx:text(200, "sid=" .. tostring(peer.sid) .. " same_user=" .. tostring(peer.same_user))
end)

return app
