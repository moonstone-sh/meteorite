-- For -Dbackend=ipc_unixsocket_http: the pipe comes from -Dunix-socket-path
-- (tests/windows/local_listener.py).
local m = require("meteorite")

local app = m.app({ name = "pipe-ipc-http-service" })

app:get("/health", function(ctx)
  local peer = ctx:peer()
  return ctx:text(200, "ipc " .. tostring(peer and peer.same_user))
end)

return app
