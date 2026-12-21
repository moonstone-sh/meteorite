const std = @import("std");

pub const NativeModule = struct {
    name: []const u8,
    module: *std.Build.Module,
};

pub const NativeOptions = struct {
    modules: []const NativeModule = &.{},
    libraries: []const *std.Build.Step.Compile = &.{},
    system_libraries: []const []const u8 = &.{},
    include_paths: []const []const u8 = &.{},
    c_sources: []const []const u8 = &.{},
    c_flags: []const []const u8 = &.{},
};

pub const Options = struct {
    meteorite_root: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    mode: []const u8 = "release-static",
    project_root: []const u8 = ".",
    meteorite_cli: ?[]const u8 = null,
    graph_input: []const u8 = "src/main.lua",
    graph_output: []const u8 = ".meteorite/graph/current",
    lua_root: []const u8 = ".moonstone/env/libexec/lua",
    hybrid_profile: []const u8 = "default",
    backend: []const u8 = "fast_http",
    /// threaded_probe, pool or event_loop. Null: the backend's default,
    /// `event_loop` for ipc_unixsocket_http (measured in
    /// docs/ipc-unix-socket.md), `threaded_probe` for fast_http.
    fast_http_strategy: ?[]const u8 = null,
    fast_http_workers: u16 = 0,
    fast_http_queue: u16 = 1024,
    /// std_http: how long a read waits for the client (0: forever).
    std_http_timeout_ms: u32 = 10000,
    /// fast_http, ipc_unixsocket_http, ipc_unixsocket: a started request head
    /// or frame must arrive within this; each body read waits at most this
    /// long (0: no limit). zig/backends/read_timeout.zig.
    fast_http_read_timeout_ms: u32 = 10000,
    /// The same backends: a connection with no request under way is closed
    /// after this (0: never).
    fast_http_idle_timeout_ms: u32 = 5000,
    benchmark_instrumentation: bool = false,
    unix_socket_path: []const u8 = "/tmp/meteorite.sock",
    unix_socket_mode: []const u8 = "0660",
    unix_socket_unlink_stale: bool = true,
    require_peer_credentials: bool = false,
    peer_allow_uid: []const u8 = "",
    peer_allow_gid: []const u8 = "",
    router_dispatch: []const u8 = "method_buckets",
    dev_events_path: []const u8 = "",
    /// Compile the Lua files the server loads at run time (lifted inline
    /// handlers, `m.lua` files, plugins, lifecycle tasks) into the binary, so
    /// it runs from any working directory (docs/EMBEDDED_LUA.md). Edits then
    /// need a rebuild: no hot reload of those files.
    embed_lua: bool = false,
    native: NativeOptions = .{},
};

/// What a backend is (transport, wire protocol, capabilities). The values
/// live in backends/backends.zon, which src/core/backends.lua reads too.
pub const BackendFacts = struct {
    transport: []const u8,
    protocol: []const u8,
    http_headers: bool,
    cookies: bool,
    cors: bool,
    redirects: bool,
    ipc_metadata: bool,
    peer_credentials: bool,
    static_files: bool,
};

pub const backend_facts: struct {
    std_http: BackendFacts,
    fast_http: BackendFacts,
    ipc_unixsocket_http: BackendFacts,
    ipc_unixsocket: BackendFacts,
} = @import("backends/backends.zon");

/// The facts of a backend by name, or null for an unknown one.
pub fn backendFacts(name: []const u8) ?BackendFacts {
    inline for (@typeInfo(@TypeOf(backend_facts)).@"struct".fields) |field| {
        if (std.mem.eql(u8, name, field.name)) return @field(backend_facts, field.name);
    }
    return null;
}

/// The fast_http strategy a backend gets without -Dfast-http-strategy.
pub fn defaultStrategy(backend: []const u8) []const u8 {
    return if (std.mem.eql(u8, backend, "ipc_unixsocket_http")) "event_loop" else "threaded_probe";
}

test defaultStrategy {
    try std.testing.expectEqualStrings("event_loop", defaultStrategy("ipc_unixsocket_http"));
    try std.testing.expectEqualStrings("threaded_probe", defaultStrategy("fast_http"));
}

pub const Service = struct {
    executable: *std.Build.Step.Compile,
    install_step: *std.Build.Step,
    run_step: *std.Build.Step,
};

fn join(b: *std.Build, parts: []const []const u8) []const u8 {
    return std.fs.path.join(b.allocator, parts) catch @panic("OOM");
}

fn projectPath(b: *std.Build, project_root: []const u8, value: []const u8) []const u8 {
    if (std.fs.path.isAbsolute(value)) return value;
    return join(b, &.{ project_root, value });
}

fn cwdPath(path: []const u8) std.Build.LazyPath {
    return .{ .cwd_relative = path };
}

fn meteoritePath(b: *std.Build, meteorite_root: []const u8, relative_path: []const u8) std.Build.LazyPath {
    return cwdPath(join(b, &.{ meteorite_root, relative_path }));
}

fn cwdFileExists(b: *std.Build, path: []const u8) bool {
    std.Io.Dir.cwd().access(b.graph.io, path, .{}) catch return false;
    return true;
}

fn readSmallFile(b: *std.Build, path: []const u8) ?[]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(
        b.graph.io,
        path,
        b.allocator,
        .limited(1024 * 1024),
    ) catch null;
}

/// Moonstone flavor id (`lua54-aarch64-macos`, `luajit-x86_64-linux`) of the
/// Lua linked from `project_lua_root` for `target`, or null when the headers
/// do not say which Lua it is.
fn luaFlavorId(b: *std.Build, project_lua_root: []const u8, lua_root: []const u8, target: std.Build.ResolvedTarget) ?[]const u8 {
    const os_name = @tagName(target.result.os.tag);
    const arch_name = @tagName(target.result.cpu.arch);
    if (std.mem.indexOf(u8, lua_root, "luajit") != null) {
        return std.fmt.allocPrint(b.allocator, "luajit-{s}-{s}", .{ arch_name, os_name }) catch @panic("OOM");
    }
    const header = readSmallFile(b, join(b, &.{ project_lua_root, "include", "lua.h" })) orelse return null;
    const marker = "#define LUA_VERSION_NUM";
    const at = std.mem.indexOf(u8, header, marker) orelse return null;
    const rest = std.mem.trimStart(u8, header[at + marker.len ..], " \t");
    var end: usize = 0;
    while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
    const num = std.fmt.parseInt(u32, rest[0..end], 10) catch return null;
    if (num < 501 or num > 509) return null;
    return std.fmt.allocPrint(b.allocator, "lua{d}{d}-{s}-{s}", .{ num / 100, num % 100, arch_name, os_name }) catch @panic("OOM");
}

fn configureNativeModule(b: *std.Build, module: *std.Build.Module, native: NativeOptions, project_root: []const u8) void {
    for (native.modules) |entry| module.addImport(entry.name, entry.module);
    for (native.include_paths) |include_path| {
        module.addIncludePath(cwdPath(projectPath(b, project_root, include_path)));
    }
}

fn addZigFileImports(b: *std.Build, graph_module: *std.Build.Module, graph_output: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, native: NativeOptions, project_root: []const u8) void {
    const manifest_path = join(b, &.{ graph_output, "zig-files.tsv" });
    const manifest = readSmallFile(b, manifest_path) orelse return;
    defer b.allocator.free(manifest);
    var lines = std.mem.splitScalar(u8, manifest, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        const name = line[0..tab];
        const path = line[tab + 1 ..];
        if (name.len == 0 or path.len == 0) continue;
        const module = b.createModule(.{
            .root_source_file = cwdPath(path),
            .target = target,
            .optimize = optimize,
        });
        module.addImport("meteorite_graph", graph_module);
        configureNativeModule(b, module, native, project_root);
        graph_module.addImport(name, module);
    }
}

pub fn addService(b: *std.Build, options: Options) Service {
    const target = options.target;
    const mode = options.mode;
    const project_root = options.project_root;
    const meteorite_root = options.meteorite_root;
    const graph_input = options.graph_input;
    const graph_output = options.graph_output;
    const lua_root = options.lua_root;
    const hybrid_profile = options.hybrid_profile;
    const backend = options.backend;
    const fast_http_strategy = options.fast_http_strategy orelse defaultStrategy(backend);
    const fast_http_workers = options.fast_http_workers;
    const fast_http_queue = options.fast_http_queue;
    const benchmark_instrumentation = options.benchmark_instrumentation;
    const unix_socket_path = options.unix_socket_path;
    const unix_socket_mode = options.unix_socket_mode;
    const unix_socket_unlink_stale = options.unix_socket_unlink_stale;
    const require_peer_credentials = options.require_peer_credentials;
    const peer_allow_uid = options.peer_allow_uid;
    const peer_allow_gid = options.peer_allow_gid;
    const router_dispatch = options.router_dispatch;
    const dev_events_path = options.dev_events_path;
    const facts = backendFacts(backend) orelse
        std.debug.panic("unsupported -Dbackend={s}; expected ipc_unixsocket, ipc_unixsocket_http, std_http, or fast_http", .{backend});
    if (!std.mem.eql(u8, fast_http_strategy, "threaded_probe") and !std.mem.eql(u8, fast_http_strategy, "pool") and !std.mem.eql(u8, fast_http_strategy, "event_loop")) {
        std.debug.panic("unsupported -Dfast-http-strategy={s}; expected threaded_probe, pool or event_loop", .{fast_http_strategy});
    }
    if (!std.mem.eql(u8, router_dispatch, "method_buckets") and !std.mem.eql(u8, router_dispatch, "static_fast_path") and !std.mem.eql(u8, router_dispatch, "param_matchers") and !std.mem.eql(u8, router_dispatch, "legacy_scan")) {
        std.debug.panic("unsupported -Drouter-dispatch={s}; expected method_buckets, static_fast_path, param_matchers, or legacy_scan", .{router_dispatch});
    }
    // Meteorite release modes must be compiled with Zig release optimization.
    const optimize: std.builtin.OptimizeMode = if (std.mem.startsWith(u8, mode, "release-"))
        .ReleaseFast
    else
        options.optimize;
    const lua_runtime = !std.mem.eql(u8, mode, "release-static");
    const lua_state_strategy = if (lua_runtime and std.mem.eql(u8, hybrid_profile, "optimized")) "per_thread_cached_refs" else if (lua_runtime and std.mem.eql(u8, hybrid_profile, "single_owner")) "single_owner_locked" else if (lua_runtime) "per_request_state" else "none";
    const project_graph_input = projectPath(b, project_root, graph_input);
    const project_graph_output = projectPath(b, project_root, graph_output);
    const project_lua_root = projectPath(b, project_root, lua_root);
    const default_meteorite_cli = if (cwdFileExists(b, join(b, &.{ meteorite_root, "cli/main.lua" })))
        join(b, &.{ meteorite_root, "cli/main.lua" })
    else if (cwdFileExists(b, join(b, &.{ meteorite_root, "src/cli/main.lua" })))
        join(b, &.{ meteorite_root, "src/cli/main.lua" })
    else
        null;
    const meteorite_cli = options.meteorite_cli orelse default_meteorite_cli;

    // A consumer's Lua runtime is for its application graph, not for the
    // Meteorite CLI itself. Invoke the declared development tool so Moonstone
    // selects Meteorite's own scoped runtime and tool dependencies (clingy,
    // etc.). An explicit CLI path remains available for standalone/custom
    // embedding callers that deliberately manage that environment themselves.
    const graph_step = if (meteorite_cli) |cli|
        b.addSystemCommand(&.{ join(b, &.{ project_root, if (@import("builtin").os.tag == .windows) ".moonstone/env/bin/lua.exe" else ".moonstone/env/bin/lua" }), cli, "graph", project_graph_input, project_graph_output, mode, backend })
    else
        b.addSystemCommand(&.{ "moon", "exec", "--dev", "meteorite", "graph", graph_input, graph_output, mode, backend });
    if (options.embed_lua) graph_step.setEnvironmentVariable("METEORITE_EMBED_LUA", "1");
    // The graph step picks flavor-tagged Lua handler files
    // (`handler@lua54.lua`) for the Lua this server embeds. Only the build
    // knows that flavor: the language of the archive it links and the
    // -Dtarget os/arch. See docs/LUA_FLAVORS.md.
    if (lua_runtime) {
        if (luaFlavorId(b, project_lua_root, lua_root, target)) |flavor_id| {
            graph_step.setEnvironmentVariable("METEORITE_LUA_FLAVOR", flavor_id);
        }
    }

    // Generated build metadata so the server can report exactly what was compiled.
    const build_info_content = std.fmt.allocPrint(b.allocator,
        \\const builtin = @import("builtin");
        \\
        \\pub const meteorite_mode = "{s}";
        \\pub const backend = "{s}";
        \\pub const transport = "{s}";
        \\pub const protocol = "{s}";
        \\pub const fast_http_strategy = "{s}";
        \\pub const fast_http_workers = {};
        \\pub const fast_http_queue = {};
        \\pub const std_http_timeout_ms = {};
        \\pub const fast_http_read_timeout_ms = {};
        \\pub const fast_http_idle_timeout_ms = {};
        \\pub const unix_socket_path = "{f}";
        \\pub const unix_socket_mode = "{s}";
        \\pub const unix_socket_unlink_stale = {};
        \\pub const require_peer_credentials = {};
        \\pub const peer_allow_uid = "{s}";
        \\pub const peer_allow_gid = "{s}";
        \\pub const capability_http_headers = {};
        \\pub const capability_cookies = {};
        \\pub const capability_cors = {};
        \\pub const capability_redirects = {};
        \\pub const capability_ipc_metadata = {};
        \\pub const capability_peer_credentials = {} and (builtin.os.tag == .linux or builtin.os.tag == .macos or (builtin.os.tag == .windows and {}));
        \\pub const capability_static_files = {};
        \\pub const lua_runtime = {};
        \\pub const hybrid_profile = "{s}";
        \\pub const lua_state_strategy = "{s}";
        \\pub const router_dispatch = "{s}";
        \\pub const dev_events_path = "{f}";
        \\
        \\pub const zig_optimize = @tagName(builtin.mode);
        \\pub const cpu_arch = @tagName(builtin.cpu.arch);
        \\pub const os_tag = @tagName(builtin.os.tag);
        \\pub const abi = @tagName(builtin.abi);
        \\pub const target = cpu_arch ++ "-" ++ os_tag ++ "-" ++ abi;
        \\
    , .{
        mode,
        backend,
        facts.transport,
        facts.protocol,
        fast_http_strategy,
        fast_http_workers,
        fast_http_queue,
        options.std_http_timeout_ms,
        options.fast_http_read_timeout_ms,
        options.fast_http_idle_timeout_ms,
        // Escaped: a Windows pipe path has backslashes.
        std.zig.fmtString(unix_socket_path),
        unix_socket_mode,
        unix_socket_unlink_stale,
        require_peer_credentials,
        peer_allow_uid,
        peer_allow_gid,
        facts.http_headers,
        facts.cookies,
        facts.cors,
        facts.redirects,
        facts.ipc_metadata,
        facts.peer_credentials,
        // Windows: fast_http's named pipe (zig/backends/windows_pipe.zig)
        // reports peers; ipc_unixsocket has no Windows listener.
        std.mem.eql(u8, backend, "fast_http") or std.mem.eql(u8, backend, "ipc_unixsocket_http"),
        facts.static_files,
        lua_runtime,
        hybrid_profile,
        lua_state_strategy,
        router_dispatch,
        std.zig.fmtString(dev_events_path),
    }) catch @panic("OOM");
    const write_build_info = b.addWriteFiles();
    const build_info_file = write_build_info.add("build_info.zig", build_info_content);
    graph_step.step.dependOn(&write_build_info.step);

    const pattern_module = b.createModule(.{
        .root_source_file = meteoritePath(b, meteorite_root, "zig/pattern.zig"),
        .target = target,
        .optimize = optimize,
    });
    const build_info_module = b.createModule(.{
        .root_source_file = build_info_file,
        .target = target,
        .optimize = optimize,
    });
    const ctx_module = b.createModule(.{
        .root_source_file = cwdPath(join(b, &.{ project_graph_output, "ctx.zig" })),
        .target = target,
        .optimize = optimize,
    });
    const project_handlers = join(b, &.{ project_root, "zig/handlers.zig" });
    const handlers_module = b.createModule(.{
        .root_source_file = if (cwdFileExists(b, project_handlers)) cwdPath(project_handlers) else meteoritePath(b, meteorite_root, "zig/empty_handlers.zig"),
        .target = target,
        .optimize = optimize,
    });
    handlers_module.addImport("meteorite_build_info", build_info_module);
    configureNativeModule(b, handlers_module, options.native, project_root);
    const project_validators = join(b, &.{ project_root, "zig/validators.zig" });
    const validators_module = b.createModule(.{
        .root_source_file = if (cwdFileExists(b, project_validators)) cwdPath(project_validators) else meteoritePath(b, meteorite_root, "zig/empty_validators.zig"),
        .target = target,
        .optimize = optimize,
    });
    configureNativeModule(b, validators_module, options.native, project_root);
    const protocol_module = b.createModule(.{
        .root_source_file = meteoritePath(b, meteorite_root, "zig/backends/protocol.zig"),
        .target = target,
        .optimize = optimize,
    });
    ctx_module.addImport("meteorite_protocol", protocol_module);
    const http_date_module = b.createModule(.{
        .root_source_file = meteoritePath(b, meteorite_root, "zig/server/http_date.zig"),
        .target = target,
        .optimize = optimize,
    });
    const signals_module = b.createModule(.{
        .root_source_file = meteoritePath(b, meteorite_root, "zig/server/signals.zig"),
        .target = target,
        .optimize = optimize,
    });
    const cached_time_module = b.createModule(.{
        .root_source_file = meteoritePath(b, meteorite_root, "zig/server/cached_time.zig"),
        .target = target,
        .optimize = optimize,
    });
    const c_imports_module = b.createModule(.{
        .root_source_file = meteoritePath(b, meteorite_root, "zig/bridge/c_imports.zig"),
        .target = target,
        .optimize = optimize,
    });
    const bridge_stats_module = b.createModule(.{
        .root_source_file = meteoritePath(b, meteorite_root, "zig/bridge/lua_stats.zig"),
        .target = target,
        .optimize = optimize,
    });
    const bridge_bench_stats_module = b.createModule(.{
        .root_source_file = meteoritePath(b, meteorite_root, if (benchmark_instrumentation) "zig/bridge/lua_bench_stats.zig" else "zig/bridge/lua_bench_stats_stub.zig"),
        .target = target,
        .optimize = optimize,
    });
    const bridge_vtable_module = b.createModule(.{
        .root_source_file = meteoritePath(b, meteorite_root, "zig/bridge/lua_vtable.zig"),
        .target = target,
        .optimize = optimize,
    });
    bridge_vtable_module.addImport("meteorite_protocol", protocol_module);
    const bridge_json_module = b.createModule(.{
        .root_source_file = meteoritePath(b, meteorite_root, "zig/bridge/lua_json.zig"),
        .target = target,
        .optimize = optimize,
    });
    bridge_json_module.addImport("c_imports", c_imports_module);
    const bridge_http_module = b.createModule(.{
        .root_source_file = meteoritePath(b, meteorite_root, "zig/bridge/lua_http.zig"),
        .target = target,
        .optimize = optimize,
    });
    bridge_http_module.addImport("bridge/lua_vtable", bridge_vtable_module);
    bridge_http_module.addImport("bridge/lua_json", bridge_json_module);
    const meteorite_module = b.createModule(.{
        .root_source_file = meteoritePath(b, meteorite_root, "zig/meteorite.zig"),
        .target = target,
        .optimize = optimize,
    });
    meteorite_module.addImport("build_options", build_info_module);
    meteorite_module.addImport("meteorite_protocol", protocol_module);
    meteorite_module.addImport("server/cached_time.zig", cached_time_module);
    meteorite_module.addImport("server/signals", signals_module);
    meteorite_module.addImport("server/http_date", http_date_module);
    meteorite_module.addImport("bridge/lua_bench_stats", bridge_bench_stats_module);

    const server_validators_module = b.createModule(.{
        .root_source_file = meteoritePath(b, meteorite_root, "zig/server/validators.zig"),
        .target = target,
        .optimize = optimize,
    });
    const server_static_module = b.createModule(.{
        .root_source_file = meteoritePath(b, meteorite_root, "zig/server/static_files.zig"),
        .target = target,
        .optimize = optimize,
    });
    const server_limits_module = b.createModule(.{
        .root_source_file = meteoritePath(b, meteorite_root, "zig/server/request_limits.zig"),
        .target = target,
        .optimize = optimize,
    });
    meteorite_module.addImport("server/validators", server_validators_module);
    meteorite_module.addImport("server/static_files", server_static_module);
    meteorite_module.addImport("server/request_limits", server_limits_module);
    const bridge_module = b.createModule(.{
        .root_source_file = meteoritePath(b, meteorite_root, "zig/bridge.zig"),
        .target = target,
        .optimize = optimize,
    });

    if (lua_runtime) {
        bridge_module.addIncludePath(cwdPath(join(b, &.{ project_lua_root, "include" })));
        // Moonstone names the LuaJIT archive libluajit-5.1.a while PUC Lua
        // is liblua.a. Link the project's archive BY PATH: `-llua` searches
        // system directories too and silently picked up a Homebrew
        // liblua.5.5.dylib, so a server compiled against the project's 5.4
        // headers ran on a different Lua and native modules (cjson) crashed.
        // A missing archive is now a build error instead of a fallback.
        const is_luajit = std.mem.indexOf(u8, lua_root, "luajit") != null;
        if (is_luajit) {
            bridge_module.addIncludePath(cwdPath(join(b, &.{ project_lua_root, "include", "luajit-2.1" })));
        }
        bridge_module.addObjectFile(cwdPath(join(b, &.{ project_lua_root, "lib", if (is_luajit) "libluajit-5.1.a" else "liblua.a" })));
        if (target.result.os.tag != .windows) bridge_module.linkSystemLibrary("m", .{});
    }

    const graph_module = b.createModule(.{
        .root_source_file = cwdPath(join(b, &.{ project_graph_output, "graph.zig" })),
        .target = target,
        .optimize = optimize,
    });
    graph_module.addImport("meteorite_ctx", ctx_module);
    configureNativeModule(b, graph_module, options.native, project_root);

    const bridge_bindings_module = b.createModule(.{
        .root_source_file = meteoritePath(b, meteorite_root, "zig/bridge/lua_bindings.zig"),
        .target = target,
        .optimize = optimize,
    });
    bridge_bindings_module.addImport("meteorite_graph", graph_module);
    bridge_bindings_module.addImport("meteorite_protocol", protocol_module);
    bridge_bindings_module.addImport("c_imports", c_imports_module);
    bridge_bindings_module.addImport("bridge/lua_stats", bridge_stats_module);
    bridge_bindings_module.addImport("bridge/lua_vtable", bridge_vtable_module);
    bridge_bindings_module.addImport("bridge/lua_json", bridge_json_module);
    bridge_bindings_module.addImport("bridge/lua_http", bridge_http_module);
    graph_module.addImport("meteorite_pattern", pattern_module);
    graph_module.addImport("meteorite_handlers", handlers_module);
    graph_module.addImport("meteorite_validators", validators_module);
    addZigFileImports(b, graph_module, project_graph_output, target, optimize, options.native, project_root);
    handlers_module.addImport("meteorite_graph", ctx_module);
    handlers_module.addImport("bridge/lua_bench_stats", bridge_bench_stats_module);
    bridge_module.addImport("meteorite_graph", graph_module);
    bridge_module.addImport("meteorite_protocol", protocol_module);
    bridge_module.addImport("server/http_date", http_date_module);
    bridge_module.addImport("bridge/lua_stats", bridge_stats_module);
    bridge_module.addImport("bridge/lua_bench_stats", bridge_bench_stats_module);
    bridge_module.addImport("bridge/lua_vtable", bridge_vtable_module);
    bridge_module.addImport("bridge/lua_json", bridge_json_module);
    bridge_module.addImport("bridge/lua_http", bridge_http_module);
    bridge_module.addImport("bridge/lua_bindings", bridge_bindings_module);
    bridge_module.addImport("bridge/c_imports", c_imports_module);

    const listen_config_module = b.createModule(.{
        .root_source_file = cwdPath(join(b, &.{ project_graph_output, "listen_config.zig" })),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "server",
        .root_module = b.createModule(.{
            .root_source_file = meteoritePath(b, meteorite_root, "zig/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "meteorite_graph", .module = graph_module },
                .{ .name = "meteorite.zig", .module = meteorite_module },
                .{ .name = "bridge.zig", .module = bridge_module },
                .{ .name = "build_options", .module = build_info_module },
                .{ .name = "meteorite_pattern", .module = pattern_module },
                .{ .name = "listen_config", .module = listen_config_module },
            },
        }),
    });
    if (target.result.os.tag == .windows) exe.root_module.link_libc = true;
    for (options.native.libraries) |library| exe.root_module.linkLibrary(library);
    for (options.native.system_libraries) |library_name| exe.root_module.linkSystemLibrary(library_name, .{});
    if (options.native.c_sources.len > 0) {
        exe.root_module.addCSourceFiles(.{
            .root = cwdPath(project_root),
            .files = options.native.c_sources,
            .flags = options.native.c_flags,
        });
    }
    for (options.native.include_paths) |include_path| {
        exe.root_module.addIncludePath(cwdPath(projectPath(b, project_root, include_path)));
    }
    exe.rdynamic = lua_runtime;
    if (lua_runtime) exe.link_gc_sections = false;
    exe.step.dependOn(&graph_step.step);

    const output = if (b.args) |args|
        (if (args.len > 0) args[0] else if (target.result.os.tag == .windows) "dist/server.exe" else "dist/server")
    else if (target.result.os.tag == .windows) "dist/server.exe" else "dist/server";
    const install_server = @import("install_service.zig").create(b, exe.getEmittedBin(), output, join(b, &.{ graph_output, "static" }));

    const install_step = b.step("install-server", "Build the Meteorite HTTP server into dist/server");
    install_step.dependOn(&install_server.step);

    const default_step = b.getInstallStep();
    default_step.dependOn(install_step);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(&graph_step.step);
    if (b.args) |args| run.addArgs(args);
    const run_step = b.step("run", "Build and run the Meteorite HTTP server");
    run_step.dependOn(&run.step);
    return .{ .executable = exe, .install_step = install_step, .run_step = run_step };
}
