const std = @import("std");
const build_info = @import("meteorite_build_info");
const bench_stats = @import("bridge/lua_bench_stats");

pub fn health(ctx: anytype) !void {
    try ctx.text(200, "ok");
}

pub fn plain(ctx: anytype) !void {
    try ctx.text(200, "ok");
}

pub fn zig_static(ctx: anytype) !void {
    bench_stats.incNativeByName("zig-static");
    try ctx.text(200, "ok");
}

pub fn plain_static(ctx: anytype) !void {
    try ctx.text(200, "ok");
}

pub fn hybrid_zig(ctx: anytype) !void {
    try ctx.text(200, "ok");
}

pub fn hybrid_inline(ctx: anytype) !void {
    try ctx.text(200, "ok");
}

pub fn bench_hybrid_inline(ctx: anytype) !void {
    try ctx.text(200, "ok");
}

pub fn bench_hybrid_inline_text_literal(ctx: anytype) !void {
    try ctx.text(200, "ok");
}

pub fn hybrid_inline_params(ctx: anytype) !void {
    const id = ctx.param("id") orelse "missing";
    try ctx.text(200, id);
}

pub fn hybrid_inline_echo(ctx: anytype) !void {
    const value = try ctx.body();
    try ctx.text(200, value);
}

pub fn request_header_echo(ctx: anytype) !void {
    const lower = ctx.header("x-meteorite-request") orelse "missing";
    const upper = ctx.header("X-METEORITE-REQUEST") orelse "missing";
    var buffer: [256]u8 = undefined;
    const body = try std.fmt.bufPrint(&buffer, "lower={s};upper={s}", .{ lower, upper });
    try ctx.text(200, body);
}

pub fn response_zig_text_headers(ctx: anytype) !void {
    try ctx.textWithHeaders(201, "zig-text", &.{.{ .name = "X-Meteorite-Zig", .value = "text" }});
}

pub fn response_zig_json_headers(ctx: anytype) !void {
    try ctx.jsonWithHeaders(202, "{\"ok\":true}", &.{.{ .name = "X-Meteorite-Zig", .value = "json" }});
}

pub fn response_zig_bytes_headers(ctx: anytype) !void {
    try ctx.bytesWithHeaders(203, "application/octet-stream", "zig-bytes", &.{.{ .name = "X-Meteorite-Zig", .value = "bytes" }});
}

pub fn response_zig_empty_headers(ctx: anytype) !void {
    try ctx.emptyWithHeaders(204, &.{.{ .name = "X-Meteorite-Zig", .value = "empty" }});
}

pub fn response_zig_redirect(ctx: anytype) !void {
    try ctx.redirect(302, "/health");
}

pub fn response_zig_set_cookie(ctx: anytype) !void {
    var cookie_buffer: [512]u8 = undefined;
    const cookie = try ctx.setCookie(&cookie_buffer, "session", "zighelper", .{});
    try ctx.textWithHeaders(200, "cookie:helper-zig", &.{cookie});
}

pub fn response_zig_invalid_header_name(ctx: anytype) !void {
    try ctx.textWithHeaders(200, "bad-zig-name", &.{.{ .name = "X-Bad\r\nInjected", .value = "value" }});
}

pub fn response_zig_invalid_header_value(ctx: anytype) !void {
    try ctx.textWithHeaders(200, "bad-zig-value", &.{.{ .name = "X-Meteorite-Zig", .value = "safe\r\nInjected: bad" }});
}

pub fn response_zig_reserved_header(ctx: anytype) !void {
    try ctx.textWithHeaders(200, "bad-zig-reserved", &.{.{ .name = "Content-Length", .value = "999" }});
}

pub fn response_zig_error(ctx: anytype) !void {
    _ = ctx;
    return error.ZigHandlerBoom;
}

pub fn response_post_header_base(ctx: anytype) !void {
    try ctx.text(200, "post-header");
}

pub fn response_post_header_injection_base(ctx: anytype) !void {
    try ctx.text(200, "post-header-injection");
}

pub fn response_post_header_hook(ctx: anytype) !void {
    try ctx.responseHeader("X-Meteorite-Post-Handler", "mutated");
}

var pre_handler_hook_seen = false;

pub fn response_pre_handler_hook(ctx: anytype) !void {
    _ = ctx;
    pre_handler_hook_seen = true;
}

pub fn response_pre_handler_base(ctx: anytype) !void {
    const body = if (pre_handler_hook_seen) "pre-handler:hooked" else "pre-handler:missing";
    pre_handler_hook_seen = false;
    try ctx.text(200, body);
}

var transform_stage_seen = false;

pub fn response_transform_stage(ctx: anytype) !void {
    _ = ctx;
    transform_stage_seen = true;
}

pub fn response_transform_base(ctx: anytype) !void {
    const body = if (transform_stage_seen) "transform:ran" else "transform:missing";
    transform_stage_seen = false;
    try ctx.text(200, body);
}

pub fn response_post_header_injection_hook(ctx: anytype) !void {
    try ctx.responseHeader("X-Meteorite-Post-Handler", "safe\r\nInjected: bad");
}

pub fn response_zig_request_id(ctx: anytype) !void {
    const id = try ctx.requestId();
    var buffer: [256]u8 = undefined;
    const body = try std.fmt.bufPrint(&buffer, "request-id-zig:{s}", .{id});
    try ctx.textWithHeaders(200, body, &.{.{ .name = "X-Request-ID", .value = id }});
}

pub fn param_zig(ctx: anytype) !void {
    const missing = ctx.param("missing") orelse "missing";
    var buffer: [256]u8 = undefined;
    const body = try std.fmt.bufPrint(&buffer, "param-zig:{d}:{s}", .{ ctx.params.id, missing });
    try ctx.text(200, body);
}

pub fn hybrid_debug_unavailable(ctx: anytype) !void {
    try ctx.text(501, "hybrid debug route requires Lua runtime");
}

pub fn bench_unavailable_state(ctx: anytype) !void {
    try ctx.text(501, "hybrid debug route requires Lua runtime");
}

pub fn bench_unavailable_global(ctx: anytype) !void {
    try ctx.text(501, "hybrid debug route requires Lua runtime");
}

pub fn bench_unavailable_leak(ctx: anytype) !void {
    try ctx.text(501, "hybrid debug route requires Lua runtime");
}

pub fn bench_unavailable_shared(ctx: anytype) !void {
    try ctx.text(501, "hybrid debug route requires Lua runtime");
}

pub fn bench_unavailable_worker(ctx: anytype) !void {
    try ctx.text(501, "hybrid debug route requires Lua runtime");
}

pub fn bench_unavailable_require(ctx: anytype) !void {
    try ctx.text(501, "hybrid debug route requires Lua runtime");
}

pub fn bench_meta(ctx: anytype) !void {
    _ = build_info;
    try ctx.bytes(200, "application/json", "{}");
}

pub fn bench_raw(ctx: anytype) !void {
    try ctx.text(200, "ok");
}

pub fn bench_counters(ctx: anytype) !void {
    try ctx.bytes(200, "application/json", "{}");
}

pub fn bench_stats_handler(ctx: anytype) !void {
    var list: std.ArrayListUnmanaged(u8) = .empty;
    defer list.deinit(std.heap.page_allocator);
    try bench_stats.writeJson(&list, std.heap.page_allocator);
    try ctx.bytes(200, "application/json", list.items);
}

pub fn bench_stats_reset(ctx: anytype) !void {
    bench_stats.reset();
    try ctx.text(200, "ok");
}

pub fn bench_fixture_info(ctx: anytype) !void {
    var list: std.ArrayListUnmanaged(u8) = .empty;
    defer list.deinit(std.heap.page_allocator);
    try bench_stats.writeJson(&list, std.heap.page_allocator);
    try ctx.bytes(200, "application/json", list.items);
}

fn monotonicNs() i128 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return (@as(i128, ts.sec) * std.time.ns_per_s) + @as(i128, ts.nsec);
}

fn spinFor(ns: i128) void {
    const start = monotonicNs();
    while (monotonicNs() - start < ns) {
        std.atomic.spinLoopHint();
    }
}

fn workCpu(ctx: anytype, comptime label: []const u8, comptime ns: i128, comptime checksum: []const u8) !void {
    spinFor(ns);
    try ctx.text(200, "work:cpu:" ++ label ++ ":" ++ checksum);
}

fn workSleep(ctx: anytype, comptime label: []const u8, comptime ns: u64) !void {
    const req: std.c.timespec = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
    _ = std.c.nanosleep(&req, null);
    try ctx.text(200, "sleep:" ++ label);
}

pub fn work_cpu_50us(ctx: anytype) !void { try workCpu(ctx, "50us", 50_000, "50"); }
pub fn work_cpu_100us(ctx: anytype) !void { try workCpu(ctx, "100us", 100_000, "100"); }
pub fn work_cpu_250us(ctx: anytype) !void { try workCpu(ctx, "250us", 250_000, "250"); }
pub fn work_cpu_500us(ctx: anytype) !void { try workCpu(ctx, "500us", 500_000, "500"); }
pub fn work_cpu_1ms(ctx: anytype) !void { try workCpu(ctx, "1ms", 1_000_000, "1000"); }
pub fn work_cpu_2ms(ctx: anytype) !void { try workCpu(ctx, "2ms", 2_000_000, "2000"); }
pub fn work_cpu_5ms(ctx: anytype) !void { try workCpu(ctx, "5ms", 5_000_000, "5000"); }
pub fn work_sleep_1ms(ctx: anytype) !void { try workSleep(ctx, "1ms", 1_000_000); }
pub fn work_sleep_5ms(ctx: anytype) !void { try workSleep(ctx, "5ms", 5_000_000); }
pub fn work_sleep_10ms(ctx: anytype) !void { try workSleep(ctx, "10ms", 10_000_000); }

pub fn lua_empty(ctx: anytype) !void {
    try ctx.text(204, "");
}

pub fn bench_json_small(ctx: anytype) !void {
    try ctx.bytes(200, "application/json", "{\"ok\":true}");
}

pub fn bench_loop_0(ctx: anytype) !void {
    try ctx.text(200, "0");
}

pub fn bench_loop_10(ctx: anytype) !void {
    try ctx.text(200, "55");
}

pub fn bench_loop_100(ctx: anytype) !void {
    try ctx.text(200, "5050");
}

pub fn bench_loop_1000(ctx: anytype) !void {
    try ctx.text(200, "500500");
}

pub fn bench_loop_10000(ctx: anytype) !void {
    try ctx.text(200, "50005000");
}

pub fn bench_loop_100000(ctx: anytype) !void {
    try ctx.text(200, "5000050000");
}

pub fn bench_sleep_unavailable(ctx: anytype) !void {
    try ctx.text(501, "lua sleep proof requires Lua runtime");
}

pub fn get_user(ctx: anytype) !void {
    const id = ctx.param("id") orelse "missing";
    try ctx.bytes(200, "application/json", id);
}

pub fn put_user(ctx: anytype) !void {
    const id = ctx.param("id") orelse "missing";
    const body = try ctx.body();
    _ = body;
    try ctx.text(200, id);
}

pub fn patch_user(ctx: anytype) !void {
    const id = ctx.param("id") orelse "missing";
    const body = try ctx.body();
    _ = body;
    try ctx.text(200, id);
}

pub fn delete_user(ctx: anytype) !void {
    const id = ctx.param("id") orelse "missing";
    try ctx.text(200, id);
}

pub fn echo(ctx: anytype) !void {
    const value = try ctx.body();
    try ctx.text(200, value);
}

pub fn body_repeat_zig(ctx: anytype) !void {
    const first = try ctx.body();
    const second = try ctx.body();
    var buffer: [256]u8 = undefined;
    const response = try std.fmt.bufPrint(&buffer, "repeat-zig:{s}:{s}", .{ first, second });
    try ctx.text(200, response);
}

pub fn get_device(ctx: anytype) !void {
    const id = ctx.param("device_id") orelse "missing";
    try ctx.bytes(200, "application/json", id);
}

pub fn file(ctx: anytype) !void {
    const name = ctx.param("name") orelse "missing";
    try ctx.text(200, name);
}

pub fn slug(ctx: anytype) !void {
    const value = ctx.param("slug") orelse "missing";
    try ctx.text(200, value);
}

pub fn uuid(ctx: anytype) !void {
    const value = ctx.param("id") orelse "missing";
    try ctx.text(200, value);
}

pub fn hex(ctx: anytype) !void {
    const value = ctx.param("digest") orelse "missing";
    try ctx.text(200, value);
}

pub fn search(ctx: anytype) !void {
    const q = ctx.query.q;
    try ctx.text(200, q);
}

pub fn email(ctx: anytype) !void {
    const value = ctx.param("email") orelse "missing";
    try ctx.text(200, value);
}

pub fn token(ctx: anytype) !void {
    const value = ctx.param("token") orelse "missing";
    try ctx.text(200, value);
}

// --- WebSocket fixtures (fixtures/apps/websocket-service) ----------------

/// Typed Zig WebSocket handler: echoes with a per-connection counter.
pub fn ws_zig_echo(ctx: anytype) !void {
    const ws = ctx.ws();
    const event = ws.event();
    switch (event.kind) {
        .open => {
            try ws.subscribe("zig-room");
            try ws.sendText("zig:open");
        },
        .message => {
            if (std.mem.eql(u8, event.data, "reply")) return ctx.text(200, "zig:replied");
            if (std.mem.eql(u8, event.data, "bye")) return ws.close(4001, "zig bye");
            if (std.mem.eql(u8, event.data, "shout")) {
                _ = try ctx.publish("zig-room", .text, "zig:shout");
                return;
            }
            var buf: [64]u8 = undefined;
            const n = if (ws.get("n")) |v| (std.fmt.parseInt(u32, v, 10) catch 0) + 1 else 1;
            try ws.set("n", try std.fmt.bufPrint(&buf, "{d}", .{n}));
            var out: [256]u8 = undefined;
            const reply = std.fmt.bufPrint(&out, "zig:{s}:{d}", .{ event.data, n }) catch event.data;
            try ws.send(event.message_kind, reply);
        },
        .close => {},
    }
}

/// Pipeline hook (raw context): rejects messages starting with "forbidden"
/// before the handler runs, and counts the messages that pass.
pub fn ws_guard_hook(ctx: anytype) !void {
    if (ctx.ws_event.kind != .message) return;
    if (std.mem.startsWith(u8, ctx.ws_event.data, "forbidden")) return ctx.wsClose(4003, "forbidden");
    var buf: [32]u8 = undefined;
    const seen = if (ctx.wsGet("seen")) |v| (std.fmt.parseInt(u32, v, 10) catch 0) + 1 else 1;
    try ctx.wsSet("seen", try std.fmt.bufPrint(&buf, "{d}", .{seen}));
}

/// Pipeline handle stage (typed context).
pub fn ws_guarded_handle(ctx: anytype) !void {
    const ws = ctx.ws();
    const event = ws.event();
    if (event.kind != .message) return;
    var out: [256]u8 = undefined;
    try ws.sendText(try std.fmt.bufPrint(&out, "guarded:{s}:{s}", .{ event.data, ws.get("seen") orelse "?" }));
}

/// Pipeline post-handler hook: tags the staged reply of a "reply" message.
pub fn ws_after_hook(ctx: anytype) !void {
    if (ctx.ws_event.kind == .message and std.mem.eql(u8, ctx.ws_event.data, "ping-after")) {
        try ctx.wsSend(.text, "after-hook");
    }
}

// --- Streaming fixtures (fixtures/apps/stream-service) -------------------

/// Typed Zig handler streaming a file.
pub fn stream_zig_file(ctx: anytype) !void {
    ctx.sendFile(".meteorite/stream-fixture/small.txt", .{ .download_name = "zig.txt" }) catch |err| switch (err) {
        error.FileNotFound => return ctx.text(404, "not found"),
        else => return err,
    };
}

/// Typed Zig handler: chunked stream, then SSE in another route.
pub fn stream_zig_chunked(ctx: anytype) !void {
    try ctx.streamBegin(200, "text/plain", null, &.{});
    for (0..3) |i| {
        var buf: [16]u8 = undefined;
        try ctx.streamWrite(try std.fmt.bufPrint(&buf, "part{d};", .{i}));
    }
    try ctx.streamEnd();
}

pub fn stream_zig_sse(ctx: anytype) !void {
    const events = try ctx.sse(.{ .keepalive_ms = 500 });
    try events.subscribe("zig-news");
    try events.send("zig hello", .{ .event = "greeting" });
    while (true) {
        const next_message = events.next(null) catch |err| switch (err) {
            error.ClientDisconnected => return,
            else => return err,
        } orelse continue;
        events.send(next_message.data, .{ .event = next_message.topic }) catch |err| switch (err) {
            error.ClientDisconnected => return,
            else => return err,
        };
    }
}

/// Typed Zig handler reading a multipart form; saves the first file when the
/// `keep` field is "yes".
pub fn upload_zig_form(ctx: anytype) !void {
    const form = ctx.form() catch |err| switch (err) {
        error.MultipartRejected => return, // 413/400/415 already sent
        else => return err,
    };
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try w.print("zig fields={d} files={d}", .{ form.fields.len, form.files.len });
    if (form.field("title")) |title| try w.print(" title={s}", .{title});
    for (form.files) |upload| try w.print(" file={s}:{d}", .{ upload.filename, upload.size });
    if (form.files.len > 0) {
        if (form.field("keep")) |keep| if (std.mem.eql(u8, keep, "yes")) {
            var path_buf: [256]u8 = undefined;
            const dest = try std.fmt.bufPrint(&path_buf, ".meteorite/upload-fixture/saved/zig-{s}", .{form.files[0].filename});
            try form.save(0, dest);
        };
    }
    try ctx.text(200, w.buffered());
}
