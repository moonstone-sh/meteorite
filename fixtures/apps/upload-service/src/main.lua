-- Multipart upload acceptance fixture (fixtures/tests/multipart.sh).
local m = require("meteorite")

local app = m.app({ name = "upload-service", port = 18433, port_env = "UPLOAD_FIXTURE_PORT" })

-- Every route stores parts under one temp dir so the test can check that
-- nothing is left behind. Handlers are lifted into their own chunks, so the
-- limits are literals rather than shared locals.

app:get("/health", function(ctx)
  return ctx:text(200, "ok")
end)

-- Describes the form; files whose `keep` field is "yes" are saved.
app:post("/upload", {
  multipart = {
    max_parts = 8,
    max_field_bytes = 1024,
    max_file_bytes = 8 * 1024 * 1024,
    max_body_bytes = 9 * 1024 * 1024,
    temp_dir = ".meteorite/upload-fixture/tmp",
  },
}, function(ctx)
  local form = ctx:form()
  if not form then return end -- 413/400/415 already sent
  local lines = {}
  for _, f in ipairs(form.field_list) do
    lines[#lines + 1] = "field " .. f.name .. "=" .. f.value
  end
  for _, file in ipairs(form.files) do
    lines[#lines + 1] = "file " .. file.field .. " " .. file.filename .. " " .. file.content_type .. " " .. file.size
    if form.fields.keep == "yes" then
      local ok, err = form:save(file, ".meteorite/upload-fixture/saved/" .. file.filename)
      if not ok then return ctx:text(500, "save failed: " .. err) end
    end
  end
  return ctx:text(200, table.concat(lines, "\n"))
end)

-- Large files, for the bounded-memory check.
app:post("/upload/big", {
  multipart = {
    max_parts = 2,
    max_field_bytes = 64,
    max_file_bytes = 96 * 1024 * 1024,
    max_body_bytes = 97 * 1024 * 1024,
    temp_dir = ".meteorite/upload-fixture/tmp",
  },
}, function(ctx)
  local form = ctx:form()
  if not form then return end
  return ctx:text(200, tostring(form.files[1] and form.files[1].size or 0))
end)

-- A guard that answers before the body is read: no temp file is created.
app:post("/upload/guarded", {
  multipart = {
    max_parts = 2,
    max_field_bytes = 64,
    max_file_bytes = 1024 * 1024,
    max_body_bytes = 2 * 1024 * 1024,
    temp_dir = ".meteorite/upload-fixture/tmp",
  },
}, function(ctx)
  if ctx:header("authorization") ~= "Bearer fixture" then
    return ctx:text(401, "unauthorized")
  end
  local form = ctx:form()
  if not form then return end
  return ctx:text(200, "files " .. #form.files)
end)

-- Typed Zig handler (zig/handlers.zig).
app:post("/zig/upload", {
  multipart = {
    max_parts = 4,
    max_field_bytes = 256,
    max_file_bytes = 1024 * 1024,
    max_body_bytes = 2 * 1024 * 1024,
    temp_dir = ".meteorite/upload-fixture/tmp",
  },
}, "handlers.upload_zig_form")

return app
