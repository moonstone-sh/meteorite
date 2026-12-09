-- Windows local listener fixture (tests/windows/local_listener.py): the same
-- routes on TCP and on a named pipe (docs/unix-socket.md, "Windows").
local m = require("meteorite")

local app = m.app({
  name = "pipe-service",
  port = 18445,
  port_env = "PIPE_FIXTURE_PORT",
  unix_socket = { path_env = "PIPE_FIXTURE_PATH" },
})

app:get("/health", function(ctx)
  return ctx:text(200, "ok")
end)

app:get("/zig", "handlers.health")

-- Who is on the other end: the pipe client's SID, pid and whether it runs as
-- the server's user, or "tcp".
app:get("/peer", function(ctx)
  local peer = ctx:peer()
  if not peer then return ctx:text(200, "tcp") end
  return ctx:text(200, "sid=" .. tostring(peer.sid) .. " pid=" .. tostring(peer.pid)
    .. " same_user=" .. tostring(peer.same_user) .. " uid=" .. tostring(peer.uid))
end)

-- Local clients of this user only, the way a local daemon guards its API.
app:post("/local", function(ctx)
  local peer = ctx:peer()
  if not (peer and peer.same_user) then return ctx:text(403, "local clients only") end
  return ctx:text(200, "local " .. ctx:body())
end)

app:ws("/echo", {
  websocket = { max_connections = 100, idle_timeout_ms = 30000 },
}, function(ctx)
  if ctx.ws.event == "message" then ctx.ws:send(ctx.ws.data) end
end)

app:get("/events", function(ctx)
  local sse = ctx:sse({ keepalive_ms = 1000 })
  for i = 1, 3 do
    if not sse:send("tick " .. i, { event = "tick", id = tostring(i) }) then return end
  end
end)

app:get("/chunks", function(ctx)
  local w = ctx:stream(200, "application/octet-stream")
  for _ = 1, 64 do
    if not w:write(string.rep("x", 65536)) then return end
  end
  w:close()
end)

return app
