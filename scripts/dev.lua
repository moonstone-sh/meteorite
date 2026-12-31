local ok, _, code = os.execute("moon run src/cli/main.lua -- dev --mode hybrid_dev --backend fast_http --hybrid-profile optimized --router-dispatch param_matchers")
if not ok then os.exit(code or 1) end
