--- What each backend is: transport, wire protocol and capabilities.
---
--- The facts live in zig/backends/backends.zon, which zig/build_api.zig
--- imports into the server's build_info; this module reads the same file so
--- the graph and release manifests report what the server reports.
--- tests/backends.lua checks the two readings agree.

local backends = {}

local function dirname(file)
  return file:match("^(.*[/\\])") or "./"
end

local function read_file(file)
  local handle = io.open(file, "rb")
  if not handle then return nil end
  local content = handle:read("*a")
  handle:close()
  return content
end

--- backends.zon next to this module: `<root>/zig/` in a checkout
--- (src/core/backends.lua) and in the package (meteorite/core/backends.lua
--- beside meteorite/zig/).
local function facts_path()
  local source = debug.getinfo(1, "S").source:gsub("^@", "")
  local here = dirname(source)
  for _, candidate in ipairs({ here .. "../zig/backends/backends.zon", here .. "../../zig/backends/backends.zon" }) do
    if read_file(candidate) then return candidate end
  end
  error("meteorite: zig/backends/backends.zon not found next to " .. source)
end

--- Decode the ZON subset backends.zon uses: nested `.{ .name = value, }`
--- structs whose values are strings, booleans or integers, and `//` comments.
function backends.decode_zon(text, origin)
  local pos = 1
  local function fail(message)
    error(string.format("%s:%d: %s", origin or "zon", pos, message))
  end
  local function skip()
    while true do
      local _, stop = text:find("^%s+", pos)
      if stop then pos = stop + 1 end
      if text:sub(pos, pos + 1) == "//" then
        pos = (text:find("\n", pos, true) or #text) + 1
      else
        return
      end
    end
  end
  local value
  local function struct()
    local result = {}
    while true do
      skip()
      if text:sub(pos, pos) == "}" then
        pos = pos + 1
        return result
      end
      local name = text:match("^%.([%a_][%w_]*)", pos)
      if not name then fail("expected .field") end
      pos = pos + #name + 1
      skip()
      if text:sub(pos, pos) ~= "=" then fail("expected =") end
      pos = pos + 1
      result[name] = value()
      skip()
      if text:sub(pos, pos) == "," then pos = pos + 1 end
    end
  end
  value = function()
    skip()
    if text:sub(pos, pos + 1) == ".{" then
      pos = pos + 2
      return struct()
    end
    local str = text:match('^"([^"\\]*)"', pos)
    if str then
      pos = pos + #str + 2
      return str
    end
    for literal, decoded in pairs({ ["true"] = true, ["false"] = false }) do
      if text:find("^" .. literal .. "%f[^%w_]", pos) then
        pos = pos + #literal
        return decoded
      end
    end
    local number = text:match("^%-?%d+", pos)
    if number then
      pos = pos + #number
      return math.tointeger and math.tointeger(tonumber(number)) or tonumber(number)
    end
    fail("unsupported value")
  end
  local result = value()
  skip()
  if pos <= #text then fail("trailing content") end
  return result
end

local cached

--- Every backend's facts, keyed by backend name.
function backends.all()
  if not cached then
    local path = facts_path()
    cached = backends.decode_zon(assert(read_file(path)), path)
  end
  return cached
end

local capability_names = { "http_headers", "cookies", "cors", "redirects", "ipc_metadata", "peer_credentials", "static_files" }
backends.capability_names = capability_names

local function facts(backend)
  local entry = backends.all()[backend]
  if not entry then error("meteorite: unknown backend " .. tostring(backend)) end
  return entry
end

function backends.transport(backend)
  return facts(backend).transport
end

function backends.protocol(backend)
  return facts(backend).protocol
end

--- The capabilities table manifests record (`peer_credentials`: the backend
--- applies the Unix peer credential policy; the server also needs an OS that
--- reports peer credentials).
function backends.capabilities(backend)
  local entry = facts(backend)
  local result = {}
  for _, name in ipairs(capability_names) do result[name] = entry[name] end
  return result
end

return backends
