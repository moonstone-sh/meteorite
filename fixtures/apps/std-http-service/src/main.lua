-- std_http read timeout fixture (fixtures/tests/std-http-timeout.sh).
local m = require("meteorite")

local app = m.app({ name = "std-http-service", port = 18437, port_env = "STD_HTTP_FIXTURE_PORT" })

app:get("/health", function(ctx)
  return ctx:text(200, "ok")
end)

app:post("/echo", function(ctx)
  return ctx:text(200, ctx:body())
end)

return app
