const std = @import("std");
const meteorite = @import("meteorite.zig");
const bridge = @import("bridge.zig");
const graph = @import("meteorite_graph");
const build_info = @import("build_options");
const listen_config = @import("listen_config");

const ListenConfig = meteorite.ListenConfig;

extern "kernel32" fn SetCurrentDirectoryW([*:0]const u16) callconv(.winapi) c_int;
fn changeDirectory(init: std.process.Init, directory: []const u8) !void {
    if (@import("builtin").os.tag == .windows) {
        const wide = try std.unicode.utf8ToUtf16LeAllocZ(init.gpa, directory);
        defer init.gpa.free(wide);
        if (SetCurrentDirectoryW(wide) == 0) return error.ChangeDirectoryFailed;
    } else try std.Io.Threaded.chdir(directory);
}

fn enterReleaseRoot(init: std.process.Init) !void {
    const exe_dir = try std.process.executableDirPathAlloc(init.io, init.gpa);
    defer init.gpa.free(exe_dir);

    if (std.mem.eql(u8, std.fs.path.basename(exe_dir), "bin")) {
        const release_root = std.fs.path.dirname(exe_dir) orelse return;
        try changeDirectory(init, release_root);
        return;
    }

    const manifest_path = try std.fs.path.join(init.gpa, &.{ exe_dir, "meteorite-release.json" });
    defer init.gpa.free(manifest_path);
    std.Io.Dir.cwd().access(init.io, manifest_path, .{}) catch return;
    try changeDirectory(init, exe_dir);
}

const requires_lua = blk: {
    var req = false;
    @setEvalBranchQuota(1000 + graph.routes.len * 64); // unrolled per route
    for (graph.routes) |r| {
        if (r.runtime.requires_lua) req = true;
        switch (r.handler) {
            .inline_lua, .lua_file => req = true,
            else => {},
        }
        for (r.pipeline) |stage| {
            if (stage.strat == .inline_lua or stage.strat == .lua) req = true;
        }
    }
    for (graph.plugins) |p| {
        switch (p.handler) {
            .inline_lua, .lua_file => req = true,
            else => {},
        }
    }
    // Start-up/shutdown hooks, timers, tasks and WebSocket clients are Lua.
    if (@hasDecl(graph, "tasks") and graph.tasks.len > 0) req = true;
    break :blk req;
};

const final_requires_lua = requires_lua or build_info.lua_runtime;

const LuaRuntime = if (!final_requires_lua)
    bridge.LuaRuntimeUnavailable
else if (std.mem.eql(u8, build_info.hybrid_profile, "optimized"))
    bridge.CachedHybridRuntime
else if (std.mem.eql(u8, build_info.hybrid_profile, "single_owner"))
    bridge.SingleOwnerHybridRuntime
else
    bridge.HybridLuaRuntime;

// ipc_unixsocket_http is fast_http on the Unix socket only (fast_http.unix_alias).
const SelectedBackend = if (std.mem.eql(u8, build_info.backend, "fast_http") or std.mem.eql(u8, build_info.backend, "ipc_unixsocket_http"))
    meteorite.backends.fast_http
else if (std.mem.eql(u8, build_info.backend, "std_http"))
    meteorite.backends.std_http
else if (std.mem.eql(u8, build_info.backend, "ipc_unixsocket"))
    meteorite.backends.unix_socket
else
    @compileError("unsupported Meteorite backend; expected ipc_unixsocket, ipc_unixsocket_http, std_http, or fast_http");

const App = meteorite.compile(.{
    .graph = graph,
    .backend = SelectedBackend,
    .lua_runtime = LuaRuntime,
    .hybrid_profile = build_info.hybrid_profile,
});

/// Applies the app's opted-in environment overrides (`host_env`/`port_env`)
/// to the build-time listen address. A set but invalid port fails start-up
/// instead of silently binding the declared default.
fn applyListenEnv(declared: ListenConfig, env: *const std.process.Environ.Map) !ListenConfig {
    var config = declared;
    if (config.port_env.len > 0) {
        if (env.get(config.port_env)) |raw| {
            config.port = std.fmt.parseInt(u16, raw, 10) catch {
                std.debug.print("meteorite: {s}={s} is not a valid port (0-65535)\n", .{ config.port_env, raw });
                return error.InvalidListenPort;
            };
        }
    }
    if (config.host_env.len > 0) {
        if (env.get(config.host_env)) |raw| {
            if (raw.len > 0) config.host = raw;
        }
    }
    if (config.unix_path_env.len > 0) {
        if (env.get(config.unix_path_env)) |raw| {
            if (raw.len > 0) config.unix_path = raw;
        }
    }
    return config;
}

pub fn main(init: std.process.Init) !void {
    try enterReleaseRoot(init);

    const listen_zon = listen_config.listen_zon;
    const parsed = try std.zon.parse.fromSliceAlloc(ListenConfig, init.gpa, listen_zon, null, .{});
    defer std.zon.parse.free(init.gpa, parsed);
    if (init.environ_map.get("TMPDIR") orelse init.environ_map.get("TEMP")) |dir| {
        if (dir.len > 0) App.setUploadTempDir(dir);
    }
    try App.serve(init.io, try applyListenEnv(parsed, init.environ_map));
}
