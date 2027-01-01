# Multipart uploads

A route declared with `multipart = { ... }` accepts `multipart/form-data`
bodies (HTML forms with files). Fields are kept in memory; files are streamed
to temp files as they arrive, so memory stays bounded whatever the upload
size. Temp files are deleted after the request unless the handler moves them.

```lua
app:post("/packs", {
  multipart = {
    max_parts = 8,                       -- fields + files
    max_field_bytes = 4096,              -- per field value
    max_file_bytes = 64 * 1024 * 1024,   -- per file
    max_body_bytes = 65 * 1024 * 1024,   -- whole body (content-length)
    temp_dir = "/var/lib/app/uploads",   -- optional
  },
}, function(ctx)
  local form = ctx:form()
  if not form then return end            -- 413/400/415 already sent
  local title = form.fields.title
  for _, file in ipairs(form.files) do
    -- file.field, file.filename, file.content_type, file.size, file.path
    local ok, err = form:save(file, "packs/" .. ctx:request_id() .. ".mrpack")
    if not ok then return ctx:text(500, err) end
  end
  return ctx:text(201, "stored " .. #form.files)
end)
```

The canonical form takes the same table as `body = { multipart = { ... } }`.

## Declaring a route

- Every limit is required: uploads have no safe defaults. Unknown keys,
  non-positive values and `max_file_bytes > max_body_bytes` fail when the
  graph is built, as do multipart options on routes other than POST, PUT and
  PATCH.
- `temp_dir` defaults to `TMPDIR` (or `TEMP`), else `/tmp`. Put it on the
  same file system as the files' destination so `save` is a rename.
- Multipart routes skip the JSON and URL-encoded body validation, and
  `ctx:body()` fails on them: the body is read once, as a stream, by `form`.

## Reading the form

`ctx:form()` parses the body on its first call and returns the same form
afterwards.

| Lua | Zig (`ctx.form()`) | |
| --- | --- | --- |
| `form.fields[name]` | `form.field(name)` | first value of a field |
| `form.field_list` | `form.fields` | every field, in order, `{ name, value }` |
| `form.files` | `form.files` | `{ field, filename, content_type, size, path }` |
| `form:save(file, dest)` | `form.save(index, dest)` | moves the temp file to `dest` |

- `filename` is metadata only: the last path component of what the client
  sent, without control characters, at most 255 bytes, `upload` if nothing
  is left. RFC 5987 `filename*` is preferred when present. Never use it as a
  path without your own checks.
- A file input left empty (browsers send `filename=""` and no data) is
  dropped.
- `path` is the temp file, `0600`, named `meteorite-upload-<random>`. Read
  it, copy it or `save` it; it is deleted when the request ends unless saved.
- `save` renames, or copies and deletes across file systems. Lua returns
  `true` or `nil, message`; Zig returns an error.

The handler decides when the body is read: a guard or auth check that
answers before calling `form` never writes a file (the unread body is
drained so the connection can be reused).

## Errors

The status is decided by the runtime, the same on every backend:

| Status | When |
| --- | --- |
| 413 | `content-length` over `max_body_bytes` (before any byte is read) |
| 413 | more than `max_parts`; a field over `max_field_bytes`; a file over `max_file_bytes`; part headers over 8 KiB |
| 400 | malformed body, missing or invalid boundary, a part without `name`, nested `multipart/*` parts, a body that ends before the closing boundary |
| 415 | `content-type` is not `multipart/form-data` |
| 411 | chunked request body (a length is required) |

When `form` rejects a body it sends that response itself, closes the
connection afterwards (part of the body may be unread), deletes every temp
file it created, and returns `nil, "rejected"` (Zig:
`error.MultipartRejected`); the handler just returns. Anything it stages
afterwards is discarded.

A client that disconnects mid-upload ends the parse the same way: the
partial temp files are deleted.

## Expect: 100-continue

Clients such as curl send `Expect: 100-continue` with large bodies and wait
for `100 Continue` before sending them. Multipart routes answer it when
`form` starts reading. A request refused earlier (413 from its length, a
guard's 401) gets its response without a `100`, the client does not send the
body, and the connection is closed afterwards.

## Backends

`fast_http` (both strategies), `std_http` and `ipc_unixsocket_http`
support multipart routes. The `ipc_unixsocket` backend does not: a
multipart route fails the graph build with a diagnostic.

Acceptance: `moon exec -- bash fixtures/tests/multipart.sh` (browser-style form, limits,
malformed and aborted uploads, `100-continue`, a 64 MiB upload with bounded
memory).
