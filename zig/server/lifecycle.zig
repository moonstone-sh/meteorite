//! Start-up and shutdown hooks, timers, named tasks and outgoing WebSockets
//! for Lua apps (docs/lifecycle.md).
//!
//! The graph lists them as `tasks` (src/core/lifecycle.lua). Each runs as a
//! Lua function with a `TaskContext`: the context methods of a route that
//! make sense outside a request (state, logging, publish, ctx:after, ...),
//! `ctx.task` saying what runs, and `ctx.ws` for WebSocket client events.
//!
//! Where code runs:
//! - start and stop hooks: the main thread, in declaration order, after the
//!   listeners are bound (before the first accept) and on graceful shutdown.
//! - timers and tasks: the worker pool. Under event_loop that is the event
//!   loop's workers; under pool and threaded_probe a small task pool (2
//!   threads), so a slow timer never takes a connection's worker.
//! - client events: the client's own thread (pool, threaded_probe, std_http)
//!   or the event loop's workers, parked between messages like server
//!   sessions.
//!
//! An error in any of them is logged with what was running; it never stops
//! the server, and a repeating timer keeps its schedule.
const std = @import("std");
const Io = std.Io;
const protocol = @import("meteorite_protocol");
const websocket = @import("websocket.zig");
const ws_session = @import("ws_session.zig");
const ws_client = @import("ws_client.zig");
const scheduler_mod = @import("scheduler.zig");

pub const TaskInfo = struct {
    /// "start", "stop", "timer", "task" or "ws_client".
    kind: []const u8,
    name: []const u8 = "",
    /// The timer id (ctx:cancel), or the WebSocket id for client events.
    id: u64 = 0,
    data: []const u8 = "",
};

/// The `ctx` of lifecycle code: no request, so request accessors return
/// nothing, and a response (text/json/bytes) is only kept as the reply to a
/// client's message event.
pub const TaskContext = struct {
    const StateEntry = struct { key: []const u8, value: []const u8 };

    allocator: std.mem.Allocator,
    io: Io,
    task: TaskInfo,
    ws: ?*ws_session.Session = null,
    ws_event: ws_session.Event = .{ .kind = .open },
    /// Set for the "error" event of a client that could not connect.
    ws_error: ?[]const u8 = null,
    response_staged: bool = false,
    response_binary: bool = false,
    response_body: []const u8 = "",
    state: [32]StateEntry = undefined,
    state_len: usize = 0,
    request_id_cache: ?[]const u8 = null,
    error_buffer: [512]u8 = undefined,
    error_len: usize = 0,

    /// The Lua error message (copied: the Lua stack is popped after).
    pub fn setError(self: *TaskContext, text_value: []const u8) void {
        self.error_len = @min(text_value.len, self.error_buffer.len);
        @memcpy(self.error_buffer[0..self.error_len], text_value[0..self.error_len]);
    }

    pub fn errorMessage(self: *const TaskContext) []const u8 {
        return self.error_buffer[0..self.error_len];
    }

    // --- responses: the reply of a client message event, ignored otherwise

    fn stage(self: *TaskContext, binary: bool, response_body: []const u8) !void {
        self.response_staged = true;
        self.response_binary = binary;
        self.response_body = try self.allocator.dupe(u8, response_body);
    }

    pub fn text(self: *TaskContext, status: u16, response_body: []const u8) !void {
        _ = status;
        try self.stage(false, response_body);
    }

    pub fn json(self: *TaskContext, status: u16, response_body: []const u8) !void {
        _ = status;
        try self.stage(false, response_body);
    }

    pub fn bytes(self: *TaskContext, status: u16, content_type: []const u8, response_body: []const u8) !void {
        _ = status;
        try self.stage(std.mem.startsWith(u8, content_type, "application/octet-stream"), response_body);
    }

    pub fn bytesWithHeaders(self: *TaskContext, status: u16, content_type: []const u8, response_body: []const u8, headers: []const protocol.Header) !void {
        _ = headers;
        try self.bytes(status, content_type, response_body);
    }

    pub fn beginStream(_: *TaskContext, _: u16, _: []const u8) !void {
        return error.NotARequest;
    }

    pub fn writeChunk(_: *TaskContext, _: []const u8) !void {
        return error.NotARequest;
    }

    pub fn endStream(_: *TaskContext) !void {
        return error.NotARequest;
    }

    pub fn redirect(_: *TaskContext, _: u16, _: []const u8) !void {
        return error.NotARequest;
    }

    pub fn setCookie(_: *TaskContext, _: []u8, _: []const u8, _: []const u8, _: protocol.CookieOptions) !protocol.Header {
        return error.NotARequest;
    }

    // --- request accessors: there is no request

    pub fn body(_: *TaskContext) ![]const u8 {
        return "";
    }

    pub fn target(_: *TaskContext) []const u8 {
        return "";
    }

    pub fn path(_: *TaskContext) []const u8 {
        return "";
    }

    pub fn routeId(self: *TaskContext) []const u8 {
        return self.task.kind;
    }

    pub fn param(_: *TaskContext, _: []const u8) ?[]const u8 {
        return null;
    }

    pub fn paramAt(_: *TaskContext, _: usize) ?[]const u8 {
        return null;
    }

    pub fn query(_: *TaskContext, _: []const u8) ?[]const u8 {
        return null;
    }

    pub fn queryAll(_: *TaskContext, _: []const u8) ?[][]const u8 {
        return null;
    }

    pub fn message(_: *TaskContext) []const u8 {
        return "";
    }

    pub fn metadata(_: *TaskContext, _: []const u8) ?[]const u8 {
        return null;
    }

    pub fn peer(_: *TaskContext) ?protocol.Peer {
        return null;
    }

    pub fn header(_: *TaskContext, _: []const u8) ?[]const u8 {
        return null;
    }

    pub fn requestId(self: *TaskContext) ![]const u8 {
        if (self.request_id_cache) |value| return value;
        var random_bytes: [16]u8 = undefined;
        self.io.random(&random_bytes);
        const hex = std.fmt.bytesToHex(random_bytes, .lower);
        self.request_id_cache = try self.allocator.dupe(u8, &hex);
        return self.request_id_cache.?;
    }

    pub fn stateGet(self: *TaskContext, key: []const u8) ?[]const u8 {
        for (self.state[0..self.state_len]) |entry| {
            if (std.mem.eql(u8, entry.key, key)) return entry.value;
        }
        return null;
    }

    pub fn stateSet(self: *TaskContext, key: []const u8, value: []const u8) !void {
        for (self.state[0..self.state_len]) |*entry| {
            if (std.mem.eql(u8, entry.key, key)) {
                entry.value = try self.allocator.dupe(u8, value);
                return;
            }
        }
        if (self.state_len >= self.state.len) return error.StateLimitExceeded;
        self.state[self.state_len] = .{ .key = try self.allocator.dupe(u8, key), .value = try self.allocator.dupe(u8, value) };
        self.state_len += 1;
    }

    pub fn run(self: *TaskContext, allocator: std.mem.Allocator, argv: []const []const u8) ![]const u8 {
        const result = try std.process.run(allocator, self.io, .{ .argv = argv });
        defer allocator.free(result.stderr);
        errdefer allocator.free(result.stdout);
        switch (result.term) {
            .exited => |code| if (code != 0) return error.SubprocessFailed,
            else => return error.SubprocessFailed,
        }
        return result.stdout;
    }

    // --- WebSocket client events (`ctx.ws`) and topics

    fn wsOrError(self: *TaskContext) !*ws_session.Session {
        return self.ws orelse error.NotAWebSocket;
    }

    pub fn wsSend(self: *TaskContext, kind: websocket.MessageKind, data: []const u8) !void {
        try (try self.wsOrError()).send(kind, data);
    }

    pub fn wsClose(self: *TaskContext, code: u16, reason: []const u8) !void {
        if (!websocket.isValidCloseCode(code)) return error.InvalidCloseCode;
        (try self.wsOrError()).close(code, reason);
    }

    pub fn wsSubscribe(self: *TaskContext, topic: []const u8) !void {
        try (try self.wsOrError()).subscribe(topic);
    }

    pub fn wsUnsubscribe(self: *TaskContext, topic: []const u8) !void {
        (try self.wsOrError()).unsubscribe(topic);
    }

    pub fn wsGet(self: *TaskContext, key: []const u8) ?[]const u8 {
        const session = self.ws orelse return null;
        return session.stateGet(key);
    }

    pub fn wsSet(self: *TaskContext, key: []const u8, value: []const u8) !void {
        try (try self.wsOrError()).stateSet(key, value);
    }

    pub fn wsId(self: *TaskContext) u64 {
        return if (self.ws) |session| session.id else 0;
    }

    pub fn publish(self: *TaskContext, topic: []const u8, kind: websocket.MessageKind, data: []const u8) !usize {
        if (self.ws) |session| return (try session.publish(topic, kind, data)).delivered;
        return (try ws_session.hub().publish(self.io, topic, kind, data, null)).delivered;
    }
};

/// `Executor` (from meteorite.zig) may declare:
/// - `submit(io, job)`: where timers run (else a task pool of 2 threads);
/// - `adoptClient(*ws_client.Client)` and `scheduleClient(*anyopaque)`: the
///   event loop takes open client sessions (else they keep their thread).
pub fn Lifecycle(comptime graph: type, comptime lua_runtime: type, comptime Executor: type) type {
    return struct {
        const Self = @This();
        const Empty = struct { kind: enum { start, stop, timer, task, ws_client }, name: []const u8, handler: void };
        const task_list = if (@hasDecl(graph, "tasks")) graph.tasks else [_]Empty{};
        /// Something to run, and a Lua runtime to run it.
        pub const enabled = task_list.len > 0 and @hasDecl(lua_runtime, "installServices") and @hasDecl(lua_runtime, "callTask");

        var io_global: Io = undefined;
        var scheduler: scheduler_mod.Scheduler = undefined;
        var task_pool: scheduler_mod.TaskPool = .{ .threads = 2 };
        var started = false;
        /// Open or dialing connections per client declaration.
        var client_slots: [task_list.len]std.atomic.Value(u32) = @splat(.init(0));

        fn submitJob(io: Io, job: scheduler_mod.Job) void {
            if (comptime @hasDecl(Executor, "submit")) return Executor.submit(io, job);
            task_pool.submit(io, job);
        }

        fn kindName(comptime kind: anytype) []const u8 {
            return @tagName(kind);
        }

        const LuaHandler = struct { id: []const u8, path: [:0]const u8, nparams: u8, arg_mode: graph.LuaArgMode };

        fn luaHandler(comptime task: anytype) LuaHandler {
            return switch (task.handler) {
                .inline_lua => |h| .{ .id = task.id, .path = std.fmt.comptimePrint("{s}", .{h.chunk_path}), .nparams = h.nparams, .arg_mode = h.arg_mode },
                .lua_file => |h| .{ .id = task.id, .path = std.fmt.comptimePrint("{s}", .{h.path}), .nparams = h.nparams, .arg_mode = h.arg_mode },
            };
        }

        /// Runs task `index` with `ctx` prepared by the caller; logs failures.
        fn call(index: usize, ctx: *TaskContext) bool {
            inline for (task_list, 0..) |task, i| {
                if (i == index) {
                    lua_runtime.callTask(comptime luaHandler(task), ctx) catch |err| {
                        const label = if (task.name.len > 0) task.name else task.id;
                        if (ctx.error_len > 0) {
                            std.debug.print("lifecycle error kind={s} name={s} id={d} error={s}: {s}\n", .{ ctx.task.kind, label, ctx.task.id, @errorName(err), ctx.errorMessage() });
                        } else {
                            std.debug.print("lifecycle error kind={s} name={s} id={d} error={s}\n", .{ ctx.task.kind, label, ctx.task.id, @errorName(err) });
                        }
                        return false;
                    };
                    return true;
                }
            }
            return false;
        }

        fn runPlain(index: usize, info: TaskInfo) void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            var ctx = TaskContext{ .allocator = arena.allocator(), .io = io_global, .task = info };
            _ = call(index, &ctx);
        }

        fn fire(timer: *const scheduler_mod.Timer) void {
            const kind = inline for (task_list, 0..) |task, i| {
                if (i == timer.task) break comptime kindName(task.kind);
            } else "timer";
            const name = inline for (task_list, 0..) |task, i| {
                if (i == timer.task) break task.name;
            } else "";
            runPlain(timer.task, .{ .kind = kind, .name = name, .id = timer.id, .data = timer.data });
        }

        // --- WebSocket clients

        fn clientEvent(client: *ws_client.Client, event: ws_session.Event) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const name = inline for (task_list, 0..) |task, i| {
                if (i == client.kind) break task.name;
            } else "";
            var ctx = TaskContext{
                .allocator = arena.allocator(),
                .io = client.io,
                .task = .{ .kind = "ws_client", .name = name, .id = client.id },
                .ws = &client.session,
                .ws_event = event,
            };
            // Like a server route: a failing handler closes the connection (1011).
            if (!call(client.kind, &ctx)) return error.HandlerFailed;
            if (event.kind == .message and ctx.response_staged and ctx.response_body.len > 0) {
                try client.session.send(if (ctx.response_binary) .binary else .text, ctx.response_body);
            }
        }

        fn clientFailed(client: *ws_client.Client, reason: []const u8) void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const name = inline for (task_list, 0..) |task, i| {
                if (i == client.kind) break task.name;
            } else "";
            var ctx = TaskContext{
                .allocator = arena.allocator(),
                .io = client.io,
                .task = .{ .kind = "ws_client", .name = name, .id = client.id },
                .ws = &client.session,
                .ws_error = reason,
            };
            _ = call(client.kind, &ctx);
        }

        fn clientMode() ws_client.Mode {
            if (comptime @hasDecl(Executor, "adoptClient")) {
                return .{ .event_loop = .{ .adopt = Executor.adoptClient, .schedule = Executor.scheduleClient } };
            }
            return .thread;
        }

        // --- services for Lua (ctx:after, ctx:ws_connect, ...)

        fn findTask(comptime kind: anytype, name: []const u8) ?usize {
            inline for (task_list, 0..) |task, i| {
                if (task.kind == kind and std.mem.eql(u8, task.name, name)) return i;
            }
            return null;
        }

        fn serviceAfter(delay_ms: u32, interval_ms: u32, name: []const u8, data: []const u8) anyerror!u64 {
            const index = findTask(.task, name) orelse return error.UnknownTask;
            return scheduler.add(delay_ms, interval_ms, @intCast(index), data);
        }

        fn serviceCancel(id: u64) bool {
            return scheduler.cancel(id);
        }

        fn serviceConnect(name: []const u8, url: []const u8, headers: []const lua_runtime.Pair, state: []const lua_runtime.Pair) anyerror!u64 {
            const index = findTask(.ws_client, name) orelse return error.UnknownClient;
            var header_pairs: [32]ws_client.Pair = undefined;
            var state_pairs: [32]ws_client.Pair = undefined;
            if (headers.len > header_pairs.len or state.len > state_pairs.len) return error.TooManyEntries;
            for (headers, 0..) |h, i| header_pairs[i] = .{ .key = h.key, .value = h.value };
            for (state, 0..) |s, i| state_pairs[i] = .{ .key = s.key, .value = s.value };
            inline for (task_list, 0..) |task, i| {
                if (i == index) {
                    const w = task.websocket;
                    return ws_client.connect(io_global, url, .{
                        .kind = @intCast(i),
                        .spec = .{
                            .max_message_bytes = w.max_message_bytes,
                            .max_frame_bytes = w.max_frame_bytes,
                            .ping_interval_ms = w.ping_interval_ms,
                            .idle_timeout_ms = w.idle_timeout_ms,
                            .send_timeout_ms = w.send_timeout_ms,
                            .max_connections = w.max_connections,
                        },
                        .connect_timeout_ms = task.connect_timeout_ms,
                        .slot = &client_slots[i],
                        .headers = header_pairs[0..headers.len],
                        .state = state_pairs[0..state.len],
                        .dispatch = .{ .event = clientEvent, .failed = clientFailed },
                        .mode = clientMode(),
                        .scheduler = &scheduler,
                    });
                }
            }
            return error.UnknownClient;
        }

        fn serviceSend(id: u64, binary: bool, data: []const u8) anyerror!bool {
            return ws_session.hub().sendTo(io_global, id, if (binary) .binary else .text, data);
        }

        fn serviceClose(id: u64, code: u16, reason: []const u8) anyerror!bool {
            if (!websocket.isValidCloseCode(code)) return error.InvalidCloseCode;
            if (reason.len > 123) return error.CloseReasonTooLong;
            return ws_session.hub().close(io_global, id, code, reason);
        }

        const services: if (enabled) lua_runtime.Services else void = if (enabled) .{
            .after = serviceAfter,
            .cancel = serviceCancel,
            .ws_connect = serviceConnect,
            .ws_send = serviceSend,
            .ws_close = serviceClose,
        } else {};

        // --- the server's calls

        /// After the listeners are bound, before the first accept: runs the
        /// start hooks in order, then starts the declared timers.
        pub fn start(io: Io) void {
            if (comptime !enabled) return;
            io_global = io;
            scheduler = scheduler_mod.Scheduler.init(io, submitJob, fire);
            lua_runtime.installServices(&services);
            started = true;
            inline for (task_list, 0..) |task, i| {
                if (task.kind == .start) runPlain(i, .{ .kind = "start" });
            }
            inline for (task_list, 0..) |task, i| {
                if (task.kind == .timer) {
                    _ = scheduler.add(task.delay_ms, task.interval_ms, @intCast(i), task.data) catch |err| {
                        std.debug.print("lifecycle error kind=timer name={s} error={s}\n", .{ if (task.name.len > 0) task.name else task.id, @errorName(err) });
                    };
                }
            }
        }

        /// Graceful shutdown, before waiting for requests in flight: stops
        /// the timers (waiting up to 2 s for running ones), runs the stop
        /// hooks in order, then closes client connections with 1001.
        pub fn stop(io: Io) void {
            if (comptime !enabled) return;
            if (!started) return;
            started = false;
            scheduler.stop(2000);
            inline for (task_list, 0..) |task, i| {
                if (task.kind == .stop) runPlain(i, .{ .kind = "stop" });
            }
            ws_client.closeAll(io, 2000);
        }
    };
}
