--- Start-up and shutdown hooks, timers, named tasks and WebSocket clients
--- (docs/lifecycle.md). Declared on the app at graph time; each becomes a
--- graph "task": a Lua function the server calls outside any request.
---
--- Kinds:
---   start      app:on_start(fn)            once, when the server listens
---   stop       app:on_stop(fn)             once, on graceful shutdown
---   timer      app:every(ms, fn, opts) / app:after(ms, fn, opts)
---   task       app:task(name, fn)          run by ctx:after / ctx:every
---   ws_client  app:ws_client(name, opts, fn)  events of ctx:ws_connect

local lifecycle = {}

local MAX_MS = 2147483647

local function source_info(level)
  local info = debug.getinfo(level or 3, "Sl") or {}
  local source = info.source or info.short_src or "<unknown>"
  if source:sub(1, 1) == "@" then source = source:sub(2) end
  return { file = source, line = info.currentline or info.linedefined or 0, column = 1 }
end

local function handler_of(method, handler)
  local kind = type(handler)
  if kind == "function" then return { kind = "inline_lua", value = handler } end
  if kind == "table" and handler.kind == "lua" then
    return { kind = "lua", module = handler.module, path = handler.path, nparams = handler.nparams or 1, arg_mode = handler.arg_mode or "lazy_context" }
  end
  if kind == "string" or (kind == "table" and (handler.kind == "zig" or handler.kind == "zig_file")) then
    error("app:" .. method .. ": Zig handlers are not supported here yet; use a Lua function or m.lua(...)", 3)
  end
  error("app:" .. method .. ": expected a Lua function or m.lua(...), got " .. kind, 3)
end

local function milliseconds(method, value, what, allow_zero)
  if type(value) ~= "number" or value ~= math.floor(value) or value < (allow_zero and 0 or 1) or value > MAX_MS then
    error(("app:%s: %s must be a whole number of milliseconds (%s), got %s"):format(method, what, allow_zero and ">= 0" or "> 0", tostring(value)), 3)
  end
  return value
end

local function check_name(method, name)
  if type(name) ~= "string" or not name:match("^[%a_][%w_.:%-]*$") or #name > 64 then
    error("app:" .. method .. ": name must be an identifier-like string of at most 64 characters (letters, digits, _ . : -), got " .. tostring(name), 3)
  end
  return name
end

local function check_options(method, opts, allowed)
  if opts == nil then return {} end
  if type(opts) ~= "table" then error("app:" .. method .. ": options must be a table", 3) end
  for key in pairs(opts) do
    if not allowed[key] then error("app:" .. method .. ": unknown option " .. tostring(key), 3) end
  end
  return opts
end

local function add(app, entry)
  app.lifecycle = app.lifecycle or {}
  for _, other in ipairs(app.lifecycle) do
    if entry.name and other.name == entry.name and (other.kind == "ws_client") == (entry.kind == "ws_client") then
      error(("app:%s: %s %q is already declared"):format(entry.method, entry.kind == "ws_client" and "WebSocket client" or "task", entry.name), 2)
    end
  end
  app.lifecycle[#app.lifecycle + 1] = entry
  return entry
end

function lifecycle.on_start(app, handler)
  return add(app, { method = "on_start", kind = "start", handler = handler_of("on_start", handler), source = source_info() })
end

function lifecycle.on_stop(app, handler)
  return add(app, { method = "on_stop", kind = "stop", handler = handler_of("on_stop", handler), source = source_info() })
end

local TIMER_OPTIONS = { name = true, data = true, delay_ms = true }

--- A timer declared on the app: it starts once the start hooks have run.
local function timer(app, method, ms, handler, opts, repeating)
  milliseconds(method, ms, repeating and "the interval" or "the delay", not repeating)
  if type(handler) == "table" and handler.kind == nil then
    -- app:every(ms, opts, fn) reads as well as app:every(ms, fn, opts).
    handler, opts = opts, handler
  end
  opts = check_options(method, opts, TIMER_OPTIONS)
  local data = opts.data
  if data ~= nil and type(data) ~= "string" then error("app:" .. method .. ": data must be a string", 2) end
  -- every: first run one interval after start-up unless delay_ms says otherwise.
  local delay = ms
  if opts.delay_ms ~= nil then
    if not repeating then error("app:after: the first argument is the delay; delay_ms is for app:every", 2) end
    delay = milliseconds(method, opts.delay_ms, "delay_ms", true)
  end
  return add(app, {
    method = method,
    kind = "timer",
    name = opts.name and check_name(method, opts.name) or nil,
    delay_ms = delay,
    interval_ms = repeating and ms or 0,
    data = data or "",
    handler = handler_of(method, handler),
    source = source_info(),
  })
end

function lifecycle.every(app, ms, handler, opts)
  return timer(app, "every", ms, handler, opts, true)
end

function lifecycle.after(app, ms, handler, opts)
  return timer(app, "after", ms, handler, opts, false)
end

function lifecycle.task(app, name, handler)
  return add(app, { method = "task", kind = "task", name = check_name("task", name), handler = handler_of("task", handler), source = source_info() })
end

local CLIENT_OPTIONS = { websocket = true, connect_timeout_ms = true }

function lifecycle.ws_client(app, name, opts, handler, websocket_spec)
  check_name("ws_client", name)
  if handler == nil then handler, opts = opts, nil end
  opts = check_options("ws_client", opts, CLIENT_OPTIONS)
  local timeout = opts.connect_timeout_ms == nil and 10000 or milliseconds("ws_client", opts.connect_timeout_ms, "connect_timeout_ms", false)
  return add(app, {
    method = "ws_client",
    kind = "ws_client",
    name = name,
    websocket = websocket_spec(opts.websocket),
    connect_timeout_ms = timeout,
    handler = handler_of("ws_client", handler),
    source = source_info(),
  })
end

--- Graph tasks in declaration order, with stable ids.
function lifecycle.normalize(app, mode)
  local tasks = {}
  for index, entry in ipairs(app.lifecycle or {}) do
    if mode == "release-static" then
      error(table.concat({
        "static build cannot include Lua lifecycle code",
        "",
        "mode:",
        "  release-static",
        "",
        "declared:",
        "  app:" .. entry.method .. (entry.name and ("(" .. string.format("%q", entry.name) .. ", ...)") or "(...)"),
        "",
        "declared at:",
        "  " .. tostring(entry.source.file) .. ":" .. tostring(entry.source.line or 0),
        "",
        "remediation:",
        "  build with mode = 'hybrid'; start-up hooks, timers, tasks and WebSocket clients run Lua.",
      }, "\n"), 0)
    end
    tasks[#tasks + 1] = {
      id = "task_" .. tostring(index),
      kind = entry.kind,
      -- `method` and `raw_path` label it in diagnostics, as for a route.
      method = "app:" .. entry.method,
      raw_path = entry.name or ("#" .. tostring(index)),
      name = entry.name or "",
      delay_ms = entry.delay_ms or 0,
      interval_ms = entry.interval_ms or 0,
      data = entry.data or "",
      websocket = entry.websocket,
      connect_timeout_ms = entry.connect_timeout_ms,
      handler = entry.handler,
      source = entry.source,
      runtime = { requires_lua = true },
    }
  end
  return tasks
end

return lifecycle
