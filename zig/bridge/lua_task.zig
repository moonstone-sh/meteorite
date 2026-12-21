//! Calling lifecycle tasks (docs/lifecycle.md): start/stop hooks, timers,
//! named tasks and WebSocket client events. Unlike routes they are called by
//! index at run time, so every runtime keeps their functions in a registry
//! table keyed by chunk path, loaded on first use and dropped on reload.
const std = @import("std");
const c_imports = @import("c_imports.zig");
const c = c_imports.c;
const lua_abi = @import("lua_abi.zig");
const lua_chunks = @import("lua_chunks.zig");
const lua_stats = @import("lua_stats.zig");
const lua_vtable = @import("lua_vtable.zig");
const lua_context = @import("lua_context.zig");
const lua_response = @import("lua_response.zig");

const cache_key = "meteorite.tasks";

/// Forgets loaded task functions (after a reload).
pub fn clearCache(L: *c.lua_State) void {
    c.lua_pushnil(L);
    c.lua_setfield(L, c.LUA_REGISTRYINDEX, cache_key);
}

/// Pushes the task function loaded from `path`.
fn pushFunction(L: *c.lua_State, path: [:0]const u8) !void {
    _ = c.lua_getfield(L, c.LUA_REGISTRYINDEX, cache_key);
    if (!c.lua_istable(L, -1)) {
        c.lua_pop(L, 1);
        c.lua_newtable(L);
        c.lua_pushvalue(L, -1);
        c.lua_setfield(L, c.LUA_REGISTRYINDEX, cache_key);
    }
    _ = c.lua_getfield(L, -1, path.ptr);
    if (c.lua_isfunction(L, -1)) {
        c.lua_remove(L, -2);
        return;
    }
    c.lua_pop(L, 1);
    if (lua_chunks.load(L, path) != lua_abi.LUA_OK) {
        std.log.err("load task {s}: {s}", .{ path, c.lua_tolstring(L, -1, null) });
        lua_stats.inc(&lua_stats.stats.lua_errors);
        c.lua_pop(L, 2);
        return error.LuaLoadFailed;
    }
    if (lua_abi.pcall(L, 0, 1, 0) != lua_abi.LUA_OK) {
        std.log.err("init task {s}: {s}", .{ path, c.lua_tolstring(L, -1, null) });
        lua_stats.inc(&lua_stats.stats.lua_errors);
        c.lua_pop(L, 2);
        return error.LuaRuntimeError;
    }
    if (!c.lua_isfunction(L, -1)) {
        std.log.err("task {s} did not return a function", .{path});
        lua_stats.inc(&lua_stats.stats.lua_errors);
        c.lua_pop(L, 2);
        return error.LuaHandlerInvalid;
    }
    c.lua_pushvalue(L, -1);
    c.lua_setfield(L, -3, path.ptr);
    c.lua_remove(L, -2);
}

/// Runs the task `handler` (.id, .path, .nparams, .arg_mode) with `ctx`. A
/// string or response table it returns goes to `ctx.text`/`bytes`/`json`
/// (for a WebSocket client message, the reply). Errors are logged by the
/// caller, which knows what was running.
pub fn invoke(comptime handler: anytype, L: *c.lua_State, ctx: anytype) !void {
    const vtable = lua_vtable.globalVtable(@TypeOf(ctx.*));
    const top = c.lua_gettop(L);
    defer c.lua_settop(L, top);
    try pushFunction(L, handler.path);
    const nargs = lua_context.pushHandlerArgs(handler, L, ctx, vtable);
    lua_vtable.current_ctx = ctx;
    lua_vtable.current_vtable = vtable;
    lua_vtable.current_responded = false;
    defer lua_vtable.resetCurrent();
    if (lua_abi.pcall(L, nargs, 1, 0) != lua_abi.LUA_OK) {
        var len: usize = 0;
        const message = c.lua_tolstring(L, -1, &len);
        ctx.setError(if (message) |m| m[0..len] else "error object is not a string");
        lua_stats.inc(&lua_stats.stats.lua_errors);
        return error.LuaRuntimeError;
    }
    if (lua_vtable.current_responded) return;
    _ = try lua_response.finish(L, ctx, vtable);
}
