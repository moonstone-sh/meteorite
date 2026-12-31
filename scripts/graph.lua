local ok, _, code = os.execute("moon run src/cli/main.lua -- graph fixtures/apps/showcase-service/src/main.lua .meteorite/graph/current release-static fast_http")
if not ok then os.exit(code or 1) end
