--- The Meteorite release version: the one place to change it. The CLI, the
--- `moonstone/meteorite` constraint `meteorite init` adds to a host, and the
--- generated app manifest read it from here. moonstone.toml's [package]
--- version must match (tests/version.lua checks).
local version = {
  release = "0.11.0",
}

--- The caret constraint on this release ("^0.11.0").
function version.constraint()
  return "^" .. version.release
end

return version
