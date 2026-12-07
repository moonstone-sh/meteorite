package.path = "src/?.lua;src/?/init.lua;tests/?.lua;" .. package.path

local version = require("cli.version")
local init = require("cli.init")
local templates = require("cli.templates")
local test = require("test")

local function read_file(path)
  local file = assert(io.open(path, "rb"))
  local content = file:read("*a")
  file:close()
  return content
end

local function package_version(manifest)
  local section = manifest:match("%[package%](.-)\n%[") or manifest:match("%[package%](.*)$")
  return section and section:match('\nversion%s*=%s*"([^"]+)"')
end

test "src/cli/version.lua matches moonstone.toml's [package] version" (function()
  test.assert_eq(package_version(read_file("moonstone.toml")), version.release)
  test.assert_true(version.release:match("^%d+%.%d+%.%d+$") ~= nil, "release is MAJOR.MINOR.PATCH")
end)

test "no other source hardcodes the release version" (function()
  for _, source in ipairs({ "src/cli/main.lua", "src/cli/init.lua", "src/cli/templates.lua" }) do
    test.assert_true(read_file(source):find(version.release, 1, true) == nil, source .. " repeats " .. version.release)
  end
end)

test "init and the app manifest template constrain on this release" (function()
  local found = false
  for _, dependency in ipairs(init.host_dependencies) do
    if dependency.name == "moonstone/meteorite" then
      test.assert_eq(dependency.constraint, "^" .. version.release)
      found = true
    end
  end
  test.assert_true(found, "init.host_dependencies has moonstone/meteorite")
  local manifest = templates.moonstone_manifest("service", "hybrid")
  test.assert_true(manifest:find('constraint = "^' .. version.release .. '"', 1, true) ~= nil)
end)

test.run()
