const std = @import("std");
/// The local listener: a Unix socket, or a named pipe on Windows (docs/unix-socket.md).
const local_scheme = if (@import("builtin").os.tag == .windows) "npipe://" else "unix://";

pub fn StartupLog(comptime graph: anytype, comptime backend: anytype, comptime build_info: anytype, comptime lua_runtime: anytype) type {
    return struct {
        pub fn print(config: anytype, graph_requires_lua: bool, inline_lua_handlers: usize, zig_handlers: usize) void {
            const lua_state = if (graph_requires_lua) lua_runtime.lua_state_strategy else "none";
            if (comptime std.mem.eql(u8, build_info.transport, "unix")) {
                std.debug.print("Meteorite build\n  mode: {s}\n  backend: {s}\n  transport: {s}\n  protocol: {s}\n  Lua runtime: {s}\n  Lua state: {s}\n  workers: {s}\n  inline Lua handlers: {d}\n  Zig handlers: {d}\n  routes: {d}\n  artifact: dist/server\nListening: {s}{s}\n", .{
                    if (graph_requires_lua) "hybrid" else "static",
                    build_info.backend,
                    build_info.transport,
                    build_info.protocol,
                    if (graph_requires_lua) "included" else "removed",
                    lua_state,
                    backend.connection_strategy,
                    inline_lua_handlers,
                    zig_handlers,
                    graph.routes.len,
                    local_scheme,
                    build_info.unix_socket_path,
                });
            } else {
                std.debug.print("Meteorite build\n  mode: {s}\n  backend: {s}\n  Lua runtime: {s}\n  Lua state: {s}\n  workers: {s}\n  inline Lua handlers: {d}\n  Zig handlers: {d}\n  routes: {d}\n  artifact: dist/server\n", .{
                    if (graph_requires_lua) "hybrid" else "static",
                    backend.name,
                    if (graph_requires_lua) "included" else "removed",
                    lua_state,
                    backend.connection_strategy,
                    inline_lua_handlers,
                    zig_handlers,
                    graph.routes.len,
                });
                if (config.tcp) std.debug.print("Listening: http://{s}:{d}\n", .{ config.host, config.port });
                if (config.unix_path.len > 0) std.debug.print("Listening: {s}{s}\n", .{ local_scheme, config.unix_path });
                if (comptime @hasDecl(backend, "read_timeout_enabled")) {
                    if (backend.read_timeout_enabled) {
                        std.debug.print("Note: {s} serves one connection at a time (not for exposed servers); a client gets {d} ms per read\n", .{ backend.name, backend.read_timeout_ms });
                    } else {
                        std.debug.print("Note: {s} serves one connection at a time with no read timeout: a silent client stalls the others (not for exposed servers)\n", .{backend.name});
                    }
                }
            }
        }
    };
}
