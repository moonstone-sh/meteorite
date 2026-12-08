const std = @import("std");
const protocol = @import("meteorite_protocol");
const Header = protocol.Header;
const CookieOptions = protocol.CookieOptions;

/// Virtual table for dispatching context method calls from Lua C bindings
/// to the compile-time-generated Context type in meteorite.zig.
/// This indirection allows bridge.zig to call context methods without
/// knowing the concrete Context type at compile time.
pub const VTable = struct {
    text: *const fn (ctx: *anyopaque, status: u16, body: []const u8) anyerror!void,
    json: *const fn (ctx: *anyopaque, status: u16, body: []const u8) anyerror!void,
    bytes: *const fn (ctx: *anyopaque, status: u16, content_type: []const u8, body: []const u8) anyerror!void,
    bytes_with_headers: *const fn (ctx: *anyopaque, status: u16, content_type: []const u8, body: []const u8, headers: []const Header) anyerror!void,
    begin_stream: *const fn (ctx: *anyopaque, status: u16, content_type: []const u8) anyerror!void,
    write_chunk: *const fn (ctx: *anyopaque, chunk: []const u8) anyerror!void,
    end_stream: *const fn (ctx: *anyopaque) anyerror!void,
    body: *const fn (ctx: *anyopaque) anyerror![]const u8,
    target: *const fn (ctx: *anyopaque) []const u8,
    path: *const fn (ctx: *anyopaque) []const u8,
    route_id: *const fn (ctx: *anyopaque) []const u8,
    redirect: *const fn (ctx: *anyopaque, status: u16, location: []const u8) anyerror!void,
    param: *const fn (ctx: *anyopaque, name: []const u8) ?[]const u8,
    param_at: *const fn (ctx: *anyopaque, index: usize) ?[]const u8,
    message: *const fn (ctx: *anyopaque) []const u8,
    metadata: *const fn (ctx: *anyopaque, name: []const u8) ?[]const u8,
    peer: *const fn (ctx: *anyopaque) ?protocol.Peer,
    query: *const fn (ctx: *anyopaque, name: []const u8) ?[]const u8,
    query_all: *const fn (ctx: *anyopaque, name: []const u8) ?[][]const u8,
    header: *const fn (ctx: *anyopaque, name: []const u8) ?[]const u8,
    set_cookie: *const fn (ctx: *anyopaque, buffer: []u8, name: []const u8, value: []const u8, options: CookieOptions) anyerror!Header,
    request_id: *const fn (ctx: *anyopaque) anyerror![]const u8,
    state_get: *const fn (ctx: *anyopaque, key: []const u8) ?[]const u8,
    state_set: *const fn (ctx: *anyopaque, key: []const u8, value: []const u8) anyerror!void,
    allocator: *const fn (ctx: *anyopaque) std.mem.Allocator,
    io: *const fn (ctx: *anyopaque) std.Io,
    run: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, argv: []const []const u8) anyerror![]const u8,
    ws_info: *const fn (ctx: *anyopaque) ?WsInfo,
    ws_send: *const fn (ctx: *anyopaque, binary: bool, data: []const u8) anyerror!void,
    ws_close: *const fn (ctx: *anyopaque, code: u16, reason: []const u8) anyerror!void,
    ws_subscribe: *const fn (ctx: *anyopaque, topic: []const u8) anyerror!void,
    ws_unsubscribe: *const fn (ctx: *anyopaque, topic: []const u8) anyerror!void,
    ws_get: *const fn (ctx: *anyopaque, key: []const u8) ?[]const u8,
    ws_set: *const fn (ctx: *anyopaque, key: []const u8, value: []const u8) anyerror!void,
    publish: *const fn (ctx: *anyopaque, topic: []const u8, binary: bool, data: []const u8) anyerror!usize,
    begin_stream_with: *const fn (ctx: *anyopaque, status: u16, content_type: []const u8, content_length: ?u64, headers: []const Header) anyerror!void,
    send_file: *const fn (ctx: *anyopaque, path: []const u8, content_type: []const u8, download_name: []const u8, headers: []const Header) anyerror!void,
    sse_begin: *const fn (ctx: *anyopaque, keepalive_ms: u32, retry_ms: ?u32) anyerror!void,
    sse_send: *const fn (ctx: *anyopaque, data: []const u8, event: []const u8, id: []const u8, retry_ms: ?u32) anyerror!void,
    sse_comment: *const fn (ctx: *anyopaque, text: []const u8) anyerror!void,
    sse_subscribe: *const fn (ctx: *anyopaque, topic: []const u8) anyerror!void,
    sse_unsubscribe: *const fn (ctx: *anyopaque, topic: []const u8) anyerror!void,
    sse_next: *const fn (ctx: *anyopaque, timeout_ms: ?u32) anyerror!?SseMessage,
    sse_closed: *const fn (ctx: *anyopaque) bool,
    form: *const fn (ctx: *anyopaque) anyerror!FormView,
    form_save: *const fn (ctx: *anyopaque, index: usize, dest: []const u8) anyerror!void,
};

/// A parsed multipart form as Lua sees it (docs/multipart.md); valid for
/// the request.
pub const FormField = struct { name: []const u8, value: []const u8 };
pub const FormFile = struct { field: []const u8, filename: []const u8, content_type: []const u8, size: u64, path: []const u8 };
pub const FormView = struct { fields: []const FormField, files: []const FormFile };

/// A message published to a topic an SSE stream subscribed to; valid until
/// the next `sse_next` call.
pub const SseMessage = struct { topic: []const u8, data: []const u8, binary: bool };

fn streamVTableEntries(comptime Ctx: type) type {
    return struct {
        const has_stream = @hasDecl(Ctx, "sendFile");
        const has_sse = @hasDecl(Ctx, "sseBegin");

        fn cast(ptr: *anyopaque) *Ctx {
            return @ptrCast(@alignCast(ptr));
        }
        fn beginWith(ptr: *anyopaque, status: u16, content_type: []const u8, content_length: ?u64, headers: []const Header) anyerror!void {
            if (comptime !has_stream) return error.StreamingUnsupported;
            return cast(ptr).beginStreamWith(status, content_type, content_length, headers);
        }
        fn sendFile(ptr: *anyopaque, path: []const u8, content_type: []const u8, download_name: []const u8, headers: []const Header) anyerror!void {
            if (comptime !has_stream) return error.StreamingUnsupported;
            return cast(ptr).sendFile(path, .{ .content_type = content_type, .download_name = download_name }, headers);
        }
        fn sseBegin(ptr: *anyopaque, keepalive_ms: u32, retry_ms: ?u32) anyerror!void {
            if (comptime !has_sse) return error.SseUnavailable;
            return cast(ptr).sseBegin(.{ .keepalive_ms = keepalive_ms, .retry_ms = retry_ms });
        }
        fn sseSend(ptr: *anyopaque, data: []const u8, event: []const u8, id: []const u8, retry_ms: ?u32) anyerror!void {
            if (comptime !has_sse) return error.SseUnavailable;
            return cast(ptr).sseSend(data, .{ .event = event, .id = id, .retry_ms = retry_ms });
        }
        fn sseComment(ptr: *anyopaque, text: []const u8) anyerror!void {
            if (comptime !has_sse) return error.SseUnavailable;
            return cast(ptr).sseComment(text);
        }
        fn sseSubscribe(ptr: *anyopaque, topic: []const u8) anyerror!void {
            if (comptime !has_sse) return error.SseUnavailable;
            return cast(ptr).sseSubscribe(topic);
        }
        fn sseUnsubscribe(ptr: *anyopaque, topic: []const u8) anyerror!void {
            if (comptime !has_sse) return error.SseUnavailable;
            return cast(ptr).sseUnsubscribe(topic);
        }
        fn sseNext(ptr: *anyopaque, timeout_ms: ?u32) anyerror!?SseMessage {
            if (comptime !has_sse) return error.SseUnavailable;
            const message = (try cast(ptr).sseNext(timeout_ms)) orelse return null;
            return .{ .topic = message.topic, .data = message.data, .binary = message.kind == .binary };
        }
        fn sseClosed(ptr: *anyopaque) bool {
            if (comptime !has_sse) return true;
            return cast(ptr).sseClosed();
        }
        const has_form = @hasDecl(Ctx, "releaseForm");
        fn form(ptr: *anyopaque) anyerror!FormView {
            if (comptime !has_form) return error.MultipartUnavailable;
            const self = cast(ptr);
            const parsed = try self.form();
            const fields = try self.allocator.alloc(FormField, parsed.fields.len);
            for (parsed.fields, fields) |from, *to| to.* = .{ .name = from.name, .value = from.value };
            const files = try self.allocator.alloc(FormFile, parsed.files.len);
            for (parsed.files, files) |from, *to| to.* = .{ .field = from.field, .filename = from.filename, .content_type = from.content_type, .size = from.size, .path = from.path };
            return .{ .fields = fields, .files = files };
        }
        fn formSave(ptr: *anyopaque, index: usize, dest: []const u8) anyerror!void {
            if (comptime !has_form) return error.MultipartUnavailable;
            const parsed = try cast(ptr).form();
            return parsed.save(index, dest);
        }
    };
}

/// The current WebSocket event, as Lua sees it in `ctx.ws`.
pub const WsInfo = struct {
    event: []const u8,
    data: []const u8,
    binary: bool,
    close_code: ?u16,
    close_reason: []const u8,
    id: u64,
};

fn wsVTableEntries(comptime Ctx: type) type {
    return struct {
        const has_ws = @hasField(Ctx, "ws") and @hasDecl(Ctx, "wsSend");

        fn info(ptr: *anyopaque) ?WsInfo {
            if (comptime !has_ws) return null;
            const typed: *Ctx = @ptrCast(@alignCast(ptr));
            if (typed.ws == null) return null;
            // An outgoing connection that failed (docs/websockets.md): "error".
            if (comptime @hasField(Ctx, "ws_error")) if (typed.ws_error) |message| return .{
                .event = "error",
                .data = message,
                .binary = false,
                .close_code = null,
                .close_reason = "",
                .id = typed.wsId(),
            };
            const e = typed.ws_event;
            return .{
                .event = @tagName(e.kind),
                .data = e.data,
                .binary = e.message_kind == .binary,
                .close_code = e.close_code,
                .close_reason = e.close_reason,
                .id = typed.wsId(),
            };
        }
        fn send(ptr: *anyopaque, binary: bool, data: []const u8) anyerror!void {
            if (comptime !has_ws) return error.NotAWebSocket;
            const typed: *Ctx = @ptrCast(@alignCast(ptr));
            return typed.wsSend(if (binary) .binary else .text, data);
        }
        fn close(ptr: *anyopaque, code: u16, reason: []const u8) anyerror!void {
            if (comptime !has_ws) return error.NotAWebSocket;
            const typed: *Ctx = @ptrCast(@alignCast(ptr));
            return typed.wsClose(code, reason);
        }
        fn subscribe(ptr: *anyopaque, topic: []const u8) anyerror!void {
            if (comptime !has_ws) return error.NotAWebSocket;
            const typed: *Ctx = @ptrCast(@alignCast(ptr));
            return typed.wsSubscribe(topic);
        }
        fn unsubscribe(ptr: *anyopaque, topic: []const u8) anyerror!void {
            if (comptime !has_ws) return error.NotAWebSocket;
            const typed: *Ctx = @ptrCast(@alignCast(ptr));
            return typed.wsUnsubscribe(topic);
        }
        fn get(ptr: *anyopaque, key: []const u8) ?[]const u8 {
            if (comptime !has_ws) return null;
            const typed: *Ctx = @ptrCast(@alignCast(ptr));
            return typed.wsGet(key);
        }
        fn set(ptr: *anyopaque, key: []const u8, value: []const u8) anyerror!void {
            if (comptime !has_ws) return error.NotAWebSocket;
            const typed: *Ctx = @ptrCast(@alignCast(ptr));
            return typed.wsSet(key, value);
        }
        fn publish(ptr: *anyopaque, topic: []const u8, binary: bool, data: []const u8) anyerror!usize {
            if (comptime !@hasDecl(Ctx, "publish")) return error.PublishUnavailable;
            const typed: *Ctx = @ptrCast(@alignCast(ptr));
            return typed.publish(topic, if (binary) .binary else .text, data);
        }
    };
}

pub fn makeVTable(comptime Ctx: type) VTable {
    return .{
        .text = struct {
            fn f(ptr: *anyopaque, status: u16, body: []const u8) !void {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.text(status, body);
            }
        }.f,
        .json = struct {
            fn f(ptr: *anyopaque, status: u16, body: []const u8) !void {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.json(status, body);
            }
        }.f,
        .bytes = struct {
            fn f(ptr: *anyopaque, status: u16, content_type: []const u8, body: []const u8) !void {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.bytes(status, content_type, body);
            }
        }.f,
        .bytes_with_headers = struct {
            fn f(ptr: *anyopaque, status: u16, content_type: []const u8, body: []const u8, headers: []const Header) !void {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.bytesWithHeaders(status, content_type, body, headers);
            }
        }.f,
        .begin_stream = struct {
            fn f(ptr: *anyopaque, status: u16, content_type: []const u8) !void {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.beginStream(status, content_type);
            }
        }.f,
        .write_chunk = struct {
            fn f(ptr: *anyopaque, chunk: []const u8) !void {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.writeChunk(chunk);
            }
        }.f,
        .end_stream = struct {
            fn f(ptr: *anyopaque) !void {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.endStream();
            }
        }.f,
        .body = struct {
            fn f(ptr: *anyopaque) ![]const u8 {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.body();
            }
        }.f,
        .target = struct {
            fn f(ptr: *anyopaque) []const u8 {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.target();
            }
        }.f,
        .path = struct {
            fn f(ptr: *anyopaque) []const u8 {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.path();
            }
        }.f,
        .route_id = struct {
            fn f(ptr: *anyopaque) []const u8 {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.routeId();
            }
        }.f,
        .redirect = struct {
            fn f(ptr: *anyopaque, status: u16, location: []const u8) !void {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.redirect(status, location);
            }
        }.f,
        .param = struct {
            fn f(ptr: *anyopaque, name: []const u8) ?[]const u8 {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.param(name);
            }
        }.f,
        .query = struct {
            fn f(ptr: *anyopaque, name: []const u8) ?[]const u8 {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.query(name);
            }
        }.f,
        .query_all = struct {
            fn f(ptr: *anyopaque, name: []const u8) ?[][]const u8 {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.queryAll(name);
            }
        }.f,
        .param_at = struct {
            fn f(ptr: *anyopaque, index: usize) ?[]const u8 {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.paramAt(index);
            }
        }.f,
        .message = struct {
            fn f(ptr: *anyopaque) []const u8 {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.message();
            }
        }.f,
        .metadata = struct {
            fn f(ptr: *anyopaque, name: []const u8) ?[]const u8 {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.metadata(name);
            }
        }.f,
        .peer = struct {
            fn f(ptr: *anyopaque) ?protocol.Peer {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.peer();
            }
        }.f,
        .header = struct {
            fn f(ptr: *anyopaque, name: []const u8) ?[]const u8 {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.header(name);
            }
        }.f,
        .set_cookie = struct {
            fn f(ptr: *anyopaque, buffer: []u8, name: []const u8, value: []const u8, options: CookieOptions) !Header {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.setCookie(buffer, name, value, options);
            }
        }.f,
        .request_id = struct {
            fn f(ptr: *anyopaque) ![]const u8 {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.requestId();
            }
        }.f,
        .state_get = struct {
            fn f(ptr: *anyopaque, key: []const u8) ?[]const u8 {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.stateGet(key);
            }
        }.f,
        .state_set = struct {
            fn f(ptr: *anyopaque, key: []const u8, value: []const u8) !void {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.stateSet(key, value);
            }
        }.f,
        .allocator = struct {
            fn f(ptr: *anyopaque) std.mem.Allocator {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.allocator;
            }
        }.f,
        .io = struct {
            fn f(ptr: *anyopaque) std.Io {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.io;
            }
        }.f,
        .run = struct {
            fn f(ptr: *anyopaque, allocator: std.mem.Allocator, argv: []const []const u8) anyerror![]const u8 {
                const typed: *Ctx = @ptrCast(@alignCast(ptr));
                return typed.run(allocator, argv);
            }
        }.f,
        .ws_info = wsVTableEntries(Ctx).info,
        .ws_send = wsVTableEntries(Ctx).send,
        .ws_close = wsVTableEntries(Ctx).close,
        .ws_subscribe = wsVTableEntries(Ctx).subscribe,
        .ws_unsubscribe = wsVTableEntries(Ctx).unsubscribe,
        .ws_get = wsVTableEntries(Ctx).get,
        .ws_set = wsVTableEntries(Ctx).set,
        .publish = wsVTableEntries(Ctx).publish,
        .begin_stream_with = streamVTableEntries(Ctx).beginWith,
        .send_file = streamVTableEntries(Ctx).sendFile,
        .sse_begin = streamVTableEntries(Ctx).sseBegin,
        .sse_send = streamVTableEntries(Ctx).sseSend,
        .sse_comment = streamVTableEntries(Ctx).sseComment,
        .sse_subscribe = streamVTableEntries(Ctx).sseSubscribe,
        .sse_unsubscribe = streamVTableEntries(Ctx).sseUnsubscribe,
        .sse_next = streamVTableEntries(Ctx).sseNext,
        .sse_closed = streamVTableEntries(Ctx).sseClosed,
        .form = streamVTableEntries(Ctx).form,
        .form_save = streamVTableEntries(Ctx).formSave,
    };
}

pub fn globalVtable(comptime Ctx: type) *const VTable {
    const static = comptime makeVTable(Ctx);
    return &static;
}

/// One `name = value` of a table argument (headers, initial state).
pub const Pair = struct { key: []const u8, value: []const u8 };

/// Process-wide services Lua reaches from any context (docs/lifecycle.md):
/// timers that run named tasks, outgoing WebSockets, and addressing any
/// WebSocket by id. Installed by the server when it starts.
pub const Services = struct {
    /// Schedules the task `name` (declared with app:task) after `delay_ms`,
    /// then every `interval_ms` (0: once). Returns the timer id.
    after: *const fn (delay_ms: u32, interval_ms: u32, name: []const u8, data: []const u8) anyerror!u64,
    cancel: *const fn (id: u64) bool,
    /// Opens a WebSocket for the client declared as `name`; returns its id.
    ws_connect: *const fn (name: []const u8, url: []const u8, headers: []const Pair, state: []const Pair) anyerror!u64,
    /// False when no WebSocket with that id is open.
    ws_send: *const fn (id: u64, binary: bool, data: []const u8) anyerror!bool,
    ws_close: *const fn (id: u64, code: u16, reason: []const u8) anyerror!bool,
};

pub var services: ?*const Services = null;

/// Thread-local context state used by Lua C function bindings.
/// Set before each pcall and cleared after.
pub threadlocal var current_ctx: ?*anyopaque = null;
pub threadlocal var current_vtable: ?*const VTable = null;
pub threadlocal var current_responded: bool = false;

pub fn markResponded() void {
    current_responded = true;
}

pub fn resetCurrent() void {
    current_ctx = null;
    current_vtable = null;
    current_responded = false;
}
