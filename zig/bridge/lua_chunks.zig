//! Loading the Lua files a server runs (lifted inline handlers, `m.lua`
//! files, plugins, lifecycle tasks): from the copy compiled into the graph
//! when the build embeds them (build_api `embed_lua`, docs/EMBEDDED_LUA.md),
//! else from disk, relative to the working directory, as luaL_loadfile does.
const std = @import("std");
const graph = @import("meteorite_graph");
const c_imports = @import("c_imports.zig");
const c = c_imports.c;
const lua_abi = @import("lua_abi.zig");

/// Whether this build carries its Lua files.
pub const embeds = @hasDecl(graph, "embedded_lua") and graph.embedded_lua.len > 0;

/// The compiled-in source of the Lua file at `path`, if the build embeds it.
pub fn embedded(path: []const u8) ?[]const u8 {
    if (comptime !@hasDecl(graph, "embedded_lua")) return null;
    for (graph.embedded_lua) |file| {
        if (std.mem.eql(u8, file.path, path)) return file.source;
    }
    return null;
}

/// Pushes the chunk at `path` (a NUL-terminated graph string) like
/// luaL_loadfile, named `@path` either way so tracebacks read the same.
pub fn load(L: *c.lua_State, path: []const u8) c_int {
    if (embedded(path)) |source| {
        var name: [1024:0]u8 = undefined;
        const chunk_name: [*c]const u8 = if (path.len + 1 < name.len) blk: {
            name[0] = '@';
            @memcpy(name[1 .. path.len + 1], path);
            name[path.len + 1] = 0;
            break :blk &name;
        } else "=embedded";
        if (comptime @hasDecl(c, "luaL_loadbufferx")) {
            return c.luaL_loadbufferx(L, source.ptr, source.len, chunk_name, null);
        }
        return c.luaL_loadbuffer(L, source.ptr, source.len, chunk_name);
    }
    return lua_abi.loadfile(L, @ptrCast(path.ptr));
}
