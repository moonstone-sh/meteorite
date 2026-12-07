-- Held-connections fixture for the event-loop strategy (fixtures/tests/capacity.sh).
local m = require("meteorite")

local app = m.app({ name = "capacity-service", port = 18434, port_env = "CAPACITY_FIXTURE_PORT" })

app:get("/health", function(ctx)
  return ctx:text(200, "ok")
end)

-- The same answer from a Zig handler (bench/strategies.sh measures both).
app:get("/zig", "handlers.health")

-- Idle WebSockets: each joins "all" and echoes what it gets.
app:ws("/idle", {
  websocket = { max_connections = 100000, idle_timeout_ms = 600000, ping_interval_ms = 0 },
}, function(ctx)
  if ctx.ws.event == "open" then
    ctx.ws:subscribe("all")
  elseif ctx.ws.event == "message" then
    ctx.ws:send(ctx.ws.data)
  end
end)

-- Fans a message out to every idle WebSocket; answers how many got it.
app:post("/publish", function(ctx)
  return ctx:text(200, tostring(ctx:publish("all", ctx:body())))
end)

return app
