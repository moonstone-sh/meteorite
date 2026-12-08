-- Read and idle timeout fixture (fixtures/tests/read-timeout.sh). The app
-- sets both timeouts; the test builds with much longer -D defaults, so the
-- limits it observes are the app's.
local m = require("meteorite")

local app = m.app({
  name = "timeout-service",
  port = 18438,
  port_env = "TIMEOUT_FIXTURE_PORT",
  read_timeout_ms = 1000,
  idle_timeout_ms = 2000,
})

app:get("/health", function(ctx)
  return ctx:text(200, "ok")
end)

app:post("/echo", function(ctx)
  return ctx:text(200, ctx:body())
end)

-- An event stream that stays silent longer than both timeouts between its
-- two events: the server is writing (or waiting to), not reading.
app:get("/quiet", function(ctx)
  local sse = ctx:sse({ keepalive_ms = 60000 })
  sse:send("first")
  sse:next(3000)
  sse:send("second")
end)

app:ws("/echo-ws", function(ctx)
  if ctx.ws.event == "message" then ctx.ws:send(ctx.ws.data) end
end)

return app
