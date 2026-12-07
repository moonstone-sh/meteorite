-- Unix-socket listener fixture (fixtures/tests/unix-socket.sh): the same
-- routes on TCP and on a Unix-domain socket.
local m = require("meteorite")

local app = m.app({
  name = "unix-service",
  port = 18435,
  port_env = "UNIX_FIXTURE_PORT",
  unix_socket = { path = "/tmp/meteorite-unix-fixture.sock", path_env = "UNIX_FIXTURE_SOCKET", mode = "0600" },
})

app:get("/health", function(ctx)
  return ctx:text(200, "ok")
end)

app:get("/zig", "handlers.health")

-- Who is on the other end: the socket peer's uid/pid, or "tcp".
app:get("/peer", function(ctx)
  local peer = ctx:peer()
  if not peer then return ctx:text(200, "tcp") end
  return ctx:text(200, "uid=" .. tostring(peer.uid) .. " pid=" .. tostring(peer.pid))
end)

-- Local clients only: refused over TCP.
app:post("/local", function(ctx)
  if not ctx:peer() then return ctx:text(403, "local clients only") end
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
