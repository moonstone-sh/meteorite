package.path = "src/?.lua;src/?/init.lua;tests/?.lua;" .. package.path

local backends = require("core.backends")
local test = require("test")

local expected_backends = { "std_http", "fast_http", "ipc_unixsocket_http", "ipc_unixsocket" }

--- zig/build_api.zig's reading of the facts (what build_info gets), one
--- `name transport protocol capability=bool ...` line per backend.
local function zig_facts()
  local command = "zig run --dep build_api -Mroot=tests/support/backend_facts.zig -Mbuild_api=zig/build_api.zig 2>&1"
  local pipe = assert(io.popen(command, "r"))
  local output = pipe:read("*a")
  local ok, _, code = pipe:close()
  assert(ok == true or code == 0, "zig run failed:\n" .. output)
  local facts = {}
  for line in output:gmatch("[^\n]+") do
    local name, transport, protocol, rest = line:match("^(%S+) (%S+) (%S+)(.*)$")
    local entry = { transport = transport, protocol = protocol, capabilities = {} }
    for capability, value in rest:gmatch("(%S+)=(%S+)") do entry.capabilities[capability] = value == "true" end
    facts[name] = entry
  end
  return facts
end

test "every backend has facts" (function()
  for _, name in ipairs(expected_backends) do
    test.assert_true(backends.all()[name] ~= nil, name)
  end
end)

test "Lua and Zig agree on every backend's transport, protocol and capabilities" (function()
  local zig = zig_facts()
  local count = 0
  for name, entry in pairs(zig) do
    count = count + 1
    test.assert_eq(backends.transport(name), entry.transport)
    test.assert_eq(backends.protocol(name), entry.protocol)
    local lua_capabilities = backends.capabilities(name)
    for capability, value in pairs(entry.capabilities) do
      test.assert_eq(lua_capabilities[capability], value, name .. "." .. capability)
    end
    for capability, value in pairs(lua_capabilities) do
      test.assert_eq(entry.capabilities[capability], value, name .. "." .. capability .. " (Zig)")
    end
  end
  test.assert_eq(count, #expected_backends)
end)

test "peer credentials: every backend but std_http applies the policy" (function()
  for _, name in ipairs(expected_backends) do
    test.assert_eq(backends.capabilities(name).peer_credentials, name ~= "std_http", name)
  end
end)

test "no Lua source hardcodes backend capabilities" (function()
  local listing = assert(io.popen("grep -rlE '(^|[^_])peer_credentials = (true|false)|is_native_ipc' src"))
  local offenders = listing:read("*a")
  listing:close()
  test.assert_eq(offenders, "")
end)

test "the ZON decoder reads nested structs, strings, booleans and comments" (function()
  local value = backends.decode_zon('// c\n.{ .a = .{ .b = "x", .c = true, }, .d = false, .e = 7 }\n')
  test.assert_eq(value.a.b, "x")
  test.assert_eq(value.a.c, true)
  test.assert_eq(value.d, false)
  test.assert_eq(value.e, 7)
end)

test.run()
