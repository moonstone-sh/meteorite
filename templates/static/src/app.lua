local m = require("meteorite")

---@type MeteoriteApp
local app = m.app({ name = "{{name}}" })

app:get("/", { summary = "Greet the caller" }, m.zig("zig/handlers/root.zig"))
app:get("/health", { summary = "Report service health" }, m.zig("zig/handlers/health.zig"))

return app
