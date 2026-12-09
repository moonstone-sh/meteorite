-- Lifecycle acceptance fixture (fixtures/tests/lifecycle.sh): start/stop
-- hooks, timers, named tasks and outgoing WebSockets (docs/lifecycle.md).
-- Everything observable is published to the "events" topic (read through
-- the /events WebSocket route) or appended to $LIFECYCLE_LOG.
local m = require("meteorite")

-- LIFECYCLE_UNIX=1 at build time adds the Unix-socket listener (TCP stays).
local unix_socket = os.getenv("LIFECYCLE_UNIX") == "1"
  and { path = "/tmp/meteorite-lifecycle.sock", path_env = "LIFECYCLE_SOCKET", mode = "0600" }
  or nil
local app = m.app({ name = "lifecycle-service", port = 18441, port_env = "LIFECYCLE_PORT", unix_socket = unix_socket })

-- Hooks run in declaration order; an error in one does not stop the next.
app:on_start(function(ctx)
  local file = assert(io.open(os.getenv("LIFECYCLE_LOG"), "a"))
  file:write("start:1:", ctx.task.kind, "\n")
  file:close()
end)
app:on_start(function()
  error("start hook failure")
end)
app:on_start(function(ctx)
  local file = assert(io.open(os.getenv("LIFECYCLE_LOG"), "a"))
  file:write("start:3\n")
  file:close()
  -- Timers can be started from hooks too.
  ctx:after(50, "from_start", "hook")
end)
app:on_stop(function()
  local file = assert(io.open(os.getenv("LIFECYCLE_LOG"), "a"))
  file:write("stop:1\n")
  file:close()
end)
app:on_stop(function(ctx)
  local file = assert(io.open(os.getenv("LIFECYCLE_LOG"), "a"))
  file:write("stop:2:", ctx.task.kind, "\n")
  file:close()
end)

app:get("/health", function(ctx)
  return ctx:text(200, "ok")
end)

-- Observers: everything below publishes here.
app:ws("/events", function(ctx)
  if ctx.ws.event == "open" then
    ctx.ws:subscribe("events")
    ctx.ws:send("subscribed")
  end
end)

-- Declared timers.
app:every(100, function(ctx)
  ctx:publish("events", "tick")
end, { name = "ticker" })
app:every(120, function(ctx)
  ctx:publish("events", "faulty " .. ctx.task.name)
  error("timer failure")
end, { name = "faulty" })
app:after(1500, function(ctx)
  ctx:publish("events", "after " .. ctx.task.data)
end, { data = "once" })

-- Named tasks, scheduled with ctx:after / ctx:every.
app:task("from_start", function(ctx)
  local file = assert(io.open(os.getenv("LIFECYCLE_LOG"), "a"))
  file:write("task:", ctx.task.data, "\n")
  file:close()
end)
app:task("later", function(ctx)
  ctx:publish("events", "later " .. ctx.task.data)
end)
app:task("beat", function(ctx)
  ctx:publish("events", "beat " .. ctx.task.data)
end)

app:post("/after", function(ctx)
  local id = ctx:after(tonumber(ctx:query("ms")), "later", ctx:query("data") or "")
  return ctx:text(200, tostring(id))
end)
app:post("/every", function(ctx)
  local id = ctx:every(tonumber(ctx:query("ms")), "beat", ctx:query("data") or "")
  return ctx:text(200, tostring(id))
end)
app:post("/cancel", function(ctx)
  return ctx:text(200, tostring(ctx:cancel(tonumber(ctx:query("id")))))
end)
app:post("/after-unknown", function(ctx)
  local ok, err = pcall(ctx.after, ctx, 10, "nope")
  return ctx:text(200, tostring(ok) .. " " .. tostring(err))
end)

-- The server's own routes, for the client to talk to.
app:ws("/echo", { websocket = { max_message_bytes = 64 * 1024 } }, function(ctx)
  local ws = ctx.ws
  if ws.event == "message" then
    if ws.data == "bye" then
      ws:close(4000, "server says bye")
    elseif ws.data == "big" then
      ws:send(string.rep("x", 2048))
    else
      ws:send(ws.data, ws.kind)
    end
  end
end)
app:ws("/heartbeat", { websocket = { ping_interval_ms = 150, idle_timeout_ms = 600 } }, function(ctx)
  if ctx.ws.event == "message" then ctx.ws:send("still here " .. ctx.ws.data) end
end)

-- Outgoing WebSockets: every event is published as "client <id> ...".
app:ws_client("probe", {
  websocket = { max_message_bytes = 1024, max_connections = 8, ping_interval_ms = 150, idle_timeout_ms = 600 },
  connect_timeout_ms = 500,
}, function(ctx)
  local ws = ctx.ws
  local prefix = "client " .. tostring(ws.id) .. " "
  if ws.event == "open" then
    ctx:publish("events", prefix .. "open " .. tostring(ws:get("label")))
    if ws:get("greet") then
      ws:send("hello")
      ws:send("\0\1\2", "binary")
    end
  elseif ws.event == "message" then
    if ws.data == "reply-me" then return ctx:text(200, "replied") end
    if ws.kind == "binary" then
      ctx:publish("events", prefix .. "binary " .. #ws.data)
    else
      ctx:publish("events", prefix .. "text " .. ws.data)
    end
  elseif ws.event == "close" then
    ctx:publish("events", prefix .. "close " .. tostring(ws.code))
    local file = assert(io.open(os.getenv("LIFECYCLE_LOG"), "a"))
    file:write("client-close:", tostring(ws.code), "\n")
    file:close()
  elseif ws.event == "error" then
    ctx:publish("events", prefix .. "error " .. ws.error)
  end
end)

app:ws_client("single", { websocket = { max_connections = 1 } }, function(ctx)
  if ctx.ws.event == "close" then ctx:publish("events", "single close " .. tostring(ctx.ws.code)) end
end)

app:post("/connect", function(ctx)
  local name = ctx:query("client") or "probe"
  local id, err = ctx:ws_connect(name, ctx:query("url"), {
    headers = { ["x-probe"] = "1" },
    state = { label = ctx:query("label") or "none", greet = ctx:query("greet") },
  })
  return ctx:text(200, tostring(id or ("nil " .. err)))
end)
app:post("/connect-bad", function(ctx)
  local ok, err = pcall(ctx.ws_connect, ctx, "probe", ctx:query("url"))
  return ctx:text(200, tostring(ok) .. " " .. tostring(err))
end)
app:post("/send", function(ctx)
  local ok, err = pcall(ctx.ws_send, ctx, tonumber(ctx:query("id")), ctx:body(), ctx:query("kind"))
  return ctx:text(200, tostring(ok) .. " " .. tostring(err))
end)
app:post("/close", function(ctx)
  return ctx:text(200, tostring(ctx:ws_close(tonumber(ctx:query("id")), tonumber(ctx:query("code") or "1000"), "client says bye")))
end)

return app
