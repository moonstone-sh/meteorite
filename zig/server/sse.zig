//! Server-Sent Events, backend-neutral: event formatting, and a hub subscriber
//! with a bounded queue that a request thread waits on.
//!
//! A handler that serves an SSE stream keeps its connection's thread (like a
//! WebSocket session). Published messages are queued by the publishing thread
//! and written by the handler's thread, so a slow client never blocks a
//! publisher; when the queue overflows, the subscriber is marked lagging and
//! the stream ends (clients reconnect and resume with Last-Event-ID).
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const MessageKind = @import("websocket.zig").MessageKind;
const ws_hub = @import("ws_hub.zig");

pub const EventFields = struct {
    event: []const u8 = "",
    id: []const u8 = "",
    retry_ms: ?u32 = null,
};

fn hasLineBreak(value: []const u8) bool {
    return std.mem.indexOfAny(u8, value, "\r\n") != null;
}

/// Writes one event. Data may span lines: each becomes its own `data:` line.
pub fn writeEvent(w: *Io.Writer, data: []const u8, fields: EventFields) !void {
    if (hasLineBreak(fields.event) or hasLineBreak(fields.id)) return error.InvalidEventField;
    // The spec ignores ids containing NUL; refuse instead of silently losing it.
    if (std.mem.indexOfScalar(u8, fields.id, 0) != null) return error.InvalidEventField;
    if (fields.event.len > 0) try w.print("event: {s}\n", .{fields.event});
    if (fields.id.len > 0) try w.print("id: {s}\n", .{fields.id});
    if (fields.retry_ms) |retry| try w.print("retry: {d}\n", .{retry});
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        try w.print("data: {s}\n", .{std.mem.trimEnd(u8, line, "\r")});
    }
    try w.writeAll("\n");
}

/// A comment line; clients ignore it. Used for keep-alives.
pub fn writeComment(w: *Io.Writer, text: []const u8) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| try w.print(": {s}\n", .{std.mem.trimEnd(u8, line, "\r")});
}

pub const Message = struct {
    topic: []u8,
    data: []u8,
    kind: MessageKind,

    pub fn deinit(self: Message, allocator: std.mem.Allocator) void {
        allocator.free(self.topic);
        allocator.free(self.data);
    }
};

pub const Limits = struct {
    max_messages: usize = 256,
    max_bytes: usize = 1 << 20,
};

pub const Subscriber = struct {
    allocator: std.mem.Allocator,
    io: Io,
    hub: *ws_hub.Hub,
    limits: Limits,
    id: ?ws_hub.ConnectionId = null,
    mutex: Io.Mutex = .init,
    queue: std.ArrayList(Message) = .empty,
    queued_bytes: usize = 0,
    /// Set when the queue overflowed: the stream should end.
    lagging: bool = false,
    wake: Io.Event = .unset,
    refs: std.atomic.Value(u32) = .init(1),

    pub fn init(allocator: std.mem.Allocator, io: Io, hub: *ws_hub.Hub, limits: Limits) Subscriber {
        return .{ .allocator = allocator, .io = io, .hub = hub, .limits = limits };
    }

    /// Joins the hub on first use.
    fn ensureRegistered(self: *Subscriber) !ws_hub.ConnectionId {
        if (self.id) |id| return id;
        const id = try self.hub.register(self.io, .{ .ptr = self, .send = sinkSend, .retain = sinkRetain, .release = sinkRelease });
        self.id = id;
        return id;
    }

    pub fn subscribe(self: *Subscriber, topic: []const u8) !void {
        try self.hub.subscribe(self.io, try self.ensureRegistered(), topic);
    }

    pub fn unsubscribe(self: *Subscriber, topic: []const u8) void {
        if (self.id) |id| self.hub.unsubscribe(self.io, id, topic);
    }

    /// Leaves the hub, waits out publishers still delivering, frees the queue.
    pub fn deinit(self: *Subscriber) void {
        if (self.id) |id| {
            self.hub.unregister(self.io, id);
            while (self.refs.load(.acquire) > 1) std.Thread.yield() catch {};
        }
        for (self.queue.items) |message| message.deinit(self.allocator);
        self.queue.deinit(self.allocator);
    }

    fn sinkSend(ptr: *anyopaque, topic: []const u8, kind: MessageKind, data: []const u8) anyerror!void {
        const self: *Subscriber = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.lagging) return error.SubscriberLagging;
        if (self.queue.items.len >= self.limits.max_messages or self.queued_bytes + data.len > self.limits.max_bytes) {
            self.lagging = true;
            self.wake.set(self.io);
            return error.SubscriberLagging;
        }
        const topic_copy = try self.allocator.dupe(u8, topic);
        errdefer self.allocator.free(topic_copy);
        const data_copy = try self.allocator.dupe(u8, data);
        errdefer self.allocator.free(data_copy);
        try self.queue.append(self.allocator, .{ .topic = topic_copy, .data = data_copy, .kind = kind });
        self.queued_bytes += data.len;
        self.wake.set(self.io);
    }

    fn sinkRetain(ptr: *anyopaque) void {
        const self: *Subscriber = @ptrCast(@alignCast(ptr));
        _ = self.refs.fetchAdd(1, .acq_rel);
    }

    fn sinkRelease(ptr: *anyopaque) void {
        const self: *Subscriber = @ptrCast(@alignCast(ptr));
        _ = self.refs.fetchSub(1, .acq_rel);
    }

    pub const Wait = union(enum) {
        /// Owned by the caller: free with `Message.deinit(subscriber.allocator)`.
        message: Message,
        timeout,
        lagging,
    };

    /// The next queued message, waiting up to `timeout_ms` for one.
    pub fn wait(self: *Subscriber, timeout_ms: u32) Wait {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.popLocked()) |message| return .{ .message = message };
            if (self.lagging) return .lagging;
            // Only this thread waits, so resetting here cannot strand a waiter.
            self.wake.reset();
        }
        self.wake.waitTimeout(self.io, .{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } }) catch {};
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.popLocked()) |message| return .{ .message = message };
        if (self.lagging) return .lagging;
        return .timeout;
    }

    fn popLocked(self: *Subscriber) ?Message {
        if (self.queue.items.len == 0) return null;
        const message = self.queue.orderedRemove(0);
        self.queued_bytes -= message.data.len;
        return message;
    }
};

/// True when the peer has closed its side of the socket (or reset it). POSIX
/// only, and never blocks; elsewhere it returns false and a disconnect shows
/// up on the next write (keep-alives make sure there is one).
pub fn peerClosed(handle: anytype) bool {
    if (comptime builtin.os.tag == .windows) return false;
    const posix = std.posix;
    // POLLRDHUP (peer shut down its writing half); std only names the epoll one.
    const rdhup: i16 = if (comptime builtin.os.tag == .linux) 0x2000 else 0;
    var fds = [_]posix.pollfd{.{ .fd = handle, .events = posix.POLL.IN | rdhup, .revents = 0 }};
    const ready = posix.poll(&fds, 0) catch return false;
    if (ready == 0) return false;
    const revents = fds[0].revents;
    if (revents & (posix.POLL.HUP | posix.POLL.ERR | rdhup) != 0) return true;
    if (revents & posix.POLL.IN != 0) {
        // Readable: EOF means closed; data (a client should send none) does not.
        var byte: [1]u8 = undefined;
        const rc = posix.system.recvfrom(handle, &byte, 1, posix.MSG.PEEK | posix.MSG.DONTWAIT, null, null);
        return switch (posix.errno(rc)) {
            .SUCCESS => rc == 0,
            .AGAIN => false,
            else => true,
        };
    }
    return false;
}

// ------------------------------------------------------------ tests

const testing = std.testing;

test "events: fields, multi-line data, comments" {
    var buf: [256]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try writeEvent(&w, "line one\nline two\r\nthree", .{ .event = "update", .id = "42", .retry_ms = 3000 });
    try writeComment(&w, "keep-alive");
    try writeEvent(&w, "", .{});
    try testing.expectEqualStrings(
        "event: update\nid: 42\nretry: 3000\ndata: line one\ndata: line two\ndata: three\n\n: keep-alive\ndata: \n\n",
        w.buffered(),
    );
    try testing.expectError(error.InvalidEventField, writeEvent(&w, "x", .{ .event = "a\nb" }));
    try testing.expectError(error.InvalidEventField, writeEvent(&w, "x", .{ .id = "a\x00" }));
}

test "subscriber: queued delivery, timeout, overflow marks lagging" {
    const io = testing.io;
    var hub = ws_hub.Hub.init(testing.allocator);
    defer hub.deinit();
    var sub = Subscriber.init(testing.allocator, io, &hub, .{ .max_messages = 2, .max_bytes = 64 });
    defer sub.deinit();
    try sub.subscribe("pack:1");

    try testing.expect(sub.wait(10) == .timeout);
    const r1 = try hub.publish(io, "pack:1", .text, "hello", null);
    try testing.expectEqual(@as(usize, 1), r1.delivered);
    switch (sub.wait(1000)) {
        .message => |m| {
            defer m.deinit(testing.allocator);
            try testing.expectEqualStrings("pack:1", m.topic);
            try testing.expectEqualStrings("hello", m.data);
        },
        else => return error.TestUnexpectedResult,
    }
    _ = try hub.publish(io, "pack:1", .text, "a", null);
    _ = try hub.publish(io, "pack:1", .text, "b", null);
    const r3 = try hub.publish(io, "pack:1", .text, "c", null); // third overflows
    try testing.expectEqual(@as(usize, 1), r3.failed);
    // Queued messages drain first, then the stream learns it lagged.
    for ([_][]const u8{ "a", "b" }) |expected| switch (sub.wait(10)) {
        .message => |m| {
            defer m.deinit(testing.allocator);
            try testing.expectEqualStrings(expected, m.data);
        },
        else => return error.TestUnexpectedResult,
    };
    try testing.expect(sub.wait(10) == .lagging);
}

test "subscriber: a publish from another thread wakes the waiter" {
    const io = testing.io;
    var hub = ws_hub.Hub.init(testing.allocator);
    defer hub.deinit();
    var sub = Subscriber.init(testing.allocator, io, &hub, .{});
    defer sub.deinit();
    try sub.subscribe("t");
    const Publisher = struct {
        fn run(h: *ws_hub.Hub, pio: Io) void {
            pio.sleep(.{ .nanoseconds = 50 * std.time.ns_per_ms }, .awake) catch {};
            _ = h.publish(pio, "t", .text, "late", null) catch {};
        }
    };
    const thread = try std.Thread.spawn(.{}, Publisher.run, .{ &hub, io });
    defer thread.join();
    const started = Io.Timestamp.now(io, .awake).toMilliseconds();
    switch (sub.wait(5000)) {
        .message => |m| m.deinit(testing.allocator),
        else => return error.TestUnexpectedResult,
    }
    try testing.expect(Io.Timestamp.now(io, .awake).toMilliseconds() - started < 2000);
}

test "peerClosed notices a closed socket" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var client = try server.socket.address.connect(io, .{ .mode = .stream });
    var conn = try server.accept(io);
    defer conn.close(io);
    try testing.expect(!peerClosed(conn.socket.handle));
    client.close(io);
    io.sleep(.{ .nanoseconds = 20 * std.time.ns_per_ms }, .awake) catch {};
    try testing.expect(peerClosed(conn.socket.handle));
}
