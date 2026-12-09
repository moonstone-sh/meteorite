package.path = "src/?.lua;src/?/init.lua;tests/?.lua;;"

local m = require("meteorite")
local test = require("test")

-- A built server's address is fixed at build time unless the app names
-- environment variables to read at start-up (zig/main.zig applyListenEnv).

local function graph_for(options)
  local app = m.app(options)
  app:get("/", "handlers.ok")
  return app:normalize({ mode = "release-static" })
end

test "listen keeps the declared address and no env names by default" (function()
  local graph = graph_for({ name = "plain", host = "127.0.0.1", port = 9001 })
  test.assert_eq(graph.listen.port, 9001, "declared port")
  test.assert_eq(graph.listen.port_env, nil, "no port_env unless declared")
  test.assert_eq(graph.listen.host_env, nil, "no host_env unless declared")
end)

test "listen carries opted-in env variable names" (function()
  local graph = graph_for({ name = "env", port = 8080, port_env = "PORT", host_env = "HOST" })
  test.assert_eq(graph.listen.port, 8080, "declared port is still the default")
  test.assert_eq(graph.listen.port_env, "PORT", "port_env")
  test.assert_eq(graph.listen.host_env, "HOST", "host_env")
end)

test "listen rejects env names that are not variable names" (function()
  test.assert_error(function() graph_for({ name = "bad", port_env = "PORT=1" }) end,
    "port_env must be an environment variable name", "invalid port_env")
  test.assert_error(function() graph_for({ name = "bad2", host_env = 7 }) end,
    "host_env must be an environment variable name", "invalid host_env")
end)

test "unix_socket and tcp are carried to the listen config" (function()
  local graph = graph_for({
    name = "unix",
    unix_socket = { path = "/run/user/1000/node.sock", path_env = "NODE_SOCKET" },
    tcp = false,
  })
  test.assert_eq(graph.listen.unix_path, "/run/user/1000/node.sock", "unix_path")
  test.assert_eq(graph.listen.unix_path_env, "NODE_SOCKET", "unix_path_env")
  test.assert_eq(graph.listen.unix_mode, "0600", "default mode")
  test.assert_eq(graph.listen.tcp, false, "tcp")
  local env_only = graph_for({ name = "env-only", unix_socket = { path_env = "NODE_SOCKET", mode = "660" } })
  test.assert_eq(env_only.listen.unix_path, "", "no declared path")
  test.assert_eq(env_only.listen.unix_mode, "660", "mode")
  test.assert_eq(env_only.listen.tcp, nil, "tcp stays the default")
end)

test "unix_socket takes a named pipe path for Windows servers" (function()
  local graph = graph_for({ name = "pipe", unix_socket = { path = "\\\\.\\pipe\\modman-node" } })
  test.assert_eq(graph.listen.unix_path, "\\\\.\\pipe\\modman-node", "pipe path")
  test.assert_error(function() graph_for({ name = "p1", unix_socket = { path = "\\\\.\\pipe\\" } }) end, "must be an absolute path", "no pipe name")
  test.assert_error(function() graph_for({ name = "p2", unix_socket = { path = "\\\\.\\pipe\\a\\b" } }) end, "must be an absolute path", "backslash in name")
  test.assert_error(function() graph_for({ name = "p3", unix_socket = { path = "C:\\node.sock" } }) end, "must be an absolute path", "a file path")
end)

test "unix_socket and tcp reject bad values" (function()
  test.assert_error(function() graph_for({ name = "a", unix_socket = "/tmp/x.sock" }) end, "unix_socket must be a table", "not a table")
  test.assert_error(function() graph_for({ name = "b", unix_socket = {} }) end, "needs a path or a path_env", "empty")
  test.assert_error(function() graph_for({ name = "c", unix_socket = { path = "x.sock" } }) end, "must be an absolute path", "relative")
  test.assert_error(function() graph_for({ name = "d", unix_socket = { path = "/" .. string.rep("a", 120) } }) end, "at most 107 bytes", "too long")
  test.assert_error(function() graph_for({ name = "e", unix_socket = { path = "/x.sock", mode = "0999" } }) end, "octal permissions", "bad mode")
  test.assert_error(function() graph_for({ name = "f", unix_socket = { path = "/x.sock", owner = "me" } }) end, "unix_socket.owner is not an option", "unknown key")
  test.assert_error(function() graph_for({ name = "g", unix_socket = { path_env = "A-B" } }) end, "path_env must be an environment variable name", "bad env")
  test.assert_error(function() graph_for({ name = "h", tcp = false }) end, "tcp = false needs a unix_socket", "tcp off, no socket")
  test.assert_error(function() graph_for({ name = "i", tcp = "no" }) end, "tcp must be a boolean", "tcp type")
end)

test "unix_socket needs the fast_http backend" (function()
  local emitter = require("codegen.emitter")
  local app = m.app({ name = "unix-std", unix_socket = { path = "/tmp/x.sock" } })
  app:get("/", "handlers.ok")
  local out = os.tmpname()
  os.remove(out)
  for _, backend in ipairs({ "std_http", "ipc_unixsocket_http", "ipc_unixsocket" }) do
    test.assert_error(function() emitter.emit(app, { output = out, backend = backend }) end,
      "backend-incompatible listen options", backend)
  end
  os.execute("rm -rf '" .. out .. "'")
end)

test "read and idle timeouts are carried to the listen config" (function()
  local graph = graph_for({ name = "timeouts", read_timeout_ms = 5000, idle_timeout_ms = 0 })
  test.assert_eq(graph.listen.read_timeout_ms, 5000, "read_timeout_ms")
  test.assert_eq(graph.listen.idle_timeout_ms, 0, "idle_timeout_ms (0 disables)")
  local plain = graph_for({ name = "no-timeouts" })
  test.assert_eq(plain.listen.read_timeout_ms, nil, "build option unless declared")
  test.assert_eq(plain.listen.idle_timeout_ms, nil, "build option unless declared")
  local zon = require("codegen.zon").encode(graph.listen)
  test.assert_true(zon:find(".read_timeout_ms = 5000,", 1, true) ~= nil, zon)
end)

test "read and idle timeouts reject bad values" (function()
  test.assert_error(function() graph_for({ name = "a", read_timeout_ms = -1 }) end, "read_timeout_ms must be a whole number of milliseconds", "negative")
  test.assert_error(function() graph_for({ name = "b", idle_timeout_ms = 1.5 }) end, "idle_timeout_ms must be a whole number of milliseconds", "fraction")
  test.assert_error(function() graph_for({ name = "c", read_timeout_ms = "10s" }) end, "read_timeout_ms must be a whole number of milliseconds", "string")
  test.assert_error(function() graph_for({ name = "d", idle_timeout_ms = 2 ^ 31 }) end, "idle_timeout_ms must be a whole number of milliseconds", "too large")
end)

test "read and idle timeouts are refused on std_http, accepted on the concurrent backends" (function()
  local emitter = require("codegen.emitter")
  local app = m.app({ name = "timeouts-std", read_timeout_ms = 1000 })
  app:get("/", "handlers.ok")
  local out = ".meteorite/graph/listen-env-timeouts"
  test.assert_error(function() emitter.emit(app, { output = out, backend = "std_http" }) end,
    "backend-incompatible listen options", "std_http")
  for _, backend in ipairs({ "fast_http", "ipc_unixsocket_http" }) do
    emitter.emit(app, { output = out, backend = backend })
    local listen = assert(io.open(out .. "/listen.zon")):read("*a")
    test.assert_true(listen:find(".read_timeout_ms = 1000,", 1, true) ~= nil, backend)
  end
  os.execute("rm -rf '" .. out .. "'")
end)

test.run()
