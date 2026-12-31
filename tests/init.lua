package.path = "src/?.lua;src/?/init.lua;tests/?.lua;" .. package.path

local init = require("cli.init")
local templates = require("cli.templates")
local test = require("test")

local function read_file(path)
  local file = assert(io.open(path, "rb"))
  local content = file:read("*a")
  file:close()
  return content
end

local function resolve_moon_bin()
  local env_bin = os.getenv("MOONSTONE_BIN")
  if env_bin and env_bin ~= "" then return env_bin end
  local res = os.execute("command -v moon >/dev/null 2>&1")
  if res == true or res == 0 then return "moon" end
  return "../moonstone/zig-out/bin/moon"
end

local function remove_tree(path)
  os.execute("rm -rf " .. string.format("%q", path))
end

test "meteorite standalone manifest uses Moonstone v2 canonical storage" (function()
  local manifest = templates.moonstone_manifest("standalone-service", "hybrid")

  test.assert_true(manifest:find("manifest_version = 2", 1, true) ~= nil)
  test.assert_true(manifest:find('kind = "script"', 1, true) ~= nil)
  test.assert_true(manifest:find('kind = "app"', 1, true) == nil)
  test.assert_true(manifest:find('constraint = "' .. require("cli.dependencies").ballad .. '"', 1, true) ~= nil)
end)

test "meteorite init augments an empty Moonstone host with canonical tools" (function()
  local target = os.tmpname()
  os.remove(target)
  assert(os.execute("mkdir -p " .. string.format("%q", target)))
  local manifest_path = target .. "/moonstone.toml"
  local manifest = assert(io.open(manifest_path, "wb"))
  manifest:write(table.concat({
    "manifest_version = 2",
    "",
    "[package]",
    'name = "service"',
    'version = "0.1.0"',
    'kind = "script"',
    "",
    "[interpreter]",
    'name = "lua"',
    'version = "5.4"',
    'abi = "5.4"',
    "",
  }, "\n"))
  manifest:close()

  init.run({ "init", target, "--no-sync" }, {
    print_help = function() end,
    roots = {
      install_root = "./",
      module_root = "src/",
    },
    moon_bin = resolve_moon_bin(),
  })

  local updated = read_file(manifest_path)
  for _, dependency in ipairs(init.host_dependencies) do
    test.assert_true(updated:find('name = "' .. dependency.name .. '"', 1, true) ~= nil)
    test.assert_true(updated:find('constraint = "' .. dependency.constraint .. '"', 1, true) ~= nil)
  end
  test.assert_true(updated:find('[dependencies.tool]', 1, true) == nil)
  test.assert_true(updated:find('role = "dev"', 1, true) ~= nil)
  test.assert_true(updated:find('[scripts]', 1, true) == nil)
  test.assert_true(read_file(target .. "/scripts/dev.lua"):find('moon run Watch_supervisor.lua', 1, true) ~= nil)
  test.assert_true(read_file(target .. "/scripts/build.lua"):find('moon exec -- ballad play Dev_partiture.lua', 1, true) ~= nil)
  test.assert_true(read_file(target .. "/scripts/check.lua"):find('moon exec -- ballad play Check_partiture.lua', 1, true) ~= nil)
  local build_file = read_file(target .. "/build.zig")
  test.assert_true(build_file:find("meteorite/zig/build_api.zig", 1, true) ~= nil)
  test.assert_true(build_file:find("meteorite.addService", 1, true) ~= nil)
  test.assert_true(read_file(target .. "/build.zig.zon"):find(".fingerprint = 0x", 1, true) ~= nil)

  remove_tree(target)
end)

test "meteorite init preserves existing Moonstone scripts" (function()
  local target = os.tmpname()
  os.remove(target)
  assert(os.execute("mkdir -p " .. string.format("%q", target)))
  local manifest_path = target .. "/moonstone.toml"
  local manifest = assert(io.open(manifest_path, "wb"))
  manifest:write(table.concat({
    "manifest_version = 2",
    "",
    "[package]",
    'name = "service"',
    'version = "0.1.0"',
    'kind = "script"',
    "",
  }, "\n"))
  manifest:close()
  assert(os.execute("mkdir -p " .. string.format("%q", target .. "/scripts")))
  local user = assert(io.open(target .. "/scripts/dev.lua", "wb"))
  user:write("print('user-owned-dev')")
  user:close()

  init.run({ "init", target, "--no-sync" }, {
    print_help = function() end,
    roots = {
      install_root = "./",
      module_root = "src/",
    },
    moon_bin = resolve_moon_bin(),
  })

  local updated = read_file(manifest_path)
  test.assert_eq(read_file(target .. "/scripts/dev.lua"), "print('user-owned-dev')")
  test.assert_true(read_file(target .. "/scripts/build.lua"):find('moon exec -- ballad play Dev_partiture.lua', 1, true) ~= nil)
  test.assert_true(read_file(target .. "/scripts/check.lua"):find('moon exec -- ballad play Check_partiture.lua', 1, true) ~= nil)
  test.assert_true(read_file(target .. "/build.zig"):find("meteorite.addService", 1, true) ~= nil)
  test.assert_true(read_file(target .. "/build.zig.zon"):find(".fingerprint = 0x", 1, true) ~= nil)

  remove_tree(target)
end)

test "meteorite init projects existing tool modules without changing the pinned version" (function()
  local target = os.tmpname()
  os.remove(target)
  assert(os.execute("mkdir -p " .. string.format("%q", target)))
  local file = assert(io.open(target .. "/moonstone.toml", "wb"))
  file:write([=[manifest_version = 2
[package]
name = "adopt-tool"
version = "0.1.0"
kind = "script"
[[dependencies]]
name = "moonstone/meteorite"
constraint = "=0.3.5"
role = "tool"
]=])
  file:close()
  init.run({ "init", target, "--no-sync" }, {
    print_help = function() end,
    roots = { install_root = "./", module_root = "src/" },
    moon_bin = resolve_moon_bin(),
  })
  local updated = read_file(target .. "/moonstone.toml")
  test.assert_true(updated:find('constraint = "=0.3.5"', 1, true) ~= nil)
  test.assert_true(updated:find('role = "dev"', 1, true) ~= nil)
  local build = read_file(target .. "/build.zig")
  test.assert_true(build:find('"project-root"', 1, true) ~= nil)
  test.assert_true(build:find('"meteorite-cli"', 1, true) ~= nil)
  remove_tree(target)
end)

test.run()
