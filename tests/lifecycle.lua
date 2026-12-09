package.path = "src/?.lua;src/?/init.lua;tests/?.lua;;"

-- Start-up/shutdown hooks, timers, tasks and WebSocket clients (docs/lifecycle.md).
local m = require("meteorite")
local route = require("core.route")
local test = require("test")

local function graph_of(app, mode)
  return route.normalize_app(app, { mode = mode or "dev" })
end

test "lifecycle declarations become graph tasks in declaration order" (function()
  local app = m.app({ name = "lc" })
  app:on_start(function(ctx) end)
  app:every(250, function(ctx) end, { name = "tick", data = "d" })
  app:after(1000, function(ctx) end)
  app:task("later", function(ctx) end)
  app:on_stop(function(ctx) end)
  app:on_start(function(ctx) end)
  app:ws_client("peer", { websocket = { max_message_bytes = 4096, max_connections = 2 }, connect_timeout_ms = 3000 }, function(ctx) end)
  local tasks = graph_of(app).tasks
  test.assert_eq(#tasks, 7, "task count")
  local kinds = {}
  for i, t in ipairs(tasks) do
    kinds[#kinds + 1] = t.kind
    test.assert_eq(t.id, "task_" .. i, "stable id")
  end
  test.assert_eq(table.concat(kinds, ","), "start,timer,timer,task,stop,start,ws_client", "kinds in order")
  test.assert_eq(tasks[2].interval_ms, 250, "every interval")
  test.assert_eq(tasks[2].delay_ms, 250, "every starts one interval after start-up")
  test.assert_eq(tasks[2].name, "tick", "timer name")
  test.assert_eq(tasks[2].data, "d", "timer data")
  test.assert_eq(tasks[3].interval_ms, 0, "after runs once")
  test.assert_eq(tasks[3].delay_ms, 1000, "after delay")
  test.assert_eq(tasks[7].websocket.max_message_bytes, 4096, "client limits")
  test.assert_eq(tasks[7].websocket.max_connections, 2, "client max_connections")
  test.assert_eq(tasks[7].websocket.ping_interval_ms, 25000, "route defaults fill the rest")
  test.assert_eq(tasks[7].connect_timeout_ms, 3000, "connect timeout")
end)

test "every accepts delay_ms and the options-first order" (function()
  local app = m.app({ name = "lc2" })
  app:every(100, { delay_ms = 0, name = "now" }, function(ctx) end)
  local t = graph_of(app).tasks[1]
  test.assert_eq(t.delay_ms, 0, "delay_ms")
  test.assert_eq(t.name, "now", "name")
end)

test "an app without lifecycle code has no tasks" (function()
  local app = m.app({ name = "plain" })
  app:get("/", function(ctx) return "x" end)
  test.assert_eq(#graph_of(app).tasks, 0, "no tasks")
end)

test "lifecycle declarations are validated" (function()
  local app = m.app({ name = "bad" })
  test.assert_error(function() app:every(0, function() end) end, "whole number of milliseconds", "zero interval")
  test.assert_error(function() app:after(1.5, function() end) end, "whole number of milliseconds", "fractional delay")
  test.assert_error(function() app:every(10, function() end, { bogus = 1 }) end, "unknown option bogus", "unknown option")
  test.assert_error(function() app:after(10, function() end, { delay_ms = 3 }) end, "delay_ms is for app:every", "after delay_ms")
  test.assert_error(function() app:every(10, function() end, { data = 3 }) end, "data must be a string", "data type")
  test.assert_error(function() app:on_start("handlers.start") end, "Zig handlers are not supported", "zig hook")
  test.assert_error(function() app:on_stop(42) end, "expected a Lua function", "bad handler")
  test.assert_error(function() app:task("bad name", function() end) end, "identifier-like", "task name")
  app:task("dup", function() end)
  test.assert_error(function() app:task("dup", function() end) end, "already declared", "duplicate task")
  app:ws_client("dup", function() end) -- clients have their own names
  test.assert_error(function() app:ws_client("dup", function() end) end, "already declared", "duplicate client")
  test.assert_error(function() app:ws_client("c", { websocket = { nope = 1 } }, function() end) end, "unknown websocket option", "client limits")
  test.assert_error(function() app:ws_client("c2", { connect_timeout_ms = 0 }, function() end) end, "connect_timeout_ms", "connect timeout")
end)

test "static builds refuse lifecycle code" (function()
  local app = m.app({ name = "static" })
  app:on_start(function(ctx) end)
  test.assert_error(function() graph_of(app, "release-static") end, "static build cannot include Lua lifecycle code", "static refusal")
end)

test.run()
