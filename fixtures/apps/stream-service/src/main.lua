-- Streaming and SSE acceptance fixture (fixtures/tests/streaming.sh).
local m = require("meteorite")

local app = m.app({ name = "stream-service", port = 18432, port_env = "STREAM_FIXTURE_PORT" })

-- Files the test writes before starting the server (handlers are lifted into
-- their own chunks, so the paths are literals rather than shared locals).

app:get("/health", function(ctx)
  return ctx:text(200, "ok")
end)

app:get("/files/big", function(ctx)
  local ok, reason = ctx:send_file(".meteorite/stream-fixture/big.bin")
  if not ok and reason == "closed" then ctx:publish("producer", "file stopped") end
end)

app:get("/files/download", function(ctx)
  ctx:send_file(".meteorite/stream-fixture/small.txt", { download_name = "pack ñ.mrpack", headers = { ["x-fixture"] = "yes" } })
end)

app:get("/files/missing", function(ctx)
  local ok, reason = ctx:send_file(".meteorite/stream-fixture/nope.bin")
  if not ok then return ctx:text(404, reason) end
end)

-- Chunked stream of `n` 64 KiB chunks; reports when the client leaves early.
app:get("/chunked/:n", { params = { n = m.u64() } }, function(ctx)
  local w = ctx:stream(200, "application/octet-stream", { headers = { ["x-stream"] = "chunked" } })
  local chunk = string.rep("c", 64 * 1024)
  for i = 1, ctx.params.n do
    if not w:write(chunk) then
      ctx:publish("producer", "chunked stopped at " .. i)
      return
    end
  end
  w:close()
end)

-- Fixed-length stream written in pieces.
app:get("/fixed", function(ctx)
  local w = ctx:stream(200, "text/plain", { length = 10 })
  w:write("hello")
  w:write("world")
  w:close()
end)

-- Event stream: greets, then forwards everything published to "news".
app:get("/events", function(ctx)
  local sse = ctx:sse({ keepalive_ms = 300, retry_ms = 1500 })
  sse:subscribe("news")
  sse:send("hello", { event = "greeting", id = ctx:header("last-event-id") or "0" })
  local n = 0
  while true do
    local data, topic = sse:next()
    if not data then
      ctx:publish("producer", "events stopped: " .. topic)
      return
    end
    n = n + 1
    sse:send(data, { event = topic, id = tostring(n) })
  end
end)

app:post("/news", function(ctx)
  return ctx:text(200, tostring(ctx:publish("news", ctx:body())))
end)

-- A pure producer: sends until the client goes away.
app:get("/ticker", function(ctx)
  local sse = ctx:sse({ keepalive_ms = 1000 })
  local i = 0
  while true do
    i = i + 1
    if not sse:send("tick " .. i) then
      ctx:publish("producer", "ticker stopped")
      return
    end
    -- Nothing is subscribed, so next() just waits 50 ms (or notices the close).
    local _, why = sse:next(50)
    if why == "closed" then
      ctx:publish("producer", "ticker stopped")
      return
    end
  end
end)

-- Observes producer stops (the test listens here).
app:get("/producer-log", function(ctx)
  local sse = ctx:sse({ keepalive_ms = 500 })
  sse:subscribe("producer")
  sse:comment("ready")
  while true do
    local data = sse:next()
    if not data then return end
    if not sse:send(data) then return end
  end
end)

-- Zig handlers through the typed route context (zig/handlers.zig).
app:get("/zig/file", "handlers.stream_zig_file")
app:get("/zig/chunked", "handlers.stream_zig_chunked")
app:get("/zig/events", "handlers.stream_zig_sse")
app:post("/zig/news", function(ctx)
  return ctx:text(200, tostring(ctx:publish("zig-news", ctx:body())))
end)

return app
