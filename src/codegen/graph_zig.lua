--- Top-level graph.zig assembly.

local helpers = require("codegen.helpers")
local graph_patterns = require("codegen.graph_patterns")
local graph_capabilities = require("codegen.graph_capabilities")
local graph_routes = require("codegen.graph_routes")

local graph_zig = {}

local function graph_nodes(graph)
  return graph.nodes or graph.routes or {}
end

--- A Zig string literal for any bytes: printable ASCII as is, everything
--- else (newlines, tabs, UTF-8, `\\` and `"`) as `\xNN`, which Zig accepts in literals.
---@param text string
---@return string
function graph_zig.zig_bytes(text)
  local escaped = text:gsub('[^%w ]', function(c)
    local byte = c:byte()
    if byte < 32 or byte > 126 or c == "\\" or c == '"' then return ("\\x%02x"):format(byte) end
    return c
  end)
  return '"' .. escaped .. '"'
end

--- The Lua files the server loads at run time, as `{ path, source }`: lifted
--- inline handlers (routes, plugins, tasks) and `m.lua` files. `path` is
--- what the runtime asks for, `source` the file the build reads now.
---@param graph table
---@return { path: string, source: string }[]
function graph_zig.lua_chunk_files(graph)
  local list, seen = {}, {}
  local function add(path, source)
    if not path or path == "" or seen[path] then return end
    seen[path] = true
    list[#list + 1] = { path = path, source = source or path }
  end
  local function handler_files(handler)
    handler = handler or {}
    if handler.kind == "inline_lua" and handler.lifted then
      add(handler.lifted.runtime_path or handler.lifted.chunk_path, handler.lifted.chunk_path)
    elseif handler.kind == "lua" then
      add(handler.path or handler.module, handler.source_path or handler.path)
    end
  end
  for _, route in ipairs(graph_nodes(graph)) do handler_files(route.handler) end
  for _, plugin in ipairs(graph.plugins or {}) do handler_files(plugin.handler) end
  for _, task in ipairs(graph.tasks or {}) do handler_files(task.handler) end
  return list
end

--- `pub const embedded_lua`: with METEORITE_EMBED_LUA=1 (build_api's
--- `embed_lua` option) every Lua file the server loads at run time, compiled
--- in, so the binary runs from any working directory (docs/EMBEDDED_LUA.md);
--- empty otherwise, and the runtime reads the files.
---@param graph table
---@param lines string[]
---@param embed boolean
function graph_zig.emit_embedded_lua(graph, lines, embed)
  lines[#lines + 1] = "pub const EmbeddedLua = struct { path: []const u8, source: []const u8 };"
  lines[#lines + 1] = "pub const embedded_lua = [_]EmbeddedLua{"
  if embed then
    for _, file in ipairs(graph_zig.lua_chunk_files(graph)) do
      local source = helpers.read_file(file.source)
      if not source then error("meteorite: can't embed " .. file.path .. ": can't read " .. file.source) end
      lines[#lines + 1] = "    .{ .path = " .. helpers.zig_string(file.path) .. ", .source = " .. graph_zig.zig_bytes(source) .. " },"
    end
  end
  lines[#lines + 1] = "};"
  lines[#lines + 1] = ""
end

--- Emit the main graph.zig file.
---@param graph table  Normalized route graph
---@param output string  Output directory
function graph_zig.emit(graph, output)
  local max_arena = 0
  local max_uri, max_path, max_query, max_query_pairs, max_path_segments = 0, 0, 0, 0, 0
  for _, route in ipairs(graph_nodes(graph)) do
    local memory = route.memory
    if memory.request_arena_bytes > max_arena then max_arena = memory.request_arena_bytes end
    if memory.max_uri_bytes > max_uri then max_uri = memory.max_uri_bytes end
    if memory.max_path_bytes > max_path then max_path = memory.max_path_bytes end
    if memory.max_query_bytes > max_query then max_query = memory.max_query_bytes end
    if memory.max_query_pairs > max_query_pairs then max_query_pairs = memory.max_query_pairs end
    if memory.max_path_segments > max_path_segments then max_path_segments = memory.max_path_segments end
  end
  local lines = {
    "pub const bindings = @import(\"graph_bindings.zig\");",
    "const std = @import(\"std\");",
    "",
    "pub const ctx = @import(\"meteorite_ctx\").ctx;",
    "",
    "pub const max_request_arena_bytes = " .. tostring(max_arena) .. ";",
    "pub const max_uri_bytes = " .. tostring(max_uri) .. ";",
    "pub const max_path_bytes = " .. tostring(max_path) .. ";",
    "pub const max_query_bytes = " .. tostring(max_query) .. ";",
    "pub const max_query_pairs = " .. tostring(max_query_pairs) .. ";",
    "pub const max_path_segments = " .. tostring(max_path_segments) .. ";",
    "pub const Method = enum { GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS, OTHER, ALL };",
    "pub const Segment = union(enum) { literal: []const u8, param: []const u8, catch_all_param: []const u8, wildcard };",
    "pub const ZigSymbolHandler = struct { id: bindings.HandlerId, symbol: []const u8 };",
    "pub const ZigFileHandler = struct { id: []const u8, path: []const u8, decl: []const u8 = \"handle\" };",
    "pub const LuaArgMode = enum { request_table, lazy_context, direct_params, no_args };",
    "pub const LuaFileHandler = struct { id: []const u8, path: []const u8, nparams: u8 = 1, arg_mode: LuaArgMode = .request_table };",
    "pub const InlineLuaHandler = struct { id: []const u8, chunk_path: []const u8, source_file: []const u8, source_line: u32, source_column: u32, nparams: u8 = 1, arg_mode: LuaArgMode = .request_table };",
    "pub const FileHandler = struct { artifact_path: []const u8, content_type: []const u8, content_length: u64, etag: []const u8, cache_control: []const u8, only_accept: ?[]const u8 = null };",
    "pub const StaticAsset = struct { request_path: []const u8, artifact_path: []const u8, content_type: []const u8, content_length: u64, etag: []const u8, cache_control: []const u8, compressed_br_path: ?[]const u8 = null, compressed_br_length: u64 = 0, compressed_br_etag: ?[]const u8 = null, compressed_gzip_path: ?[]const u8 = null, compressed_gzip_length: u64 = 0, compressed_gzip_etag: ?[]const u8 = null };",
    "pub const DirHandler = struct { mount_root: []const u8, param_name: []const u8, manifest: []const StaticAsset, cache_control: []const u8, immutable: bool = false };",
    "pub const Handler = union(enum) { zig_symbol: ZigSymbolHandler, zig_file: ZigFileHandler, lua_file: LuaFileHandler, inline_lua: InlineLuaHandler, file: FileHandler, dir: DirHandler };",
    "pub const StageKind = enum { transform, handle, hook };",
    "pub const HookPhase = enum { pre_tree, post_match, pre_handler, post_handler, observe, @\"error\" };",
    "pub const StageStrat = enum { inline_lua, lua, zig, rust };",
    "pub const PipelineStage = struct { id: []const u8 = \"\", kind: StageKind = .handle, phase: HookPhase = .pre_handler, strat: StageStrat = .inline_lua, path: []const u8 = \"\", symbol: []const u8 = \"\", may_short_circuit: bool = true, owner: []const u8 = \"\" };",
    "pub const ExecutionClass = enum { default, lua, blocking_io, cpu };",
    "pub const RouteRuntime = struct { requires_lua: bool = false, requires_http: bool = false, requires_auth: bool = false, requires_zig_capability: bool = false, execution_class: ExecutionClass = .default };",
    "pub const RouteExecution = struct { class: ExecutionClass = .default, may_block: bool = false, requires_lua: bool = false, requires_worker_pool: bool = false };",
    "pub const CapabilityRef = union(enum) { http: []const u8, auth: []const u8, zig: []const u8, lua: []const u8, worker: []const u8 };",
    "pub const WorkerStrategy = enum { auto, single_thread, io_plus_workers, per_core, pinned_appliance };",
    "pub const LuaStateStrategy = enum { single_locked, per_worker };",
    "pub const ThreadCount = union(enum) { auto, fixed: u16 };",
    "pub const RuntimeWorkers = struct { strategy: WorkerStrategy = .auto, io_threads: ThreadCount = .auto, worker_threads: ThreadCount = .auto, lua_state: LuaStateStrategy = .single_locked };",
    "pub const runtime_workers = RuntimeWorkers{};",
    "pub const RouteMemory = struct { profile_name: []const u8, request_arena_bytes: usize, max_body_bytes: usize, max_uri_bytes: usize, max_path_bytes: usize, max_query_bytes: usize, max_query_pairs: usize, max_path_segments: usize, max_response_bytes: usize, max_capability_response_bytes: usize, lua_heap_bytes: usize, estimated_peak_bytes: usize };",
    "pub const ParamKind = enum { string, slug, u64, i32, uuid, hex, email, token, bool, pattern };",
    "pub const ParamSpec = struct { name: []const u8, kind: ParamKind = .string, max_len: usize = 0, exact_len: usize = 0, optional: bool = false, pattern: ?PatternId = null };",
    "pub const ValidationSpec = struct { headers: []const ParamSpec = &.{}, cookies: []const ParamSpec = &.{}, json_body: []const ParamSpec = &.{}, form_body: []const ParamSpec = &.{} };",
    "pub const ScopeRef = struct { id: []const u8, path_prefix: []const u8 };",
    "pub const ScopeContextRef = struct { key: []const u8, value: []const u8 };",
    "pub const RouteScope = struct { id: []const u8 = \"root\", parent: []const u8 = \"\", path_prefix: []const u8 = \"\", chain: []const ScopeRef = &.{}, plugins: []const []const u8 = &.{}, context: []const ScopeContextRef = &.{} };",
    "pub const PluginHandler = union(enum) { inline_lua: InlineLuaHandler, lua_file: LuaFileHandler, zig_symbol: ZigSymbolHandler, none };",
    "pub const PluginDescriptor = struct { id: []const u8, kind: []const u8, handler: PluginHandler = .none };",
    "pub const MessageProjection = struct { name: []const u8, pattern: []const u8, slash_alias: []const u8 = \"\", source: []const u8 = \"inferred\", params: []const []const u8 = &.{} };",
    "pub const HttpProjection = struct { method: Method, path: []const u8 };",
    "pub const MultipartSpec = struct { enabled: bool = false, max_parts: u32 = 0, max_field_bytes: usize = 0, max_file_bytes: u64 = 0, max_body_bytes: u64 = 0, temp_dir: []const u8 = \"\" };",
    "pub const WebSocketSpec = struct { enabled: bool = false, max_message_bytes: usize = 1048576, max_frame_bytes: usize = 1048576, ping_interval_ms: u32 = 25000, idle_timeout_ms: u32 = 60000, send_timeout_ms: u32 = 10000, max_connections: u32 = 1024 };",
    "pub const TaskKind = enum { start, stop, timer, task, ws_client };",
    "pub const TaskHandler = union(enum) { inline_lua: InlineLuaHandler, lua_file: LuaFileHandler };",
    "pub const TaskDescriptor = struct { id: []const u8, kind: TaskKind, name: []const u8 = \"\", handler: TaskHandler, delay_ms: u32 = 0, interval_ms: u32 = 0, data: []const u8 = \"\", websocket: WebSocketSpec = .{}, connect_timeout_ms: u32 = 10000 };",
    "pub const Route = struct { id: []const u8, canonical_id: []const u8 = \"\", method: Method, raw_path: []const u8, http: HttpProjection, message: MessageProjection, path: []const Segment, params: []const ParamSpec, query: []const ParamSpec, validation: ValidationSpec = .{}, memory: RouteMemory, max_body_bytes: usize, request_arena_bytes: usize, handler: Handler, pipeline: []const PipelineStage = &.{}, runtime: RouteRuntime = .{}, execution: RouteExecution = .{}, capabilities: []const CapabilityRef = &.{}, scope: RouteScope = .{}, websocket: WebSocketSpec = .{}, multipart: MultipartSpec = .{} };",
    "",
  }
  graph_patterns.emit_pattern_tables(graph, lines, output)

  graph_capabilities.emit(graph, lines)

  graph_routes.emit_route_modules(graph, output)
  for _, route in ipairs(graph_nodes(graph)) do
    lines[#lines + 1] = "const " .. graph_routes.route_module_name(route) .. " = @import(\"routes/" .. graph_routes.route_module_name(route) .. ".zig\");"
  end
  lines[#lines + 1] = ""

  -- Embed OpenAPI spec if available
  lines[#lines + 1] = "pub const openapi_spec = @embedFile(\"openapi.json\");"
  lines[#lines + 1] = ""

  if #graph.plugins > 0 then
    lines[#lines + 1] = "pub const plugins = [_]PluginDescriptor{"
    for _, plugin in ipairs(graph.plugins) do
      lines[#lines + 1] = "    .{ .id = " .. helpers.zig_string(plugin.id) .. ", .kind = " .. helpers.zig_string(plugin.kind) .. ", .handler = " .. graph_routes.plugin_handler_zig(plugin) .. " },"
    end
    lines[#lines + 1] = "};"
  else
    lines[#lines + 1] = "pub const plugins = [_]PluginDescriptor{};"
  end
  lines[#lines + 1] = ""
  -- Start-up/shutdown hooks, timers, tasks and WebSocket clients (docs/lifecycle.md).
  lines[#lines + 1] = "pub const tasks = [_]TaskDescriptor{"
  for _, task in ipairs(graph.tasks or {}) do
    local fields = {
      ".id = " .. helpers.zig_string(task.id),
      ".kind = ." .. task.kind,
      ".name = " .. helpers.zig_string(task.name or ""),
      ".handler = " .. graph_routes.plugin_handler_zig(task),
      ".delay_ms = " .. tostring(math.floor(task.delay_ms or 0)),
      ".interval_ms = " .. tostring(math.floor(task.interval_ms or 0)),
      ".data = " .. helpers.zig_string(task.data or ""),
    }
    if task.websocket then
      local w = task.websocket
      fields[#fields + 1] = ".websocket = .{ .enabled = true, .max_message_bytes = " .. tostring(w.max_message_bytes)
        .. ", .max_frame_bytes = " .. tostring(w.max_frame_bytes)
        .. ", .ping_interval_ms = " .. tostring(w.ping_interval_ms)
        .. ", .idle_timeout_ms = " .. tostring(w.idle_timeout_ms)
        .. ", .send_timeout_ms = " .. tostring(w.send_timeout_ms)
        .. ", .max_connections = " .. tostring(w.max_connections) .. " }"
      fields[#fields + 1] = ".connect_timeout_ms = " .. tostring(math.floor(task.connect_timeout_ms or 10000))
    end
    lines[#lines + 1] = "    .{ " .. table.concat(fields, ", ") .. " },"
  end
  lines[#lines + 1] = "};"
  lines[#lines + 1] = ""
  lines[#lines + 1] = "pub fn pluginById(comptime id: []const u8) ?PluginDescriptor {"
  lines[#lines + 1] = "    inline for (plugins) |p| { if (std.mem.eql(u8, p.id, id)) return p; }"
  lines[#lines + 1] = "    return null;"
  lines[#lines + 1] = "}"
  lines[#lines + 1] = ""
  -- Each entry is evaluated at compile time; Zig's default branch quota
  -- (1000) fails a graph with more than about a thousand routes.
  local function route_table(name, entries)
    lines[#lines + 1] = "pub const " .. name .. " = blk: {"
    lines[#lines + 1] = "    @setEvalBranchQuota(" .. tostring(1000 + #entries * 64) .. ");"
    lines[#lines + 1] = "    break :blk [_]Route{"
    for _, route in ipairs(entries) do
      lines[#lines + 1] = "        " .. graph_routes.route_module_name(route) .. ".route(@This()),"
    end
    lines[#lines + 1] = "    };"
    lines[#lines + 1] = "};"
  end
  route_table("routes", graph.routes)
  lines[#lines + 1] = ""
  route_table("messages", graph.messages or {})
  lines[#lines + 1] = ""
  local method_buckets = { GET = {}, HEAD = {}, POST = {}, PUT = {}, PATCH = {}, DELETE = {}, OPTIONS = {}, OTHER = {}, ALL = {} }
  for i, route in ipairs(graph.routes) do method_buckets[route.method][#method_buckets[route.method] + 1] = i - 1 end
  local explicit_head = {}
  for _, route in ipairs(graph.routes) do
    if route.method == "HEAD" then explicit_head[route.raw_path] = true end
  end
  for i, route in ipairs(graph.routes) do
    if route.method == "GET" and not explicit_head[route.raw_path] then
      method_buckets.HEAD[#method_buckets.HEAD + 1] = i - 1
    end
  end
  local method_names = { "GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS", "OTHER", "ALL" }
  for _, method in ipairs(method_names) do
    lines[#lines + 1] = "pub const " .. method:lower() .. "_routes = [_]Route{"
    for _, route_index in ipairs(method_buckets[method]) do
      lines[#lines + 1] = "    routes[" .. tostring(route_index) .. "],"
    end
    lines[#lines + 1] = "};"
  end
  lines[#lines + 1] = ""
  graph_zig.emit_embedded_lua(graph, lines, os.getenv("METEORITE_EMBED_LUA") == "1")
  local variant_flavor = graph.lua_variant_flavor
  if variant_flavor then
    -- Read by zig/bridge/lua_bindings.zig: installs moonstone.variants'
    -- searcher for this flavor in development servers.
    lines[#lines + 1] = "pub const lua_variant_flavor = .{ .id = " .. helpers.zig_string(variant_flavor.id)
      .. ", .family = " .. helpers.zig_string(variant_flavor.family)
      .. ", .level = " .. tostring(math.floor(tonumber(variant_flavor.level) or 0))
      .. ", .os = " .. helpers.zig_string(variant_flavor.os)
      .. ", .arch = " .. helpers.zig_string(variant_flavor.arch) .. " };"
    lines[#lines + 1] = ""
  end
  helpers.write_file(output .. "/graph.zig", table.concat(lines, "\n"))
end

return graph_zig
