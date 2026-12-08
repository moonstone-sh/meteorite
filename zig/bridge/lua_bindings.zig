const std = @import("std");
const graph = @import("meteorite_graph");
const c_imports = @import("c_imports.zig");
const c = c_imports.c;
const lua_stats = @import("lua_stats.zig");
const lua_vtable = @import("lua_vtable.zig");
const lua_json = @import("lua_json.zig");
const lua_http = @import("lua_http.zig");
const lua_abi = @import("lua_abi.zig");
const protocol = @import("meteorite_protocol");
const Header = protocol.Header;

const incLua = lua_stats.inc;
const snapshotLuaStats = lua_stats.snapshot;
const LuaStats = lua_stats.Stats;
const globalVtable = lua_vtable.globalVtable;
const VTable = lua_vtable.VTable;
const encodeLuaValue = lua_json.encodeLuaValue;
const encodeJsonString = lua_json.encodeJsonString;
const HttpClient = lua_http.HttpClient;
const HttpResponse = lua_http.HttpResponse;
const RequestHeader = lua_http.RequestHeader;

const ResponseHeaders = struct {
    items: [16]Header = undefined,
    len: usize = 0,

    fn append(self: *ResponseHeaders, name: []const u8, value: []const u8) !void {
        if (self.len >= self.items.len) return error.TooManyResponseHeaders;
        self.items[self.len] = .{ .name = name, .value = value };
        self.len += 1;
    }

    fn slice(self: *const ResponseHeaders) []const Header {
        return self.items[0..self.len];
    }
};

fn absoluteIndex(L: ?*c.lua_State, index: c_int) c_int {
    return if (index < 0) c.lua_gettop(L) + index + 1 else index;
}

fn parseHeadersTable(L: ?*c.lua_State, table_index: c_int) !ResponseHeaders {
    var headers: ResponseHeaders = .{};
    c.lua_pushnil(L);
    while (c.lua_next(L, table_index) != 0) {
        defer c.lua_pop(L, 1);
        if (c.lua_type(L, -2) != c.LUA_TSTRING or c.lua_isstring(L, -1) == 0) return error.InvalidResponseHeaders;
        var name_len: usize = 0;
        const name_ptr = c.lua_tolstring(L, -2, &name_len);
        var value_len: usize = 0;
        const value_ptr = c.lua_tolstring(L, -1, &value_len);
        const name = name_ptr[0..name_len];
        const value = value_ptr[0..value_len];
        try protocol.validateResponseHeader(name, value);
        try headers.append(name, value);
    }
    return headers;
}

fn optionalStringField(L: ?*c.lua_State, table_index: c_int, field: [:0]const u8) ?[]const u8 {
    _ = c.lua_getfield(L, table_index, field.ptr);
    defer c.lua_pop(L, 1);
    if (c.lua_isnil(L, -1)) return null;
    var len: usize = 0;
    const ptr = c.lua_tolstring(L, -1, &len) orelse return null;
    return ptr[0..len];
}

fn boolField(L: ?*c.lua_State, table_index: c_int, field: [:0]const u8, default_value: bool) bool {
    _ = c.lua_getfield(L, table_index, field.ptr);
    defer c.lua_pop(L, 1);
    if (c.lua_isnil(L, -1)) return default_value;
    return c.lua_toboolean(L, -1) != 0;
}

fn intField(L: ?*c.lua_State, table_index: c_int, field: [:0]const u8) ?i64 {
    _ = c.lua_getfield(L, table_index, field.ptr);
    defer c.lua_pop(L, 1);
    if (c.lua_isnil(L, -1)) return null;
    if (!lua_abi.isInteger(L, -1)) return null;
    return @intCast(lua_abi.toInteger(L, -1));
}

fn parseSameSite(value: []const u8) ?protocol.SameSite {
    if (std.ascii.eqlIgnoreCase(value, "lax")) return .lax;
    if (std.ascii.eqlIgnoreCase(value, "strict")) return .strict;
    if (std.ascii.eqlIgnoreCase(value, "none")) return .none;
    return null;
}

fn parseCookieOptions(L: ?*c.lua_State, options_index: c_int) !protocol.CookieOptions {
    if (options_index == 0 or !c.lua_istable(L, options_index)) return .{};
    const opts_index = absoluteIndex(L, options_index);
    var options: protocol.CookieOptions = .{
        .path = optionalStringField(L, opts_index, "path") orelse "/",
        .domain = optionalStringField(L, opts_index, "domain"),
        .max_age = intField(L, opts_index, "max_age"),
        .expires = optionalStringField(L, opts_index, "expires"),
        .secure = boolField(L, opts_index, "secure", true),
        .http_only = boolField(L, opts_index, "http_only", true),
        .same_site = .lax,
    };
    if (optionalStringField(L, opts_index, "same_site")) |same_site| {
        options.same_site = parseSameSite(same_site) orelse return error.InvalidCookieAttribute;
    }
    return options;
}

fn parseResponseOptionsHeaders(L: ?*c.lua_State, options_index: c_int) !ResponseHeaders {
    if (options_index == 0 or !c.lua_istable(L, options_index)) return .{};
    const opts_index = absoluteIndex(L, options_index);
    _ = c.lua_getfield(L, opts_index, "headers");
    defer c.lua_pop(L, 1);
    if (c.lua_isnil(L, -1)) return .{};
    if (!c.lua_istable(L, -1)) return error.InvalidResponseHeaders;
    return parseHeadersTable(L, absoluteIndex(L, -1));
}

pub fn upvalueIndex(i: c_int) c_int {
    return lua_abi.upvalueIndex(i);
}

const package_path_setup =
        \\package.path = 'src/?.lua;src/?/init.lua;.moonstone/env/share/lua/5.4/?.lua;.moonstone/env/share/lua/5.4/?/init.lua;.moonstone/env/share/lua/5.3/?.lua;.moonstone/env/share/lua/5.3/?/init.lua;.moonstone/env/share/lua/5.2/?.lua;.moonstone/env/share/lua/5.2/?/init.lua;.moonstone/env/share/lua/5.1/?.lua;.moonstone/env/share/lua/5.1/?/init.lua;lua/?.lua;lua/?/init.lua;lua/5.4/?.lua;lua/5.4/?/init.lua;lua/5.3/?.lua;lua/5.3/?/init.lua;lua/5.2/?.lua;lua/5.2/?/init.lua;lua/5.1/?.lua;lua/5.1/?/init.lua;' .. package.path
        \\package.cpath = '.moonstone/env/lib/lua/5.4/?.so;.moonstone/env/lib/lua/5.4/?.dylib;.moonstone/env/lib/lua/5.4/?.dll;.moonstone/env/lib/lua/5.3/?.so;.moonstone/env/lib/lua/5.3/?.dylib;.moonstone/env/lib/lua/5.3/?.dll;.moonstone/env/lib/lua/5.2/?.so;.moonstone/env/lib/lua/5.2/?.dylib;.moonstone/env/lib/lua/5.2/?.dll;.moonstone/env/lib/lua/5.1/?.so;.moonstone/env/lib/lua/5.1/?.dylib;.moonstone/env/lib/lua/5.1/?.dll;lib/?.so;lib/?.dylib;lib/?.dll;lib/5.4/?.so;lib/5.4/?.dylib;lib/5.4/?.dll;lib/5.3/?.so;lib/5.3/?.dylib;lib/5.3/?.dll;lib/5.2/?.so;lib/5.2/?.dylib;lib/5.2/?.dll;lib/5.1/?.so;lib/5.1/?.dylib;lib/5.1/?.dll;' .. package.cpath
    ;

/// A development graph whose project keeps flavor variants of its own
/// modules (`src/util@lua54.lua`) declares `lua_variant_flavor`; its states
/// then load them through Moonstone's runtime searcher, when the
/// environment has one. Releases ship projected modules and omit it.
const variant_searcher_setup = if (@hasDecl(graph, "lua_variant_flavor")) std.fmt.comptimePrint(
    \\
    \\do local ok, variants = pcall(require, 'moonstone.variants')
    \\if ok and type(variants) == 'table' and variants.install then
    \\variants.install({{ id = '{s}', family = '{s}', level = {d}, os = '{s}', arch = '{s}' }})
    \\end end
, .{
    graph.lua_variant_flavor.id,
    graph.lua_variant_flavor.family,
    graph.lua_variant_flavor.level,
    graph.lua_variant_flavor.os,
    graph.lua_variant_flavor.arch,
}) else "";

pub fn setupLuaPackagePaths(L: ?*c.lua_State) !void {
    const setup = package_path_setup ++ variant_searcher_setup;
    if (c.luaL_loadstring(L, setup.ptr) != c.LUA_OK) {
        const err = c.lua_tolstring(L, -1, null);
        std.log.err("lua package setup load failed: {s}", .{err});
        incLua(&lua_stats.stats.lua_errors);
        return error.LuaLoadFailed;
    }
    if (lua_abi.pcall(L.?, 0, 0, 0) != lua_abi.LUA_OK) {
        const err = c.lua_tolstring(L, -1, null);
        std.log.err("lua package setup failed: {s}", .{err});
        incLua(&lua_stats.stats.lua_errors);
        return error.LuaRuntimeError;
    }
}

pub fn pushMethod(L: ?*c.lua_State, name: [*c]const u8, func: c.lua_CFunction) void {
    c.lua_pushcfunction(L, func);
    c.lua_setfield(L, -2, name);
}

pub fn installGlobalResponseHelpers(L: ?*c.lua_State) void {
    c.lua_pushcfunction(L, l_text);
    c.lua_setglobal(L, "text");
    c.lua_pushcfunction(L, l_json);
    c.lua_setglobal(L, "json");
    c.lua_pushcfunction(L, l_bytes);
    c.lua_setglobal(L, "bytes");
    c.lua_pushcfunction(L, l_set_cookie);
    c.lua_setglobal(L, "set_cookie");
    c.lua_pushcfunction(L, l_stream_begin);
    c.lua_setglobal(L, "stream_begin");
    c.lua_pushcfunction(L, l_stream_write);
    c.lua_setglobal(L, "stream_write");
    c.lua_pushcfunction(L, l_stream_end);
    c.lua_setglobal(L, "stream_end");
    c.lua_pushcfunction(L, l_meteorite_sleep);
    c.lua_setglobal(L, "meteorite_sleep");
}

// --- Minimal streaming Lua bindings ------------------------------------
// Deliberately plain positional args (no self-call/table-options
// convention like l_text/l_json/l_bytes have) -- this is a bounded proof
// of the underlying primitive, not the final public API surface.
//   stream_begin(status, content_type)
//   stream_write(chunk)  -- may be called any number of times
//   stream_end()
pub fn l_stream_begin(L: ?*c.lua_State) callconv(.c) c_int {
    const rt = lua_vtable.current_vtable orelse return luaError(L, "stream_begin: no active context", .{});
    const ctx = lua_vtable.current_ctx orelse return luaError(L, "stream_begin: no active context", .{});
    const status: u16 = @intCast(c.lua_tointegerx(L, 1, @as([*c]c_int, null)));
    var ct_len: usize = 0;
    const ct_ptr = c.lua_tolstring(L, 2, &ct_len);
    const content_type = if (ct_ptr != null) ct_ptr[0..ct_len] else "text/plain; charset=utf-8";
    rt.begin_stream(ctx, status, content_type) catch |err| return luaError(L, "stream_begin failed: {s}", .{@errorName(err)});
    lua_vtable.markResponded();
    return 0;
}

pub fn l_stream_write(L: ?*c.lua_State) callconv(.c) c_int {
    const rt = lua_vtable.current_vtable orelse return luaError(L, "stream_write: no active context", .{});
    const ctx = lua_vtable.current_ctx orelse return luaError(L, "stream_write: no active context", .{});
    var chunk_len: usize = 0;
    const chunk_ptr = c.lua_tolstring(L, 1, &chunk_len);
    if (chunk_ptr == null) return luaError(L, "stream_write: expected a string chunk", .{});
    rt.write_chunk(ctx, chunk_ptr[0..chunk_len]) catch |err| return luaError(L, "stream_write failed: {s}", .{@errorName(err)});
    return 0;
}

pub fn l_stream_end(L: ?*c.lua_State) callconv(.c) c_int {
    const rt = lua_vtable.current_vtable orelse return luaError(L, "stream_end: no active context", .{});
    const ctx = lua_vtable.current_ctx orelse return luaError(L, "stream_end: no active context", .{});
    rt.end_stream(ctx) catch |err| return luaError(L, "stream_end failed: {s}", .{@errorName(err)});
    return 0;
}

/// Suspends the current request without spawning a subprocess. This is kept
/// explicit to Meteorite rather than replacing Lua's general timing APIs: it
/// uses the server's Io implementation and is safe inside threaded handlers.
pub fn l_meteorite_sleep(L: ?*c.lua_State) callconv(.c) c_int {
    const rt = lua_vtable.current_vtable orelse return luaError(L, "meteorite_sleep: no active context", .{});
    const ctx = lua_vtable.current_ctx orelse return luaError(L, "meteorite_sleep: no active context", .{});
    var is_number: c_int = 0;
    const seconds = c.lua_tonumberx(L, 1, &is_number);
    if (is_number == 0 or !std.math.isFinite(seconds) or seconds < 0 or seconds > 60) {
        return luaError(L, "meteorite_sleep: expected seconds between 0 and 60", .{});
    }
    if (seconds == 0) return 0;
    const nanoseconds: u64 = @intFromFloat(seconds * @as(c.lua_Number, std.time.ns_per_s));
    rt.io(ctx).sleep(.{ .nanoseconds = nanoseconds }, .real) catch |err| {
        return luaError(L, "meteorite_sleep failed: {s}", .{@errorName(err)});
    };
    return 0;
}

pub fn l_text(L: ?*c.lua_State) callconv(.c) c_int {
    const nargs = c.lua_gettop(L);
    var status: u16 = 200;
    const offset: c_int = if (nargs >= 2 and c.lua_istable(L, 1)) @as(c_int, 1) else @as(c_int, 0);
    var body_arg: c_int = offset + 1;
    var options_arg: c_int = 0;
    if (nargs >= offset + 2 and lua_abi.isInteger(L, offset + 1)) {
        status = @intCast(lua_abi.toInteger(L, offset + 1));
        body_arg = offset + 2;
        if (nargs >= offset + 3) options_arg = offset + 3;
    } else if (nargs < offset + 1) {
        return directText(L, status, "", options_arg);
    } else if (nargs >= offset + 2) {
        options_arg = offset + 2;
    }
    var body_len: usize = 0;
    const body_ptr = c.lua_tolstring(L, body_arg, &body_len);
    return directText(L, status, body_ptr[0..body_len], options_arg);
}

pub fn l_json(L: ?*c.lua_State) callconv(.c) c_int {
    const rt = lua_vtable.current_vtable.?;
    const ctx = lua_vtable.current_ctx.?;
    const nargs = c.lua_gettop(L);
    var status: u16 = 200;
    const offset: c_int = if (nargs >= 2 and c.lua_istable(L, 1)) @as(c_int, 1) else @as(c_int, 0);
    var value_idx: c_int = offset + 1;
    var options_arg: c_int = 0;
    if (nargs >= offset + 2 and lua_abi.isInteger(L, offset + 1)) {
        status = @intCast(lua_abi.toInteger(L, offset + 1));
        value_idx = offset + 2;
        if (nargs >= offset + 3) options_arg = offset + 3;
    } else if (nargs < offset + 1) {
        return directJson(L, status, "{}", options_arg);
    } else if (nargs >= offset + 2) {
        options_arg = offset + 2;
    }

    var list: std.ArrayListUnmanaged(u8) = .empty;
    defer list.deinit(rt.allocator(ctx));
    encodeLuaValue(L, value_idx, &list, rt.allocator(ctx)) catch |err| {
        std.log.err("json encode failed: {s}", .{@errorName(err)});
        _ = c.luaL_error(L, "json encode failed");
        unreachable;
    };

    return directJson(L, status, list.items, options_arg);
}

pub fn l_bytes(L: ?*c.lua_State) callconv(.c) c_int {
    const nargs = c.lua_gettop(L);
    var status: u16 = 200;
    const offset: c_int = if (nargs >= 3 and c.lua_istable(L, 1)) @as(c_int, 1) else @as(c_int, 0);
    var content_type_arg: c_int = offset + 1;
    var body_arg: c_int = offset + 2;
    var options_arg: c_int = 0;
    if (nargs >= offset + 3 and lua_abi.isInteger(L, offset + 1)) {
        status = @intCast(lua_abi.toInteger(L, offset + 1));
        content_type_arg = offset + 2;
        body_arg = offset + 3;
        if (nargs >= offset + 4) options_arg = offset + 4;
    } else if (nargs < offset + 2) {
        return directBytes(L, status, "application/octet-stream", "", options_arg);
    } else if (nargs >= offset + 3) {
        options_arg = offset + 3;
    }
    var ct_len: usize = 0;
    const ct_ptr = c.lua_tolstring(L, content_type_arg, &ct_len);
    var body_len: usize = 0;
    const body_ptr = c.lua_tolstring(L, body_arg, &body_len);
    return directBytes(L, status, ct_ptr[0..ct_len], body_ptr[0..body_len], options_arg);
}

pub fn l_set_cookie(L: ?*c.lua_State) callconv(.c) c_int {
    const nargs = c.lua_gettop(L);
    const offset: c_int = if (nargs >= 3 and c.lua_istable(L, 1)) @as(c_int, 1) else @as(c_int, 0);
    if (nargs < offset + 2) return luaError(L, "set_cookie requires name and value", .{});
    var name_len: usize = 0;
    const name_ptr = c.lua_tolstring(L, offset + 1, &name_len) orelse return luaError(L, "set_cookie name must be string", .{});
    var value_len: usize = 0;
    const value_ptr = c.lua_tolstring(L, offset + 2, &value_len) orelse return luaError(L, "set_cookie value must be string", .{});
    const options_arg: c_int = if (nargs >= offset + 3) offset + 3 else 0;
    const options = parseCookieOptions(L, options_arg) catch |err| return luaError(L, "set_cookie options invalid: {s}", .{@errorName(err)});
    var buffer: [4096]u8 = undefined;
    if (offset == 1) {
        if (lua_vtable.current_vtable) |rt| {
            if (lua_vtable.current_ctx) |ctx| {
                const header = rt.set_cookie(ctx, &buffer, name_ptr[0..name_len], value_ptr[0..value_len], options) catch |err| return luaError(L, "set_cookie failed: {s}", .{@errorName(err)});
                _ = c.lua_pushlstring(L, @ptrCast(header.value.ptr), header.value.len);
                return 1;
            }
        }
    }
    const value = protocol.buildSetCookie(&buffer, name_ptr[0..name_len], value_ptr[0..value_len], options) catch |err| return luaError(L, "set_cookie invalid: {s}", .{@errorName(err)});
    _ = c.lua_pushlstring(L, @ptrCast(value.ptr), value.len);
    return 1;
}

fn directText(L: ?*c.lua_State, status: u16, body: []const u8, options_arg: c_int) c_int {
    const rt = lua_vtable.current_vtable orelse return pushResponse(L, status, "text/plain; charset=utf-8", body);
    const ctx = lua_vtable.current_ctx orelse return pushResponse(L, status, "text/plain; charset=utf-8", body);
    const headers = parseResponseOptionsHeaders(L, options_arg) catch |err| return luaError(L, "response headers invalid: {s}", .{@errorName(err)});
    rt.bytes_with_headers(ctx, status, "text/plain; charset=utf-8", body, headers.slice()) catch |err| return luaError(L, "text response failed: {s}", .{@errorName(err)});
    lua_vtable.markResponded();
    return 0;
}

fn directJson(L: ?*c.lua_State, status: u16, body: []const u8, options_arg: c_int) c_int {
    const rt = lua_vtable.current_vtable orelse return pushResponse(L, status, "application/json", body);
    const ctx = lua_vtable.current_ctx orelse return pushResponse(L, status, "application/json", body);
    const headers = parseResponseOptionsHeaders(L, options_arg) catch |err| return luaError(L, "response headers invalid: {s}", .{@errorName(err)});
    rt.bytes_with_headers(ctx, status, "application/json", body, headers.slice()) catch |err| return luaError(L, "json response failed: {s}", .{@errorName(err)});
    lua_vtable.markResponded();
    return 0;
}

fn directBytes(L: ?*c.lua_State, status: u16, content_type: []const u8, body: []const u8, options_arg: c_int) c_int {
    const rt = lua_vtable.current_vtable orelse return pushResponse(L, status, content_type, body);
    const ctx = lua_vtable.current_ctx orelse return pushResponse(L, status, content_type, body);
    const headers = parseResponseOptionsHeaders(L, options_arg) catch |err| return luaError(L, "response headers invalid: {s}", .{@errorName(err)});
    rt.bytes_with_headers(ctx, status, content_type, body, headers.slice()) catch |err| return luaError(L, "bytes response failed: {s}", .{@errorName(err)});
    lua_vtable.markResponded();
    return 0;
}

fn luaError(L: ?*c.lua_State, comptime fmt: []const u8, args: anytype) c_int {
    var buf: [256]u8 = undefined;
    const msg = std.fmt.bufPrintZ(&buf, fmt, args) catch "lua bridge error";
    _ = c.luaL_error(L, msg.ptr);
    unreachable;
}

pub fn l_body(L: ?*c.lua_State) callconv(.c) c_int {
    const body = lua_vtable.current_vtable.?.body(lua_vtable.current_ctx.?) catch |err| {
        std.log.err("body read failed: {s}", .{@errorName(err)});
        _ = c.luaL_error(L, "body read failed");
        unreachable;
    };
    _ = c.lua_pushlstring(L, @ptrCast(body.ptr), body.len);
    return 1;
}

pub fn l_target(L: ?*c.lua_State) callconv(.c) c_int {
    const value = lua_vtable.current_vtable.?.target(lua_vtable.current_ctx.?);
    _ = c.lua_pushlstring(L, @ptrCast(value.ptr), value.len);
    return 1;
}

pub fn l_path(L: ?*c.lua_State) callconv(.c) c_int {
    const value = lua_vtable.current_vtable.?.path(lua_vtable.current_ctx.?);
    _ = c.lua_pushlstring(L, @ptrCast(value.ptr), value.len);
    return 1;
}

pub fn l_route_id(L: ?*c.lua_State) callconv(.c) c_int {
    const value = lua_vtable.current_vtable.?.route_id(lua_vtable.current_ctx.?);
    _ = c.lua_pushlstring(L, @ptrCast(value.ptr), value.len);
    return 1;
}

pub fn l_redirect(L: ?*c.lua_State) callconv(.c) c_int {
    const nargs = c.lua_gettop(L);
    const offset: c_int = if (nargs >= 3 and c.lua_istable(L, 1)) 1 else 0;
    if (nargs < offset + 2 or !lua_abi.isInteger(L, offset + 1)) {
        return luaError(L, "redirect: expected status and location", .{});
    }
    const status_value = lua_abi.toInteger(L, offset + 1);
    if (status_value < 0 or status_value > std.math.maxInt(u16)) {
        return luaError(L, "redirect: invalid status", .{});
    }
    var location_len: usize = 0;
    const location_ptr = c.lua_tolstring(L, offset + 2, &location_len) orelse {
        return luaError(L, "redirect: location must be a string", .{});
    };
    lua_vtable.current_vtable.?.redirect(
        lua_vtable.current_ctx.?,
        @intCast(status_value),
        location_ptr[0..location_len],
    ) catch |err| return luaError(L, "redirect failed: {s}", .{@errorName(err)});
    lua_vtable.markResponded();
    return 0;
}

pub fn l_param(L: ?*c.lua_State) callconv(.c) c_int {
    const name = c.lua_tolstring(L, 2, null);
    if (lua_vtable.current_vtable.?.param(lua_vtable.current_ctx.?, std.mem.span(name))) |value| {
        _ = c.lua_pushlstring(L, @ptrCast(value.ptr), value.len);
    } else {
        c.lua_pushnil(L);
    }
    return 1;
}

pub fn l_query(L: ?*c.lua_State) callconv(.c) c_int {
    const top = c.lua_gettop(L);
    const name = if (top >= 1 and c.lua_isstring(L, top) != 0)
        c.lua_tolstring(L, top, null)
    else
        null;
    if (name) |n| {
        if (lua_vtable.current_vtable) |vt| {
            if (lua_vtable.current_ctx) |ctx| {
                if (vt.query(ctx, std.mem.span(n))) |value| {
                    _ = c.lua_pushlstring(L, @ptrCast(value.ptr), value.len);
                    return 1;
                }
            }
        }
    }
    c.lua_pushnil(L);
    return 1;
}

pub fn l_message(L: ?*c.lua_State) callconv(.c) c_int {
    const value = lua_vtable.current_vtable.?.message(lua_vtable.current_ctx.?);
    _ = c.lua_pushlstring(L, @ptrCast(value.ptr), value.len);
    return 1;
}

pub fn l_metadata(L: ?*c.lua_State) callconv(.c) c_int {
    const name = c.lua_tolstring(L, 2, null);
    if (lua_vtable.current_vtable.?.metadata(lua_vtable.current_ctx.?, std.mem.span(name))) |value| {
        _ = c.lua_pushlstring(L, @ptrCast(value.ptr), value.len);
    } else {
        c.lua_pushnil(L);
    }
    return 1;
}

pub fn l_peer(L: ?*c.lua_State) callconv(.c) c_int {
    if (lua_vtable.current_vtable.?.peer(lua_vtable.current_ctx.?)) |identity| {
        c.lua_createtable(L, 0, 3);
        // Windows named pipe: the client's user SID and whether it is the
        // server's own user (docs/unix-socket.md). Absent on Unix.
        if (identity.sid()) |sid| {
            _ = c.lua_pushlstring(L, @ptrCast(sid.ptr), sid.len);
            c.lua_setfield(L, -2, "sid");
        }
        if (identity.same_user) |same_user| {
            c.lua_pushboolean(L, @intFromBool(same_user));
            c.lua_setfield(L, -2, "same_user");
        }
        if (identity.uid) |uid| {
            c.lua_pushinteger(L, @intCast(uid));
            c.lua_setfield(L, -2, "uid");
        }
        if (identity.gid) |gid| {
            c.lua_pushinteger(L, @intCast(gid));
            c.lua_setfield(L, -2, "gid");
        }
        if (identity.pid) |pid| {
            c.lua_pushinteger(L, @intCast(pid));
            c.lua_setfield(L, -2, "pid");
        }
    } else {
        c.lua_pushnil(L);
    }
    return 1;
}

pub fn l_query_all(L: ?*c.lua_State) callconv(.c) c_int {
    const name = c.lua_tolstring(L, 2, null);
    if (lua_vtable.current_vtable.?.query_all(lua_vtable.current_ctx.?, std.mem.span(name))) |values| {
        c.lua_createtable(L, @intCast(values.len), 0);
        for (values, 0..) |value, i| {
            _ = c.lua_pushlstring(L, @ptrCast(value.ptr), value.len);
            c.lua_rawseti(L, -2, @intCast(i + 1));
        }
    } else {
        c.lua_pushnil(L);
    }
    return 1;
}

pub fn l_header(L: ?*c.lua_State) callconv(.c) c_int {
    const name = c.lua_tolstring(L, 2, null);
    if (lua_vtable.current_vtable.?.header(lua_vtable.current_ctx.?, std.mem.span(name))) |value| {
        _ = c.lua_pushlstring(L, @ptrCast(value.ptr), value.len);
    } else {
        c.lua_pushnil(L);
    }
    return 1;
}

pub fn l_request_id(L: ?*c.lua_State) callconv(.c) c_int {
    const value = lua_vtable.current_vtable.?.request_id(lua_vtable.current_ctx.?) catch |err| return luaError(L, "request_id failed: {s}", .{@errorName(err)});
    _ = c.lua_pushlstring(L, value.ptr, value.len);
    return 1;
}

fn trimCookieSpace(value: []const u8) []const u8 {
    return std.mem.trim(u8, value, " \t");
}

fn validCookieValueByte(byte: u8) bool {
    return byte >= 0x20 and byte != 0x7f and byte != ';' and byte != '\r' and byte != '\n';
}

fn decodeCookieValue(allocator: std.mem.Allocator, raw_value: []const u8) !?[]u8 {
    var value = trimCookieSpace(raw_value);
    if (value.len >= 2 and value[0] == '"') {
        if (value[value.len - 1] != '"') return null;
        value = value[1 .. value.len - 1];
    } else if (value.len > 0 and std.mem.indexOfScalar(u8, value, '"') != null) {
        return null;
    }

    var decoded = try allocator.alloc(u8, value.len);
    errdefer allocator.free(decoded);
    var out: usize = 0;
    var index: usize = 0;
    while (index < value.len) {
        var byte = value[index];
        if (byte == '%') {
            if (index + 2 >= value.len) {
                allocator.free(decoded);
                return null;
            }
            const hi = std.fmt.charToDigit(value[index + 1], 16) catch {
                allocator.free(decoded);
                return null;
            };
            const lo = std.fmt.charToDigit(value[index + 2], 16) catch {
                allocator.free(decoded);
                return null;
            };
            byte = @intCast((hi << 4) | lo);
            index += 3;
        } else {
            index += 1;
        }
        if (!validCookieValueByte(byte)) {
            allocator.free(decoded);
            return null;
        }
        decoded[out] = byte;
        out += 1;
    }
    return try allocator.realloc(decoded, out);
}

fn cookieValue(allocator: std.mem.Allocator, header_value: []const u8, wanted: []const u8) !?[]u8 {
    var found: ?[]u8 = null;
    var fields = std.mem.splitScalar(u8, header_value, ';');
    while (fields.next()) |field| {
        const pair = trimCookieSpace(field);
        if (std.mem.indexOfScalar(u8, pair, '=')) |eq| {
            const name = trimCookieSpace(pair[0..eq]);
            if (std.mem.eql(u8, name, wanted)) {
                if (found) |value| {
                    allocator.free(value);
                    return null;
                }
                found = try decodeCookieValue(allocator, pair[eq + 1 ..]) orelse return null;
            }
        }
    }
    return found;
}

pub fn l_cookie(L: ?*c.lua_State) callconv(.c) c_int {
    const name = c.lua_tolstring(L, 2, null) orelse {
        c.lua_pushnil(L);
        return 1;
    };
    const wanted = std.mem.span(name);
    const header_value = lua_vtable.current_vtable.?.header(lua_vtable.current_ctx.?, "cookie") orelse {
        c.lua_pushnil(L);
        return 1;
    };
    const allocator = std.heap.page_allocator;
    if (cookieValue(allocator, header_value, wanted) catch null) |value| {
        defer allocator.free(value);
        _ = c.lua_pushlstring(L, @ptrCast(value.ptr), value.len);
    } else {
        c.lua_pushnil(L);
    }
    return 1;
}

pub fn l_http(L: ?*c.lua_State) callconv(.c) c_int {
    const name = c.lua_tolstring(L, 2, null);
    if (name == null) {
        _ = c.luaL_error(L, "http capability name required");
        unreachable;
    }
    const cap_name = std.mem.span(name);
    const ctx = lua_vtable.current_ctx.?;
    const vtable = lua_vtable.current_vtable.?;
    const allocator = vtable.allocator(ctx);

    const base_url = getCapabilityString("http", cap_name, "base_url") orelse {
        _ = c.luaL_error(L, "http capability missing base_url");
        unreachable;
    };
    const timeout_ms = getCapabilityInt("http", cap_name, "timeout_ms") orelse 1500;
    const max_response_bytes = getCapabilityInt("http", cap_name, "max_response_bytes") orelse 65536;
    if (timeout_ms < 1 or timeout_ms > std.math.maxInt(u32) or max_response_bytes < 1) {
        _ = c.luaL_error(L, "http capability has invalid timeout_ms or max_response_bytes");
        unreachable;
    }

    const client = @as(?*HttpClient, @ptrCast(@alignCast(lua_abi.newUserdata(L.?, @sizeOf(HttpClient))))) orelse {
        _ = c.luaL_error(L, "out of memory");
        unreachable;
    };
    client.* = HttpClient.init(allocator, base_url, @intCast(timeout_ms), @intCast(max_response_bytes));
    const client_index = absoluteIndex(L, -1);

    c.lua_newtable(L);
    pushHttpClosure(L, client_index, "get", "GET");
    pushHttpClosure(L, client_index, "post", "POST");
    pushHttpClosure(L, client_index, "put", "PUT");
    pushHttpClosure(L, client_index, "patch", "PATCH");
    pushHttpClosure(L, client_index, "delete", "DELETE");
    return 1;
}

pub fn pushHttpClosure(L: ?*c.lua_State, client_index: c_int, lua_name: []const u8, method: []const u8) void {
    _ = c.lua_pushlstring(L, lua_name.ptr, lua_name.len);
    c.lua_pushvalue(L, client_index);
    _ = c.lua_pushlstring(L, method.ptr, method.len);
    c.lua_pushcclosure(L, l_http_request, 2);
    c.lua_rawset(L, -3);
}

pub fn l_http_request(L: ?*c.lua_State) callconv(.c) c_int {
    const client_ptr = @as(*HttpClient, @ptrCast(@alignCast(c.lua_touserdata(L, upvalueIndex(1)))));
    var method_len: usize = 0;
    const method_ptr = c.lua_tolstring(L, upvalueIndex(2), &method_len);
    const method = method_ptr[0..method_len];

    const vtable = lua_vtable.current_vtable.?;
    const ctx = lua_vtable.current_ctx.?;
    const allocator = vtable.allocator(ctx);

    const path_ptr = c.lua_tolstring(L, 2, null) orelse {
        _ = c.luaL_error(L, "path required");
        unreachable;
    };
    const path = std.mem.span(path_ptr);

    var body: ?[]const u8 = null;
    var request_headers: [33]RequestHeader = undefined;
    var request_header_count: usize = 0;

    if (c.lua_gettop(L) >= 3 and c.lua_istable(L, 3)) {
        _ = c.lua_getfield(L, 3, "body");
        if (c.lua_istable(L, -1)) {
            var list: std.ArrayListUnmanaged(u8) = .empty;
            defer list.deinit(allocator);
            encodeLuaValue(L, -1, &list, allocator) catch {
                _ = c.luaL_error(L, "body encode failed");
                unreachable;
            };
            body = allocator.dupe(u8, list.items) catch {
                _ = c.luaL_error(L, "out of memory");
                unreachable;
            };
            request_headers[request_header_count] = .{ .name = "content-type", .value = "application/json" };
            request_header_count += 1;
        } else if (c.lua_isstring(L, -1) != 0) {
            var len: usize = 0;
            const ptr = c.lua_tolstring(L, -1, &len);
            body = allocator.dupe(u8, ptr[0..len]) catch {
                _ = c.luaL_error(L, "out of memory");
                unreachable;
            };
        }
        c.lua_pop(L, 1);

        _ = c.lua_getfield(L, 3, "headers");
        if (c.lua_istable(L, -1)) {
            const headers_index = absoluteIndex(L, -1);
            c.lua_pushnil(L);
            while (c.lua_next(L, headers_index) != 0) {
                if (request_header_count >= request_headers.len) {
                    _ = c.luaL_error(L, "too many http request headers");
                    unreachable;
                }
                if (c.lua_type(L, -2) != c.LUA_TSTRING or c.lua_isstring(L, -1) == 0) {
                    _ = c.luaL_error(L, "http request headers must be string pairs");
                    unreachable;
                }
                var name_len: usize = 0;
                const name_ptr = c.lua_tolstring(L, -2, &name_len);
                var value_len: usize = 0;
                const value_ptr = c.lua_tolstring(L, -1, &value_len);
                const name = name_ptr[0..name_len];
                var replaced = false;
                for (request_headers[0..request_header_count]) |*header| {
                    if (std.ascii.eqlIgnoreCase(header.name, name)) {
                        header.value = value_ptr[0..value_len];
                        replaced = true;
                        break;
                    }
                }
                if (!replaced) {
                    request_headers[request_header_count] = .{ .name = name, .value = value_ptr[0..value_len] };
                    request_header_count += 1;
                }
                c.lua_pop(L, 1);
            }
        }
        c.lua_pop(L, 1);
    }
    defer {
        if (body) |b| allocator.free(b);
    }

    const response = client_ptr.request(method, path, body, request_headers[0..request_header_count]) catch |err| {
        std.log.err("http request failed: {s}", .{@errorName(err)});
        _ = c.luaL_error(L, "http request failed");
        unreachable;
    };
    defer response.deinit();
    pushHttpClientResponse(L, response);
    return 1;
}

fn responseContentType(raw_headers: []const u8) ?[]const u8 {
    var lines = std.mem.splitAny(u8, raw_headers, "\r\n");
    var result: ?[]const u8 = null;
    while (lines.next()) |line| {
        const idx = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..idx], " \t"), "content-type")) {
            result = std.mem.trim(u8, line[idx + 1 ..], " \t");
        }
    }
    return result;
}

fn pushHttpClientResponse(L: ?*c.lua_State, response: HttpResponse) void {
    c.lua_newtable(L);
    c.lua_pushinteger(L, response.status);
    c.lua_setfield(L, -2, "status");

    c.lua_newtable(L);
    var lines = std.mem.splitAny(u8, response.headers, "\r\n");
    while (lines.next()) |line| {
        const idx = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..idx], " \t");
        const value = std.mem.trim(u8, line[idx + 1 ..], " \t");
        if (name.len == 0) continue;
        const lower_name = response.allocator.alloc(u8, name.len) catch continue;
        defer response.allocator.free(lower_name);
        _ = std.ascii.lowerString(lower_name, name);
        _ = c.lua_pushlstring(L, lower_name.ptr, lower_name.len);
        _ = c.lua_pushlstring(L, value.ptr, value.len);
        c.lua_rawset(L, -3);
    }
    c.lua_setfield(L, -2, "headers");

    const content_type = responseContentType(response.headers) orelse "";
    const is_json = std.mem.indexOf(u8, content_type, "application/json") != null or std.mem.indexOf(u8, content_type, "+json") != null;
    if (is_json) {
        if (std.json.parseFromSlice(std.json.Value, response.allocator, response.body, .{ .allocate = .alloc_always })) |parsed| {
            defer parsed.deinit();
            pushJsonValue(L, parsed.value);
            c.lua_setfield(L, -2, "body");
            return;
        } else |_| {
            // A malformed JSON response remains inspectable as raw text.
        }
    }
    _ = c.lua_pushlstring(L, response.body.ptr, response.body.len);
    c.lua_setfield(L, -2, "body");
}

fn pushJsonValue(L: ?*c.lua_State, value: std.json.Value) void {
    switch (value) {
        .null => c.lua_pushnil(L),
        .bool => |v| c.lua_pushboolean(L, @intFromBool(v)),
        .integer => |v| c.lua_pushinteger(L, @intCast(v)),
        .float => |v| c.lua_pushnumber(L, v),
        .number_string => |v| {
            _ = c.lua_pushlstring(L, v.ptr, v.len);
        },
        .string => |v| {
            _ = c.lua_pushlstring(L, v.ptr, v.len);
        },
        .array => |v| {
            c.lua_newtable(L);
            for (v.items, 0..) |item, i| {
                pushJsonValue(L, item);
                c.lua_rawseti(L, -2, @intCast(i + 1));
            }
        },
        .object => |v| {
            c.lua_newtable(L);
            var it = v.iterator();
            while (it.next()) |entry| {
                const key = entry.key_ptr.*;
                _ = c.lua_pushlstring(L, key.ptr, key.len);
                pushJsonValue(L, entry.value_ptr.*);
                c.lua_rawset(L, -3);
            }
        },
    }
}

pub fn l_auth(L: ?*c.lua_State) callconv(.c) c_int {
    const name = c.lua_tolstring(L, 2, null);
    if (name == null) {
        _ = c.luaL_error(L, "auth capability name required");
        unreachable;
    }
    const cap_name = std.mem.span(name);

    const audience = getCapabilityString("auth", cap_name, "audience") orelse cap_name;
    const ctx = lua_vtable.current_ctx.?;
    const vtable = lua_vtable.current_vtable.?;
    const allocator = vtable.allocator(ctx);

    const token = std.fmt.allocPrint(allocator, "Bearer demo-token-for-{s}", .{audience}) catch {
        _ = c.luaL_error(L, "out of memory");
        unreachable;
    };
    defer allocator.free(token);

    c.lua_newtable(L);
    _ = c.lua_pushlstring(L, token.ptr, token.len);
    c.lua_setfield(L, -2, "bearer");

    _ = c.lua_pushlstring(L, token.ptr, token.len);
    c.lua_pushcclosure(L, l_auth_headers, 1);
    c.lua_setfield(L, -2, "headers");

    _ = c.lua_pushlstring(L, token.ptr, token.len);
    c.lua_pushcclosure(L, l_auth_authorization, 1);
    c.lua_setfield(L, -2, "authorization");

    _ = c.lua_pushlstring(L, token.ptr, token.len);
    c.lua_pushcclosure(L, l_auth_authorization, 1);
    c.lua_setfield(L, -2, "refresh");

    return 1;
}

pub fn l_auth_headers(L: ?*c.lua_State) callconv(.c) c_int {
    var len: usize = 0;
    const token_ptr = c.lua_tolstring(L, upvalueIndex(1), &len);
    const token = token_ptr[0..len];
    c.lua_newtable(L);
    _ = c.lua_pushlstring(L, token.ptr, token.len);
    c.lua_setfield(L, -2, "authorization");
    return 1;
}

pub fn l_auth_authorization(L: ?*c.lua_State) callconv(.c) c_int {
    var len: usize = 0;
    const token_ptr = c.lua_tolstring(L, upvalueIndex(1), &len);
    const token = token_ptr[0..len];
    _ = c.lua_pushlstring(L, token.ptr, token.len);
    return 1;
}

pub fn l_zig(L: ?*c.lua_State) callconv(.c) c_int {
    const name = c.lua_tolstring(L, 2, null);
    if (name == null) {
        _ = c.luaL_error(L, "zig capability name required");
        unreachable;
    }
    const cap_name = std.mem.span(name);
    _ = getCapabilityString("zig", cap_name, "path") orelse {
        _ = c.luaL_error(L, "zig capability missing path");
        unreachable;
    };

    c.lua_newtable(L);
    c.lua_pushcfunction(L, l_zig_device_name);
    c.lua_setfield(L, -2, "device_name");
    return 1;
}

pub fn l_zig_device_name(L: ?*c.lua_State) callconv(.c) c_int {
    const device_id_ptr = c.lua_tolstring(L, 2, null);
    const device_id = if (device_id_ptr) |p| std.mem.span(p) else "";
    const vtable = lua_vtable.current_vtable.?;
    const ctx = lua_vtable.current_ctx.?;
    const allocator = vtable.allocator(ctx);
    const result = std.fmt.allocPrint(allocator, "device:{s}", .{device_id}) catch {
        _ = c.luaL_error(L, "out of memory");
        unreachable;
    };
    defer allocator.free(result);
    _ = c.lua_pushlstring(L, result.ptr, result.len);
    return 1;
}

pub fn l_get(L: ?*c.lua_State) callconv(.c) c_int {
    var key_len: usize = 0;
    const key_ptr = c.lua_tolstring(L, 2, &key_len) orelse {
        c.lua_pushnil(L);
        return 1;
    };
    const key = key_ptr[0..key_len];
    if (lua_vtable.current_vtable) |vtable| if (lua_vtable.current_ctx) |ctx| {
        if (vtable.state_get(ctx, key)) |value| {
            _ = c.lua_pushlstring(L, value.ptr, value.len);
            return 1;
        }
    };
    _ = c.lua_getfield(L, 1, "state");
    _ = c.lua_getfield(L, -1, @ptrCast(key_ptr));
    c.lua_remove(L, -2);
    return 1;
}

pub fn l_set(L: ?*c.lua_State) callconv(.c) c_int {
    var key_len: usize = 0;
    const key_ptr = c.lua_tolstring(L, 2, &key_len) orelse return 1;
    const key = key_ptr[0..key_len];
    if (lua_vtable.current_vtable) |vtable| if (lua_vtable.current_ctx) |ctx| {
        var value_len: usize = 0;
        const value_ptr = c.lua_tolstring(L, 3, &value_len);
        if (value_ptr != null) vtable.state_set(ctx, key, value_ptr[0..value_len]) catch {};
    };
    _ = c.lua_getfield(L, 1, "state");
    c.lua_pushvalue(L, 3);
    c.lua_setfield(L, -2, @ptrCast(key_ptr));
    c.lua_pop(L, 1);
    return 1;
}

pub fn l_debug(L: ?*c.lua_State) callconv(.c) c_int {
    const state_int: usize = @intFromPtr(L.?);
    var buf: [32]u8 = undefined;
    const state_text = std.fmt.bufPrint(&buf, "{x}", .{state_int}) catch "unknown";
    c.lua_newtable(L);
    _ = c.lua_pushlstring(L, state_text.ptr, state_text.len);
    c.lua_setfield(L, -2, "lua_state_id");
    c.lua_pushinteger(L, @intCast(lua_stats.debug_worker_counter));
    c.lua_setfield(L, -2, "worker_counter");
    return 1;
}

pub fn l_shared_counter(L: ?*c.lua_State) callconv(.c) c_int {
    const value = lua_stats.debug_shared_counter.fetchAdd(1, .monotonic) + 1;
    c.lua_pushinteger(L, @intCast(value));
    return 1;
}

pub fn l_worker_counter(L: ?*c.lua_State) callconv(.c) c_int {
    lua_stats.debug_worker_counter += 1;
    c.lua_pushinteger(L, @intCast(lua_stats.debug_worker_counter));
    return 1;
}

pub fn setClosure(L: ?*c.lua_State, name: [*c]const u8, func: c.lua_CFunction) void {
    c.lua_pushcfunction(L, func);
    c.lua_setfield(L, -2, name);
}

pub fn pushResponse(L: ?*c.lua_State, status: u16, content_type: []const u8, body: []const u8) c_int {
    c.lua_newtable(L);
    c.lua_pushinteger(L, status);
    c.lua_setfield(L, -2, "status");
    _ = c.lua_pushlstring(L, @ptrCast(content_type.ptr), content_type.len);
    c.lua_setfield(L, -2, "content_type");
    _ = c.lua_pushlstring(L, @ptrCast(body.ptr), body.len);
    c.lua_setfield(L, -2, "body");
    return 1;
}

pub fn getCapabilityString(kind: []const u8, name: []const u8, comptime field: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, kind, "http")) return lookupString(graph.capabilities.http, name, field);
    if (std.mem.eql(u8, kind, "auth")) return lookupString(graph.capabilities.auth, name, field);
    if (std.mem.eql(u8, kind, "zig")) {
        const value = lookupZig(graph.capabilities.zig, name) orelse return null;
        if (std.mem.eql(u8, field, "path")) return value;
    }
    return null;
}

pub fn getCapabilityInt(kind: []const u8, name: []const u8, comptime field: []const u8) ?i64 {
    if (std.mem.eql(u8, kind, "http")) return lookupInt(graph.capabilities.http, name, field);
    if (std.mem.eql(u8, kind, "auth")) return lookupInt(graph.capabilities.auth, name, field);
    return null;
}

pub fn lookupString(comptime T: type, name: []const u8, comptime field: []const u8) ?[]const u8 {
    const decls = comptime std.meta.declarations(T);
    inline for (decls) |decl| {
        if (std.mem.eql(u8, decl.name, name)) {
            const cap = @field(T, decl.name);
            const CapType = @TypeOf(cap);
            const info = @typeInfo(CapType);
            if (info == .pointer or info == .array) {
                return cap;
            }
            if (@hasField(CapType, field)) {
                return @field(cap, field);
            }
            return null;
        }
    }
    return null;
}

pub fn lookupInt(comptime T: type, name: []const u8, comptime field: []const u8) ?i64 {
    const decls = comptime std.meta.declarations(T);
    inline for (decls) |decl| {
        if (std.mem.eql(u8, decl.name, name)) {
            const cap = @field(T, decl.name);
            const CapType = @TypeOf(cap);
            if (@hasField(CapType, field)) {
                return @intCast(@field(cap, field));
            }
            return null;
        }
    }
    return null;
}

pub fn lookupZig(comptime T: type, name: []const u8) ?[]const u8 {
    const decls = comptime std.meta.declarations(T);
    inline for (decls) |decl| {
        if (std.mem.eql(u8, decl.name, name)) {
            const cap = @field(T, decl.name);
            return cap;
        }
    }
    return null;
}

// ============================================================

// --- WebSocket and topic bindings (docs/websockets.md) ------------------
// Methods of `ctx.ws` (self is the ws table) and `ctx:publish`. They act on
// the current context through the thread-local vtable like the others.

fn luaString(L: ?*c.lua_State, index: c_int) ?[]const u8 {
    var len: usize = 0;
    const ptr = c.lua_tolstring(L, index, &len) orelse return null;
    return ptr[0..len];
}

/// "binary" as the optional kind argument selects a binary message.
fn luaIsBinary(L: ?*c.lua_State, index: c_int) bool {
    const kind = luaString(L, index) orelse return false;
    return std.mem.eql(u8, kind, "binary");
}

fn currentWs(L: ?*c.lua_State, comptime what: []const u8) ?struct { vt: *const lua_vtable.VTable, ctx: *anyopaque } {
    const vt = lua_vtable.current_vtable orelse {
        _ = luaError(L, what ++ ": no active context", .{});
        return null;
    };
    const ctx = lua_vtable.current_ctx orelse {
        _ = luaError(L, what ++ ": no active context", .{});
        return null;
    };
    return .{ .vt = vt, .ctx = ctx };
}

/// ctx.ws:send(data[, "text"|"binary"])
pub fn l_ws_send(L: ?*c.lua_State) callconv(.c) c_int {
    const cur = currentWs(L, "ws:send") orelse return c.lua_error(L);
    const data = luaString(L, 2) orelse return luaError(L, "ws:send: expected a string", .{});
    cur.vt.ws_send(cur.ctx, luaIsBinary(L, 3), data) catch |err| return luaError(L, "ws:send failed: {s}", .{@errorName(err)});
    return 0;
}

/// ctx.ws:close([code[, reason]])
pub fn l_ws_close(L: ?*c.lua_State) callconv(.c) c_int {
    const cur = currentWs(L, "ws:close") orelse return c.lua_error(L);
    const code: u16 = if (c.lua_isnumber(L, 2) != 0) @intCast(@max(0, @min(65535, c.lua_tointegerx(L, 2, null)))) else 1000;
    cur.vt.ws_close(cur.ctx, code, luaString(L, 3) orelse "") catch |err| return luaError(L, "ws:close failed: {s}", .{@errorName(err)});
    return 0;
}

/// ctx.ws:subscribe(topic)
pub fn l_ws_subscribe(L: ?*c.lua_State) callconv(.c) c_int {
    const cur = currentWs(L, "ws:subscribe") orelse return c.lua_error(L);
    const topic = luaString(L, 2) orelse return luaError(L, "ws:subscribe: expected a topic string", .{});
    cur.vt.ws_subscribe(cur.ctx, topic) catch |err| return luaError(L, "ws:subscribe failed: {s}", .{@errorName(err)});
    return 0;
}

/// ctx.ws:unsubscribe(topic)
pub fn l_ws_unsubscribe(L: ?*c.lua_State) callconv(.c) c_int {
    const cur = currentWs(L, "ws:unsubscribe") orelse return c.lua_error(L);
    const topic = luaString(L, 2) orelse return luaError(L, "ws:unsubscribe: expected a topic string", .{});
    cur.vt.ws_unsubscribe(cur.ctx, topic) catch |err| return luaError(L, "ws:unsubscribe failed: {s}", .{@errorName(err)});
    return 0;
}

/// ctx.ws:get(key) -> string|nil  (per-connection state)
pub fn l_ws_get(L: ?*c.lua_State) callconv(.c) c_int {
    const cur = currentWs(L, "ws:get") orelse return c.lua_error(L);
    const key = luaString(L, 2) orelse return luaError(L, "ws:get: expected a key string", .{});
    if (cur.vt.ws_get(cur.ctx, key)) |value| {
        _ = c.lua_pushlstring(L, value.ptr, value.len);
    } else {
        c.lua_pushnil(L);
    }
    return 1;
}

/// ctx.ws:set(key, value)  (strings; encode structured data yourself)
pub fn l_ws_set(L: ?*c.lua_State) callconv(.c) c_int {
    const cur = currentWs(L, "ws:set") orelse return c.lua_error(L);
    const key = luaString(L, 2) orelse return luaError(L, "ws:set: expected a key string", .{});
    const value = luaString(L, 3) orelse return luaError(L, "ws:set: expected a string value", .{});
    cur.vt.ws_set(cur.ctx, key, value) catch |err| return luaError(L, "ws:set failed: {s}", .{@errorName(err)});
    return 0;
}

/// ctx:publish(topic, data[, "text"|"binary"]) -> delivered count. Works from
/// any route; inside a WebSocket route the sender is skipped.
pub fn l_publish(L: ?*c.lua_State) callconv(.c) c_int {
    const cur = currentWs(L, "publish") orelse return c.lua_error(L);
    const topic = luaString(L, 2) orelse return luaError(L, "publish: expected a topic string", .{});
    const data = luaString(L, 3) orelse return luaError(L, "publish: expected a string message", .{});
    const delivered = cur.vt.publish(cur.ctx, topic, luaIsBinary(L, 4), data) catch |err| return luaError(L, "publish failed: {s}", .{@errorName(err)});
    c.lua_pushinteger(L, @intCast(delivered));
    return 1;
}

// --- Timers, tasks and outgoing WebSockets (docs/lifecycle.md) ---------
// Process-wide services: they do not depend on the calling context, so they
// work from routes, WebSocket events, hooks, timers and client events alike.

fn currentServices(L: ?*c.lua_State, comptime what: []const u8) *const lua_vtable.Services {
    return lua_vtable.services orelse {
        _ = luaError(L, what ++ ": not available here (no running server)", .{});
        unreachable;
    };
}

fn luaMilliseconds(L: ?*c.lua_State, index: c_int, comptime what: []const u8) u32 {
    const is_number = c.lua_isnumber(L, index) != 0 and c.lua_type(L, index) == c.LUA_TNUMBER;
    const value: f64 = if (is_number) lua_abi.toNumber(L, index) else -1;
    if (!is_number or !std.math.isFinite(value) or value < 0 or value > 2147483647) {
        _ = luaError(L, what ++ ": expected milliseconds between 0 and 2147483647", .{});
        unreachable;
    }
    return @intFromFloat(value);
}

fn luaId(L: ?*c.lua_State, index: c_int, comptime what: []const u8) u64 {
    const is_number = c.lua_type(L, index) == c.LUA_TNUMBER;
    const value: i64 = if (is_number) @intCast(lua_abi.toInteger(L, index)) else -1;
    if (value < 0) {
        _ = luaError(L, what ++ ": expected an id (integer)", .{});
        unreachable;
    }
    return @intCast(value);
}

fn scheduleTask(L: ?*c.lua_State, repeating: bool) c_int {
    const what = if (repeating) "ctx:every" else "ctx:after";
    const services = currentServices(L, "ctx:after/every");
    const ms = luaMilliseconds(L, 2, "ctx:after/every");
    if (repeating and ms == 0) return luaError(L, "{s}: the interval must be at least 1 ms", .{what});
    const name = luaString(L, 3) orelse return luaError(L, "{s}: expected a task name (app:task)", .{what});
    const data = if (c.lua_isnoneornil(L, 4)) "" else luaString(L, 4) orelse return luaError(L, "{s}: data must be a string", .{what});
    const id = services.after(ms, if (repeating) ms else 0, name, data) catch |err| {
        if (err == error.UnknownTask) return luaError(L, "{s}: no task named '{s}' (declare it with app:task)", .{ what, name });
        return luaError(L, "{s} failed: {s}", .{ what, @errorName(err) });
    };
    c.lua_pushinteger(L, @intCast(id));
    return 1;
}

/// ctx:after(ms, task_name[, data]) -> timer id
pub fn l_after(L: ?*c.lua_State) callconv(.c) c_int {
    return scheduleTask(L, false);
}

/// ctx:every(ms, task_name[, data]) -> timer id
pub fn l_every(L: ?*c.lua_State) callconv(.c) c_int {
    return scheduleTask(L, true);
}

/// ctx:cancel(timer_id) -> true when it was pending or running
pub fn l_cancel(L: ?*c.lua_State) callconv(.c) c_int {
    const services = currentServices(L, "ctx:cancel");
    c.lua_pushboolean(L, if (services.cancel(luaId(L, 2, "ctx:cancel"))) 1 else 0);
    return 1;
}

const max_pairs = 32;

/// Reads `{ [string] = string }` at `table_index`'s field `field` into `out`.
fn stringPairs(L: ?*c.lua_State, table_index: c_int, field: [:0]const u8, out: *[max_pairs]lua_vtable.Pair, comptime what: []const u8) usize {
    _ = c.lua_getfield(L, table_index, field.ptr);
    defer c.lua_pop(L, 1);
    if (c.lua_isnil(L, -1)) return 0;
    if (!c.lua_istable(L, -1)) {
        _ = luaError(L, what ++ ": {s} must be a table of strings", .{field});
        unreachable;
    }
    const index = c.lua_gettop(L);
    var n: usize = 0;
    c.lua_pushnil(L);
    while (c.lua_next(L, index) != 0) {
        if (c.lua_type(L, -2) != c.LUA_TSTRING or c.lua_isstring(L, -1) == 0) {
            _ = luaError(L, what ++ ": {s} must map strings to strings", .{field});
            unreachable;
        }
        if (n == max_pairs) {
            _ = luaError(L, what ++ ": at most 32 entries in {s}", .{field});
            unreachable;
        }
        // Keys and values stay referenced by the table, which stays on the
        // stack until this binding returns.
        out[n] = .{ .key = luaString(L, -2).?, .value = luaString(L, -1).? };
        n += 1;
        c.lua_pop(L, 1);
    }
    return n;
}

/// ctx:ws_connect(client_name, url[, { headers = {...}, state = {...} }])
/// -> id, or nil and a reason ("too many connections", "shutting down")
pub fn l_ws_connect(L: ?*c.lua_State) callconv(.c) c_int {
    const services = currentServices(L, "ctx:ws_connect");
    const name = luaString(L, 2) orelse return luaError(L, "ctx:ws_connect: expected a client name (app:ws_client)", .{});
    const url = luaString(L, 3) orelse return luaError(L, "ctx:ws_connect: expected a ws:// URL", .{});
    var headers: [max_pairs]lua_vtable.Pair = undefined;
    var state: [max_pairs]lua_vtable.Pair = undefined;
    var header_count: usize = 0;
    var state_count: usize = 0;
    if (!c.lua_isnoneornil(L, 4)) {
        if (!c.lua_istable(L, 4)) return luaError(L, "ctx:ws_connect: options must be a table", .{});
        header_count = stringPairs(L, 4, "headers", &headers, "ctx:ws_connect");
        // Pushed values must stay alive: keep the options table referenced.
        state_count = stringPairs(L, 4, "state", &state, "ctx:ws_connect");
    }
    const id = services.ws_connect(name, url, headers[0..header_count], state[0..state_count]) catch |err| switch (err) {
        error.TooManyConnections => {
            c.lua_pushnil(L);
            _ = c.lua_pushstring(L, "too many connections");
            return 2;
        },
        error.ShuttingDown => {
            c.lua_pushnil(L);
            _ = c.lua_pushstring(L, "shutting down");
            return 2;
        },
        error.UnknownClient => return luaError(L, "ctx:ws_connect: no WebSocket client named '{s}' (declare it with app:ws_client)", .{name}),
        error.TlsUnsupported => return luaError(L, "ctx:ws_connect: wss:// is not supported (no TLS); use ws://", .{}),
        error.BadUrl => return luaError(L, "ctx:ws_connect: not a ws:// URL: {s}", .{url[0..@min(url.len, 128)]}),
        else => return luaError(L, "ctx:ws_connect failed: {s}", .{@errorName(err)}),
    };
    c.lua_pushinteger(L, @intCast(id));
    return 1;
}

/// ctx:ws_send(id, data[, "text"|"binary"]) -> true, or false and "closed"
pub fn l_ws_send_to(L: ?*c.lua_State) callconv(.c) c_int {
    const services = currentServices(L, "ctx:ws_send");
    const id = luaId(L, 2, "ctx:ws_send");
    const data = luaString(L, 3) orelse return luaError(L, "ctx:ws_send: expected a string", .{});
    const sent = services.ws_send(id, luaIsBinary(L, 4), data) catch |err| switch (err) {
        error.MessageTooBig => return luaError(L, "ctx:ws_send: message larger than max_message_bytes", .{}),
        else => return pushClosed(L, "closed"),
    };
    if (!sent) return pushClosed(L, "closed");
    c.lua_pushboolean(L, 1);
    return 1;
}

/// ctx:ws_close(id[, code[, reason]]) -> true when that WebSocket was open
pub fn l_ws_close_to(L: ?*c.lua_State) callconv(.c) c_int {
    const services = currentServices(L, "ctx:ws_close");
    const id = luaId(L, 2, "ctx:ws_close");
    const code: u16 = if (c.lua_isnumber(L, 3) != 0) @intCast(@max(0, @min(65535, lua_abi.toInteger(L, 3)))) else 1000;
    const closed = services.ws_close(id, code, luaString(L, 4) orelse "") catch |err| return luaError(L, "ctx:ws_close failed: {s}", .{@errorName(err)});
    c.lua_pushboolean(L, if (closed) 1 else 0);
    return 1;
}

// --- Streaming and Server-Sent Events (docs/streaming.md) ----------------
// Writes return true, or false and "closed" once the client has gone away,
// so producer loops can stop; other failures raise.

fn pushClosed(L: ?*c.lua_State, reason: [:0]const u8) c_int {
    c.lua_pushboolean(L, 0);
    _ = c.lua_pushstring(L, reason.ptr);
    return 2;
}

fn optionalU32Field(L: ?*c.lua_State, table_index: c_int, field: [:0]const u8) ?u32 {
    _ = c.lua_getfield(L, table_index, field.ptr);
    defer c.lua_pop(L, 1);
    if (c.lua_isnumber(L, -1) == 0) return null;
    const value = c.lua_tointegerx(L, -1, null);
    if (value < 0) return null;
    return @intCast(@min(value, std.math.maxInt(u32)));
}

fn headersField(L: ?*c.lua_State, table_index: c_int) !ResponseHeaders {
    _ = c.lua_getfield(L, table_index, "headers");
    defer c.lua_pop(L, 1);
    if (c.lua_istable(L, -1) == false) return .{};
    return parseHeadersTable(L, absoluteIndex(L, -1));
}

/// ctx:stream(status, content_type[, { headers = {...}, length = n }]) -> writer
pub fn l_stream(L: ?*c.lua_State) callconv(.c) c_int {
    const cur = currentWs(L, "stream") orelse return c.lua_error(L);
    const status: u16 = @intCast(@max(100, @min(599, c.luaL_checkinteger(L, 2))));
    const content_type = luaString(L, 3) orelse "application/octet-stream";
    var headers: ResponseHeaders = .{};
    var length: ?u64 = null;
    if (c.lua_istable(L, 4)) {
        headers = headersField(L, 4) catch |err| return luaError(L, "stream: invalid headers: {s}", .{@errorName(err)});
        _ = c.lua_getfield(L, 4, "length");
        if (c.lua_isnumber(L, -1) != 0) length = @intCast(@max(0, c.lua_tointegerx(L, -1, null)));
        c.lua_pop(L, 1);
    }
    cur.vt.begin_stream_with(cur.ctx, status, content_type, length, headers.slice()) catch |err| {
        if (err == error.ClientDisconnected) {
            lua_vtable.markResponded();
            return pushClosed(L, "closed");
        }
        return luaError(L, "stream failed: {s}", .{@errorName(err)});
    };
    // The handler's return value must not become a second response.
    lua_vtable.markResponded();
    c.lua_newtable(L);
    pushMethod(L, "write", l_stream_obj_write);
    pushMethod(L, "close", l_stream_obj_close);
    return 1;
}

/// writer:write(chunk) -> true | false, "closed"
pub fn l_stream_obj_write(L: ?*c.lua_State) callconv(.c) c_int {
    const cur = currentWs(L, "stream:write") orelse return c.lua_error(L);
    const chunk = luaString(L, 2) orelse return luaError(L, "stream:write: expected a string", .{});
    cur.vt.write_chunk(cur.ctx, chunk) catch |err| {
        if (err == error.ClientDisconnected) return pushClosed(L, "closed");
        return luaError(L, "stream:write failed: {s}", .{@errorName(err)});
    };
    c.lua_pushboolean(L, 1);
    return 1;
}

/// writer:close() -> true | false, "closed"
pub fn l_stream_obj_close(L: ?*c.lua_State) callconv(.c) c_int {
    const cur = currentWs(L, "stream:close") orelse return c.lua_error(L);
    cur.vt.end_stream(cur.ctx) catch |err| {
        if (err == error.ClientDisconnected) return pushClosed(L, "closed");
        return luaError(L, "stream:close failed: {s}", .{@errorName(err)});
    };
    c.lua_pushboolean(L, 1);
    return 1;
}

/// ctx:send_file(path[, { content_type, download_name, headers }])
///   -> true | false, "not found" | false, "closed"
pub fn l_send_file(L: ?*c.lua_State) callconv(.c) c_int {
    const cur = currentWs(L, "send_file") orelse return c.lua_error(L);
    const path = luaString(L, 2) orelse return luaError(L, "send_file: expected a path", .{});
    var content_type: []const u8 = "";
    var download_name: []const u8 = "";
    var headers: ResponseHeaders = .{};
    if (c.lua_istable(L, 3)) {
        content_type = optionalStringField(L, 3, "content_type") orelse "";
        download_name = optionalStringField(L, 3, "download_name") orelse "";
        headers = headersField(L, 3) catch |err| return luaError(L, "send_file: invalid headers: {s}", .{@errorName(err)});
    }
    cur.vt.send_file(cur.ctx, path, content_type, download_name, headers.slice()) catch |err| switch (err) {
        // Nothing was sent: the handler answers (e.g. 404).
        error.FileNotFound, error.NotAFile, error.IsDir => return pushClosed(L, "not found"),
        error.ClientDisconnected => {
            lua_vtable.markResponded();
            return pushClosed(L, "closed");
        },
        else => return luaError(L, "send_file failed: {s}", .{@errorName(err)}),
    };
    lua_vtable.markResponded();
    c.lua_pushboolean(L, 1);
    return 1;
}

/// ctx:form() -> form | nil, "rejected"
/// form.fields: name -> first value; form.field_list: { {name, value}... };
/// form.files: { {field, filename, content_type, size, path, index}... };
/// form:save(file, dest) -> true | nil, message. A rejected body already got
/// its 413/400/415 response: the handler should return.
pub fn l_form(L: ?*c.lua_State) callconv(.c) c_int {
    const cur = currentWs(L, "form") orelse return c.lua_error(L);
    const view = cur.vt.form(cur.ctx) catch |err| switch (err) {
        error.MultipartRejected => {
            lua_vtable.markResponded();
            c.lua_pushnil(L);
            _ = c.lua_pushstring(L, "rejected");
            return 2;
        },
        error.MultipartNotDeclared => return luaError(L, "form: this route does not declare `multipart = {{...}}`", .{}),
        else => return luaError(L, "form failed: {s}", .{@errorName(err)}),
    };
    c.lua_newtable(L); // form
    c.lua_newtable(L); // fields
    var i: usize = view.fields.len;
    while (i > 0) { // reversed so the first value wins
        i -= 1;
        const f = view.fields[i];
        _ = c.lua_pushlstring(L, @ptrCast(f.name.ptr), f.name.len);
        _ = c.lua_pushlstring(L, @ptrCast(f.value.ptr), f.value.len);
        c.lua_settable(L, -3);
    }
    c.lua_setfield(L, -2, "fields");
    c.lua_newtable(L); // field_list
    for (view.fields, 1..) |f, n| {
        c.lua_newtable(L);
        _ = c.lua_pushlstring(L, @ptrCast(f.name.ptr), f.name.len);
        c.lua_setfield(L, -2, "name");
        _ = c.lua_pushlstring(L, @ptrCast(f.value.ptr), f.value.len);
        c.lua_setfield(L, -2, "value");
        c.lua_rawseti(L, -2, @intCast(n));
    }
    c.lua_setfield(L, -2, "field_list");
    c.lua_newtable(L); // files
    for (view.files, 1..) |f, n| {
        c.lua_newtable(L);
        _ = c.lua_pushlstring(L, @ptrCast(f.field.ptr), f.field.len);
        c.lua_setfield(L, -2, "field");
        _ = c.lua_pushlstring(L, @ptrCast(f.filename.ptr), f.filename.len);
        c.lua_setfield(L, -2, "filename");
        _ = c.lua_pushlstring(L, @ptrCast(f.content_type.ptr), f.content_type.len);
        c.lua_setfield(L, -2, "content_type");
        _ = c.lua_pushlstring(L, @ptrCast(f.path.ptr), f.path.len);
        c.lua_setfield(L, -2, "path");
        c.lua_pushinteger(L, @intCast(f.size));
        c.lua_setfield(L, -2, "size");
        c.lua_pushinteger(L, @intCast(n));
        c.lua_setfield(L, -2, "index");
        c.lua_rawseti(L, -2, @intCast(n));
    }
    c.lua_setfield(L, -2, "files");
    pushMethod(L, "save", l_form_save);
    return 1;
}

/// form:save(file | index, dest) -> true | nil, message
pub fn l_form_save(L: ?*c.lua_State) callconv(.c) c_int {
    const cur = currentWs(L, "form:save") orelse return c.lua_error(L);
    var index: c.lua_Integer = 0;
    if (c.lua_istable(L, 2)) {
        _ = c.lua_getfield(L, 2, "index");
        index = c.lua_tointegerx(L, -1, null);
        c.lua_pop(L, 1);
    } else index = c.lua_tointegerx(L, 2, null);
    if (index < 1) return luaError(L, "form:save: expected a file from form.files", .{});
    const dest = luaString(L, 3) orelse return luaError(L, "form:save: expected a destination path", .{});
    cur.vt.form_save(cur.ctx, @intCast(index - 1), dest) catch |err| {
        c.lua_pushnil(L);
        _ = c.lua_pushstring(L, @errorName(err));
        return 2;
    };
    c.lua_pushboolean(L, 1);
    return 1;
}

/// ctx:sse([{ keepalive_ms, retry_ms }]) -> event stream
pub fn l_sse(L: ?*c.lua_State) callconv(.c) c_int {
    const cur = currentWs(L, "sse") orelse return c.lua_error(L);
    var keepalive_ms: u32 = 15_000;
    var retry_ms: ?u32 = null;
    if (c.lua_istable(L, 2)) {
        keepalive_ms = optionalU32Field(L, 2, "keepalive_ms") orelse keepalive_ms;
        retry_ms = optionalU32Field(L, 2, "retry_ms");
    }
    cur.vt.sse_begin(cur.ctx, keepalive_ms, retry_ms) catch |err| {
        if (err == error.ClientDisconnected) {
            lua_vtable.markResponded();
            return pushClosed(L, "closed");
        }
        return luaError(L, "sse failed: {s}", .{@errorName(err)});
    };
    lua_vtable.markResponded();
    c.lua_newtable(L);
    pushMethod(L, "send", l_sse_send);
    pushMethod(L, "comment", l_sse_comment);
    pushMethod(L, "subscribe", l_sse_subscribe);
    pushMethod(L, "unsubscribe", l_sse_unsubscribe);
    pushMethod(L, "next", l_sse_next);
    pushMethod(L, "closed", l_sse_closed);
    return 1;
}

/// sse:send(data[, { event, id, retry }]) -> true | false, "closed"
pub fn l_sse_send(L: ?*c.lua_State) callconv(.c) c_int {
    const cur = currentWs(L, "sse:send") orelse return c.lua_error(L);
    const data = luaString(L, 2) orelse return luaError(L, "sse:send: expected a string", .{});
    var event: []const u8 = "";
    var id: []const u8 = "";
    var retry: ?u32 = null;
    if (c.lua_istable(L, 3)) {
        event = optionalStringField(L, 3, "event") orelse "";
        id = optionalStringField(L, 3, "id") orelse "";
        retry = optionalU32Field(L, 3, "retry");
    }
    cur.vt.sse_send(cur.ctx, data, event, id, retry) catch |err| {
        if (err == error.ClientDisconnected) return pushClosed(L, "closed");
        return luaError(L, "sse:send failed: {s}", .{@errorName(err)});
    };
    c.lua_pushboolean(L, 1);
    return 1;
}

/// sse:comment([text]) -> true | false, "closed"
pub fn l_sse_comment(L: ?*c.lua_State) callconv(.c) c_int {
    const cur = currentWs(L, "sse:comment") orelse return c.lua_error(L);
    cur.vt.sse_comment(cur.ctx, luaString(L, 2) orelse "") catch |err| {
        if (err == error.ClientDisconnected) return pushClosed(L, "closed");
        return luaError(L, "sse:comment failed: {s}", .{@errorName(err)});
    };
    c.lua_pushboolean(L, 1);
    return 1;
}

pub fn l_sse_subscribe(L: ?*c.lua_State) callconv(.c) c_int {
    const cur = currentWs(L, "sse:subscribe") orelse return c.lua_error(L);
    const topic = luaString(L, 2) orelse return luaError(L, "sse:subscribe: expected a topic string", .{});
    cur.vt.sse_subscribe(cur.ctx, topic) catch |err| return luaError(L, "sse:subscribe failed: {s}", .{@errorName(err)});
    return 0;
}

pub fn l_sse_unsubscribe(L: ?*c.lua_State) callconv(.c) c_int {
    const cur = currentWs(L, "sse:unsubscribe") orelse return c.lua_error(L);
    const topic = luaString(L, 2) orelse return luaError(L, "sse:unsubscribe: expected a topic string", .{});
    cur.vt.sse_unsubscribe(cur.ctx, topic) catch |err| return luaError(L, "sse:unsubscribe failed: {s}", .{@errorName(err)});
    return 0;
}

/// sse:next([timeout_ms]) -> data, topic, kind
///   | nil, "timeout" | nil, "closed" | nil, "lagging"
pub fn l_sse_next(L: ?*c.lua_State) callconv(.c) c_int {
    const cur = currentWs(L, "sse:next") orelse return c.lua_error(L);
    const timeout: ?u32 = if (c.lua_isnumber(L, 2) != 0) @intCast(@max(0, @min(std.math.maxInt(u32), c.lua_tointegerx(L, 2, null)))) else null;
    const message = cur.vt.sse_next(cur.ctx, timeout) catch |err| switch (err) {
        error.ClientDisconnected => {
            c.lua_pushnil(L);
            _ = c.lua_pushstring(L, "closed");
            return 2;
        },
        error.SubscriberLagging => {
            c.lua_pushnil(L);
            _ = c.lua_pushstring(L, "lagging");
            return 2;
        },
        else => return luaError(L, "sse:next failed: {s}", .{@errorName(err)}),
    };
    if (message) |m| {
        _ = c.lua_pushlstring(L, m.data.ptr, m.data.len);
        _ = c.lua_pushlstring(L, m.topic.ptr, m.topic.len);
        _ = c.lua_pushstring(L, if (m.binary) "binary" else "text");
        return 3;
    }
    c.lua_pushnil(L);
    _ = c.lua_pushstring(L, "timeout");
    return 2;
}

/// sse:closed() -> boolean
pub fn l_sse_closed(L: ?*c.lua_State) callconv(.c) c_int {
    const cur = currentWs(L, "sse:closed") orelse return c.lua_error(L);
    c.lua_pushboolean(L, @intFromBool(cur.vt.sse_closed(cur.ctx)));
    return 1;
}
