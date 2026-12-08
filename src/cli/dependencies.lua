--- The Moonstone dependencies `meteorite init` adds to a host and the
--- generated app manifest declares: the one place their constraints live.
--- Meteorite's own constraint follows src/cli/version.lua; Ballad's must
--- match what meteorite itself declares for moonstone/ballad in
--- moonstone.toml (tests/version.lua checks both).
local version = require("cli.version")

local dependencies = {
  ballad = "^0.4.3",
}

--- Host dependencies, in manifest order.
dependencies.host = {
  { name = "moonstone/meteorite", constraint = version.constraint(), role = "dev" },
  { name = "moonstone/ballad", constraint = dependencies.ballad, role = "tool" },
}

return dependencies
