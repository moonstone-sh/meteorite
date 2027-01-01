local ok, _, code = os.execute("zig build install-server -Dgraph-input=fixtures/apps/showcase-service/src/main.lua -Dgraph-output=.meteorite/graph/current")
if not ok then os.exit(code or 1) end
