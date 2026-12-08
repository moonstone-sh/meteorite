const std = @import("std");
const c_imports = @import("c_imports.zig");
const c = c_imports.c;
const lua_abi = @import("lua_abi.zig");
const lua_bindings = @import("lua_bindings.zig");
const lua_vtable = @import("lua_vtable.zig");
const context_helpers = @import("context_helpers.zig");

const LUA_OK = lua_abi.LUA_OK;
const pcall = lua_abi.pcall;
const VTable = lua_vtable.VTable;

const l_text = lua_bindings.l_text;
const l_json = lua_bindings.l_json;
const l_bytes = lua_bindings.l_bytes;
const l_body = lua_bindings.l_body;
const l_target = lua_bindings.l_target;
const l_path = lua_bindings.l_path;
const l_route_id = lua_bindings.l_route_id;
const l_redirect = lua_bindings.l_redirect;
const l_param = lua_bindings.l_param;
const l_message = lua_bindings.l_message;
const l_metadata = lua_bindings.l_metadata;
const l_peer = lua_bindings.l_peer;
const l_query = lua_bindings.l_query;
const l_query_all = lua_bindings.l_query_all;
const l_header = lua_bindings.l_header;
const l_request_id = lua_bindings.l_request_id;
const l_cookie = lua_bindings.l_cookie;
const l_set_cookie = lua_bindings.l_set_cookie;
const l_http = lua_bindings.l_http;
const l_auth = lua_bindings.l_auth;
const l_ws_send = lua_bindings.l_ws_send;
const l_ws_close = lua_bindings.l_ws_close;
const l_ws_subscribe = lua_bindings.l_ws_subscribe;
const l_ws_unsubscribe = lua_bindings.l_ws_unsubscribe;
const l_ws_get = lua_bindings.l_ws_get;
const l_ws_set = lua_bindings.l_ws_set;
const l_publish = lua_bindings.l_publish;
const l_after = lua_bindings.l_after;
const l_every = lua_bindings.l_every;
const l_cancel = lua_bindings.l_cancel;
const l_ws_connect = lua_bindings.l_ws_connect;
const l_ws_send_to = lua_bindings.l_ws_send_to;
const l_ws_close_to = lua_bindings.l_ws_close_to;
const l_stream = lua_bindings.l_stream;
const l_send_file = lua_bindings.l_send_file;
const l_form = lua_bindings.l_form;
const l_sse = lua_bindings.l_sse;
const l_zig = lua_bindings.l_zig;
const l_get = lua_bindings.l_get;
const l_set = lua_bindings.l_set;
const l_debug = lua_bindings.l_debug;
const l_shared_counter = lua_bindings.l_shared_counter;
const l_worker_counter = lua_bindings.l_worker_counter;
const pushMethod = lua_bindings.pushMethod;

/// Pushes what a context helper chunk returns, compiled once per Lua state and
/// kept in its registry: compiling them for every request cost far more than
/// the handlers (a cached-runtime inline route ran ~400 µs per request instead
/// of a few). The chunks keep only constant tables in their upvalues, so
/// sharing the result across requests on one state is safe. Returns false
/// (nothing pushed) if the chunk fails.
fn pushHelper(L: *c.lua_State, comptime name: []const u8, comptime source: [:0]const u8) bool {
    const key = "meteorite.ctx_helper." ++ name;
    // lua_getfield returns the type from Lua 5.3 on, nothing in LuaJIT.
    _ = c.lua_getfield(L, c.LUA_REGISTRYINDEX, key);
    if (c.lua_type(L, -1) != c.LUA_TNIL) return true;
    c.lua_pop(L, 1);
    if (c.luaL_loadstring(L, source.ptr) != LUA_OK) {
        c.lua_pop(L, 1);
        return false;
    }
    if (pcall(L, 0, 1, 0) != LUA_OK) {
        c.lua_pop(L, 1);
        return false;
    }
    c.lua_pushvalue(L, -1);
    c.lua_setfield(L, c.LUA_REGISTRYINDEX, key);
    return true;
}

fn pushJsonBodyMethod(L: *c.lua_State) void {
    if (pushHelper(L, "json_body_helper", context_helpers.json_body_helper)) c.lua_setfield(L, -2, "json_body");
}

fn pushFormBodyMethod(L: *c.lua_State) void {
    if (pushHelper(L, "form_body_helper", context_helpers.form_body_helper)) c.lua_setfield(L, -2, "form_body");
}

fn pushSecureHeadersMethod(L: *c.lua_State) void {
    if (pushHelper(L, "secure_headers_helper", context_helpers.secure_headers_helper)) c.lua_setfield(L, -2, "secure_headers");
}

fn pushCorsHeadersMethod(L: *c.lua_State) void {
    if (pushHelper(L, "cors_headers_helper", context_helpers.cors_headers_helper)) c.lua_setfield(L, -2, "cors_headers");
}

fn pushServerTimingMethods(L: *c.lua_State) void {
    if (!pushHelper(L, "server_timing_helper", context_helpers.server_timing_helper)) return;
    _ = c.lua_getfield(L, -1, "headers");
    c.lua_setfield(L, -3, "server_timing");
    _ = c.lua_getfield(L, -1, "stage");
    c.lua_setfield(L, -3, "timing_stage");
    c.lua_pop(L, 1);
}

fn pushConstantTimeEqualMethod(L: *c.lua_State) void {
    if (pushHelper(L, "constant_time_equal_helper", context_helpers.constant_time_equal_helper)) c.lua_setfield(L, -2, "constant_time_equal");
}

fn pushBasicAuthMethod(L: *c.lua_State) void {
    if (pushHelper(L, "basic_auth_helper", context_helpers.basic_auth_helper)) c.lua_setfield(L, -2, "basic_auth");
}

fn pushBearerTokenMethod(L: *c.lua_State) void {
    if (pushHelper(L, "bearer_token_helper", context_helpers.bearer_token_helper)) c.lua_setfield(L, -2, "bearer_token");
}

fn pushSafeHeaderMethods(L: *c.lua_State) void {
    if (!pushHelper(L, "safe_header_helper", context_helpers.safe_header_helper)) return;
    _ = c.lua_getfield(L, -1, "one");
    c.lua_setfield(L, -3, "safe_header");
    _ = c.lua_getfield(L, -1, "many");
    c.lua_setfield(L, -3, "safe_headers");
    c.lua_pop(L, 1);
}

fn pushLogMethod(L: *c.lua_State) void {
    if (pushHelper(L, "log_helper", context_helpers.log_helper)) c.lua_setfield(L, -2, "log");
}

/// Fields a request context table gets (methods, params, query, ws, state, scope).
const context_fields = 64;

fn pushCoreContextMethods(L: *c.lua_State) void {
    pushMethod(L, "text", l_text);
    pushMethod(L, "json", l_json);
    pushMethod(L, "bytes", l_bytes);
    pushMethod(L, "body", l_body);
    pushMethod(L, "target", l_target);
    pushMethod(L, "path", l_path);
    pushMethod(L, "route_id", l_route_id);
    pushMethod(L, "redirect", l_redirect);
    pushJsonBodyMethod(L);
    pushFormBodyMethod(L);
    pushSecureHeadersMethod(L);
    pushCorsHeadersMethod(L);
    pushServerTimingMethods(L);
    pushConstantTimeEqualMethod(L);
    pushBasicAuthMethod(L);
    pushBearerTokenMethod(L);
    pushSafeHeaderMethods(L);
    pushLogMethod(L);
    pushMethod(L, "param", l_param);
    pushMethod(L, "message", l_message);
    pushMethod(L, "metadata", l_metadata);
    pushMethod(L, "peer", l_peer);
    pushMethod(L, "query", l_query);
    pushMethod(L, "query_all", l_query_all);
    pushMethod(L, "header", l_header);
    pushMethod(L, "request_id", l_request_id);
    pushMethod(L, "cookie", l_cookie);
    pushMethod(L, "set_cookie", l_set_cookie);
    pushMethod(L, "http", l_http);
    pushMethod(L, "auth", l_auth);
    pushMethod(L, "zig", l_zig);
    pushMethod(L, "get", l_get);
    pushMethod(L, "set", l_set);
    pushMethod(L, "debug", l_debug);
    pushMethod(L, "shared_counter", l_shared_counter);
    pushMethod(L, "worker_counter", l_worker_counter);
    pushMethod(L, "publish", l_publish);
    // Timers, tasks and outgoing WebSockets (docs/lifecycle.md).
    pushMethod(L, "after", l_after);
    pushMethod(L, "every", l_every);
    pushMethod(L, "cancel", l_cancel);
    pushMethod(L, "ws_connect", l_ws_connect);
    pushMethod(L, "ws_send", l_ws_send_to);
    pushMethod(L, "ws_close", l_ws_close_to);
    pushMethod(L, "stream", l_stream);
    pushMethod(L, "send_file", l_send_file);
    pushMethod(L, "form", l_form);
    pushMethod(L, "sse", l_sse);
}

/// `ctx.ws` for WebSocket routes: the event and per-connection methods.
fn pushWebSocketTable(L: *c.lua_State, ctx: anytype, vtable: *const VTable) void {
    const info = vtable.ws_info(ctx) orelse return;
    c.lua_newtable(L);
    _ = c.lua_pushlstring(L, @ptrCast(info.event.ptr), info.event.len);
    c.lua_setfield(L, -2, "event");
    _ = c.lua_pushlstring(L, @ptrCast(info.data.ptr), info.data.len);
    c.lua_setfield(L, -2, "data");
    _ = c.lua_pushstring(L, if (info.binary) "binary" else "text");
    c.lua_setfield(L, -2, "kind");
    if (info.close_code) |code| {
        c.lua_pushinteger(L, code);
        c.lua_setfield(L, -2, "code");
        _ = c.lua_pushlstring(L, @ptrCast(info.close_reason.ptr), info.close_reason.len);
        c.lua_setfield(L, -2, "reason");
    }
    if (std.mem.eql(u8, info.event, "error")) {
        _ = c.lua_pushlstring(L, @ptrCast(info.data.ptr), info.data.len);
        c.lua_setfield(L, -2, "error");
    }
    c.lua_pushinteger(L, @intCast(info.id));
    c.lua_setfield(L, -2, "id");
    pushMethod(L, "send", l_ws_send);
    pushMethod(L, "close", l_ws_close);
    pushMethod(L, "subscribe", l_ws_subscribe);
    pushMethod(L, "unsubscribe", l_ws_unsubscribe);
    pushMethod(L, "get", l_ws_get);
    pushMethod(L, "set", l_ws_set);
    c.lua_setfield(L, -2, "ws");
}

/// Push a validated request value using the Lua type its declared schema kind
/// implies, so a handler observes what the generated LuaCATS types promise
/// (`---@field id integer`, `---@field active boolean`) instead of a string.
///
/// Validation (`request_validation.zig`) has already proven the raw bytes parse
/// for this kind, so the parses below are expected to succeed. They are still
/// written to fall back to the raw string rather than fabricate a value: a
/// coercion bug must never silently invent a number a request did not contain.
fn pushSchemaValue(L: *c.lua_State, kind: anytype, value: []const u8) void {
    switch (kind) {
        .u64 => {
            const parsed = std.fmt.parseInt(u64, value, 10) catch {
                _ = c.lua_pushlstring(L, @ptrCast(value.ptr), value.len);
                return;
            };
            // lua_Integer is i64; a u64 above that range would wrap to a
            // negative number, so keep the exact string instead of lying.
            if (parsed > std.math.maxInt(i64)) {
                _ = c.lua_pushlstring(L, @ptrCast(value.ptr), value.len);
                return;
            }
            c.lua_pushinteger(L, @intCast(parsed));
        },
        .i32 => {
            const parsed = std.fmt.parseInt(i32, value, 10) catch {
                _ = c.lua_pushlstring(L, @ptrCast(value.ptr), value.len);
                return;
            };
            c.lua_pushinteger(L, @intCast(parsed));
        },
        .bool => {
            // request_validation.zig accepts exactly these four spellings.
            const truthy = std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "1");
            c.lua_pushboolean(L, if (truthy) 1 else 0);
        },
        else => {
            _ = c.lua_pushlstring(L, @ptrCast(value.ptr), value.len);
        },
    }
}

/// Look up the declared schema kind for a path param by name and push the
/// capture coerced to it. Falls back to a plain string when the route declares
/// no schema for that capture (e.g. an undeclared wildcard segment).
fn pushParamValue(L: *c.lua_State, ctx: anytype, name: []const u8, value: []const u8) void {
    if (@hasField(@TypeOf(ctx.*), "route") and @hasField(@TypeOf(ctx.route), "params")) {
        for (ctx.route.params) |spec| {
            if (std.mem.eql(u8, spec.name, name)) {
                pushSchemaValue(L, spec.kind, value);
                return;
            }
        }
    }
    _ = c.lua_pushlstring(L, @ptrCast(value.ptr), value.len);
}

/// Build the `params` table from the matched path captures. Always emitted
/// (empty when the route declares no params) so `c.params.x` can never raise
/// "attempt to index field 'params' (a nil value)".
fn pushParamsTable(L: *c.lua_State, ctx: anytype, vtable: *const VTable) void {
    if (!@hasField(@TypeOf(ctx.*), "captures")) return;
    c.lua_newtable(L);
    const captures = ctx.captures;
    for (captures.items[0..captures.len]) |item| {
        // vtable.param decodes percent escapes, exactly as c:param() does.
        pushParamValue(L, ctx, item.name, vtable.param(ctx, item.name) orelse item.value);
        c.lua_setfield(L, -2, @ptrCast(item.name.ptr));
    }
    c.lua_setfield(L, -2, "params");
}

/// Build the `query` table from the route's declared query schema. A missing
/// optional query param is deliberately left unset so it reads back as a real
/// Lua `nil`, matching the `|nil` in the generated types.
fn pushQueryTable(L: *c.lua_State, ctx: anytype, vtable: *const VTable) void {
    if (!(@hasField(@TypeOf(ctx.*), "route") and @hasField(@TypeOf(ctx.route), "query"))) return;
    c.lua_newtable(L);
    for (ctx.route.query) |spec| {
        if (vtable.query(ctx, spec.name)) |value| {
            pushSchemaValue(L, spec.kind, value);
            c.lua_setfield(L, -2, @ptrCast(spec.name.ptr));
        }
    }
    c.lua_newtable(L);
    c.lua_pushcfunction(L, l_query);
    c.lua_setfield(L, -2, "__call");
    _ = c.lua_setmetatable(L, -2);
    c.lua_setfield(L, -2, "query");
}

/// `ctx.task` outside requests (docs/lifecycle.md): what is running.
fn pushTaskTable(L: *c.lua_State, ctx: anytype) void {
    if (comptime !@hasField(@TypeOf(ctx.*), "task")) return;
    const task = ctx.task;
    c.lua_createtable(L, 0, 4);
    _ = c.lua_pushlstring(L, @ptrCast(task.kind.ptr), task.kind.len);
    c.lua_setfield(L, -2, "kind");
    _ = c.lua_pushlstring(L, @ptrCast(task.name.ptr), task.name.len);
    c.lua_setfield(L, -2, "name");
    c.lua_pushinteger(L, @intCast(task.id));
    c.lua_setfield(L, -2, "id");
    _ = c.lua_pushlstring(L, @ptrCast(task.data.ptr), task.data.len);
    c.lua_setfield(L, -2, "data");
    c.lua_setfield(L, -2, "task");
}

pub fn pushFullRequestTable(comptime handler: anytype, L: *c.lua_State, ctx: anytype, vtable: *const VTable) c_int {
    _ = handler;
    // Sized for the methods and tables below, so it never rehashes.
    c.lua_createtable(L, 0, context_fields);
    pushCoreContextMethods(L);

    pushParamsTable(L, ctx, vtable);
    pushQueryTable(L, ctx, vtable);
    pushWebSocketTable(L, ctx, vtable);
    pushTaskTable(L, ctx);

    c.lua_newtable(L);
    c.lua_setfield(L, -2, "state");

    if (@hasField(@TypeOf(ctx.*), "route") and @hasField(@TypeOf(ctx.route), "scope")) {
        c.lua_newtable(L);
        for (ctx.route.scope.context) |ref| {
            _ = c.lua_pushlstring(L, @ptrCast(ref.value.ptr), ref.value.len);
            c.lua_setfield(L, -2, @ptrCast(ref.key.ptr));
        }
        c.lua_setfield(L, -2, "scope");
    }

    return 1;
}

/// Context for handlers whose first parameter is named `ctx`/`c`/`context`.
///
/// This mode is what `luals_aids.lua` generates every typed route overload
/// for, so it must satisfy the generated types: those declare
/// `---@field params MeteoriteParams_<route>` on the context class, i.e. field
/// access. It previously pushed methods only, which made the framework's own
/// generated pattern fail at runtime with a 500. It now carries the same
/// `params`/`query` tables as the full request table while keeping every
/// method, so both documented access styles work.
fn pushLazyContextTable(comptime handler: anytype, L: *c.lua_State, ctx: anytype, vtable: *const VTable) c_int {
    _ = handler;
    // Sized for the methods and tables below, so it never rehashes.
    c.lua_createtable(L, 0, context_fields);
    pushCoreContextMethods(L);
    pushParamsTable(L, ctx, vtable);
    pushQueryTable(L, ctx, vtable);
    pushWebSocketTable(L, ctx, vtable);
    pushTaskTable(L, ctx);
    c.lua_newtable(L);
    c.lua_setfield(L, -2, "state");
    return 1;
}

fn pushDirectParamArgs(comptime handler: anytype, L: *c.lua_State, ctx: anytype, vtable: *const VTable) c_int {
    var pushed: c_int = 0;
    var index: usize = 0;
    while (index < handler.nparams) : (index += 1) {
        if (vtable.param_at(ctx, index)) |value| {
            // param_at resolves positionally against route.params, so the
            // declared kind for this position is the matching spec.
            if (@hasField(@TypeOf(ctx.*), "route") and @hasField(@TypeOf(ctx.route), "params") and index < ctx.route.params.len) {
                pushSchemaValue(L, ctx.route.params[index].kind, value);
            } else {
                _ = c.lua_pushlstring(L, @ptrCast(value.ptr), value.len);
            }
        } else {
            c.lua_pushnil(L);
        }
        pushed += 1;
    }
    return pushed;
}

pub fn pushHandlerArgs(comptime handler: anytype, L: *c.lua_State, ctx: anytype, vtable: *const VTable) c_int {
    return switch (handler.arg_mode) {
        .no_args => 0,
        .direct_params => pushDirectParamArgs(handler, L, ctx, vtable),
        .lazy_context => pushLazyContextTable(handler, L, ctx, vtable),
        .request_table => pushFullRequestTable(handler, L, ctx, vtable),
    };
}
