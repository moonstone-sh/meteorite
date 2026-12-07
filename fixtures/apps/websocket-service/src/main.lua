-- WebSocket acceptance fixture (fixtures/tests/websocket.sh).
local m = require("meteorite")

local app = m.app({ name = "websocket-service", port = 18431, port_env = "WS_FIXTURE_PORT" })

app:get("/health", function(ctx)
  return ctx:text(200, "ok")
end)

-- Echo; "count" shows per-connection state; returning a body replies too.
app:ws("/echo", { websocket = { max_message_bytes = 128 * 1024 } }, function(ctx)
  local ws = ctx.ws
  if ws.event == "open" then
    ws:send("welcome " .. tostring(ws.id))
  elseif ws.event == "message" then
    if ws.data == "count" then
      local n = tonumber(ws:get("n") or "0") + 1
      ws:set("n", tostring(n))
      ws:send("count " .. n)
    elseif ws.data == "reply" then
      return ctx:text(200, "replied")
    elseif ws.data == "bye" then
      ws:close(4000, "asked to leave")
    elseif ws.data == "boom" then
      error("handler failure")
    else
      ws:send(ws.data, ws.kind)
    end
  end
end)

-- Rooms: members of a room hear each other, never themselves.
app:ws("/rooms/:room", { params = { room = m.slug() } }, function(ctx)
  local topic = "room:" .. ctx.params.room
  if ctx.ws.event == "open" then
    ctx.ws:subscribe(topic)
  elseif ctx.ws.event == "message" then
    ctx:publish(topic, ctx.ws.data)
  end
end)

-- Plain HTTP publishing into a room.
app:post("/rooms/:room/announce", { params = { room = m.slug() } }, function(ctx)
  local delivered = ctx:publish("room:" .. ctx.params.room, ctx:body())
  return ctx:text(200, tostring(delivered))
end)

app:ws("/small", { websocket = { max_message_bytes = 16, max_connections = 1 } }, function(ctx)
  if ctx.ws.event == "message" then ctx.ws:send(ctx.ws.data) end
end)

app:ws("/heartbeat", { websocket = { ping_interval_ms = 200, idle_timeout_ms = 700 } }, function(ctx)
  if ctx.ws.event == "message" then ctx.ws:send(ctx.ws.data) end
end)

return app
