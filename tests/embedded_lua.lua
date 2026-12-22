-- Embedded Lua (docs/EMBEDDED_LUA.md): graph.zig carries the files the
-- server loads at run time when METEORITE_EMBED_LUA=1.
package.path = "src/?.lua;src/?/init.lua;tests/?.lua;;"

local graph_zig = require("codegen.graph_zig")
local test = require("test")

local function write_file(path, content)
  local file = assert(io.open(path, "wb"))
  file:write(content)
  file:close()
end

test("zig_bytes escapes everything but printable ASCII", function()
  test.assert_eq(graph_zig.zig_bytes('return function(r)\n\treturn "a\\b" -- ñ\nend'),
    '"return function(r)\\x0a\\x09return \\x22a\\x5cb\\x22 -- \\xc3\\xb1\\x0aend"')
  test.assert_eq(graph_zig.zig_bytes(""), '""')
end)

test("the Lua files of routes, plugins and tasks, each once", function()
  local graph = {
    routes = {
      { id = "route_1", handler = { kind = "inline_lua", lifted = { chunk_path = "/b/.meteorite/graph/x/../../lua/inline/route_1.lua", runtime_path = ".meteorite/lua/inline/route_1.lua" } } },
      { id = "route_2", handler = { kind = "lua", path = "src/handlers/a.lua" } },
      { id = "route_3", handler = { kind = "zig", symbol = "x" } },
      { id = "route_4", handler = { kind = "lua", path = "src/handlers/a.lua" } },
    },
    plugins = { { id = "p1", handler = { kind = "inline_lua", lifted = { chunk_path = "/b/p1.lua", runtime_path = ".meteorite/lua/plugins/p1.lua" } } } },
    tasks = { { id = "task_1", handler = { kind = "inline_lua", lifted = { chunk_path = ".meteorite/lua/tasks/task_1.lua" } } } },
  }
  local files = graph_zig.lua_chunk_files(graph)
  test.assert_table_eq(files, {
    { path = ".meteorite/lua/inline/route_1.lua", source = "/b/.meteorite/graph/x/../../lua/inline/route_1.lua" },
    { path = "src/handlers/a.lua", source = "src/handlers/a.lua" },
    { path = ".meteorite/lua/plugins/p1.lua", source = "/b/p1.lua" },
    { path = ".meteorite/lua/tasks/task_1.lua", source = ".meteorite/lua/tasks/task_1.lua" },
  })
end)

test("embedded only when asked", function()
  local dir = os.tmpname()
  os.remove(dir)
  assert(os.execute("mkdir -p " .. string.format("%q", dir)))
  local chunk = dir .. "/route_1.lua"
  write_file(chunk, "return function() return 1 end\n")
  local graph = { routes = { { id = "route_1", handler = { kind = "inline_lua", lifted = { chunk_path = chunk, runtime_path = ".meteorite/lua/inline/route_1.lua" } } } } }
  local off, on = {}, {}
  graph_zig.emit_embedded_lua(graph, off, false)
  graph_zig.emit_embedded_lua(graph, on, true)
  local off_text, on_text = table.concat(off, "\n"), table.concat(on, "\n")
  test.assert_true(off_text:find("pub const embedded_lua = [_]EmbeddedLua{\n};", 1, true) ~= nil, off_text)
  test.assert_true(on_text:find('.path = ".meteorite/lua/inline/route_1.lua", .source = "return function() return 1 end\\x0a"', 1, true) ~= nil, on_text)
  os.remove(chunk)
  test.assert_error(function()
    graph_zig.emit_embedded_lua(graph, {}, true)
  end, "can't embed .meteorite/lua/inline/route_1.lua")
  os.remove(dir)
end)

test.run()
