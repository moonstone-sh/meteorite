//! Topic hub for WebSocket and SSE connections, backend-neutral.
//!
//! Connections register a `Sink` under an id and subscribe it to topics; any
//! handler on any thread can `publish` to a topic. Delivery never happens under
//! the hub lock: `publish` takes a reference on each subscriber, unlocks, then
//! sends, so a slow socket delays only its own delivery and a connection that
//! closes mid-publish is not freed while in use. Sinks decide what a failed
//! send means (the thread strategy closes the connection after a send timeout;
//! an event loop would queue with a bound).
const std = @import("std");
const Io = std.Io;
const MessageKind = @import("websocket.zig").MessageKind;

pub const ConnectionId = u64;

pub const Sink = struct {
    ptr: *anyopaque,
    /// `topic` lets a sink label the message (SSE uses it as the event name).
    send: *const fn (ptr: *anyopaque, topic: []const u8, kind: MessageKind, data: []const u8) anyerror!void,
    /// Reference counting so a publish in flight keeps the connection alive.
    retain: *const fn (ptr: *anyopaque) void,
    release: *const fn (ptr: *anyopaque) void,
    /// WebSocket sessions only: starts the close handshake. Its presence is
    /// what lets `sendTo` and `close` address a connection by id.
    close: ?*const fn (ptr: *anyopaque, code: u16, reason: []const u8) void = null,
};

pub const PublishResult = struct { delivered: usize = 0, failed: usize = 0 };

pub const Hub = struct {
    allocator: std.mem.Allocator,
    mutex: Io.Mutex = .init,
    /// topic -> subscribed connection ids
    topics: std.StringHashMapUnmanaged(std.AutoArrayHashMapUnmanaged(ConnectionId, void)) = .empty,
    sinks: std.AutoHashMapUnmanaged(ConnectionId, Sink) = .empty,
    next_id: std.atomic.Value(ConnectionId) = .init(1),

    pub fn init(allocator: std.mem.Allocator) Hub {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Hub) void {
        var it = self.topics.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(self.allocator);
        }
        self.topics.deinit(self.allocator);
        self.sinks.deinit(self.allocator);
    }

    pub fn register(self: *Hub, io: Io, sink: Sink) !ConnectionId {
        const id = self.reserveId();
        try self.registerAs(io, id, sink);
        return id;
    }

    /// An id for a connection that registers later (an outgoing WebSocket
    /// gets its id when it is dialed, and registers once it is open).
    pub fn reserveId(self: *Hub) ConnectionId {
        return self.next_id.fetchAdd(1, .monotonic);
    }

    pub fn registerAs(self: *Hub, io: Io, id: ConnectionId, sink: Sink) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try self.sinks.put(self.allocator, id, sink);
    }

    /// The WebSocket registered under `id`, retained (release it), or null.
    fn retainWebSocket(self: *Hub, io: Io, id: ConnectionId) ?Sink {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const sink = self.sinks.get(id) orelse return null;
        if (sink.close == null) return null;
        sink.retain(sink.ptr);
        return sink;
    }

    /// Sends one message to the WebSocket `id` (any thread). False when no
    /// such connection is open; errors are the session's (closed, too big).
    pub fn sendTo(self: *Hub, io: Io, id: ConnectionId, kind: MessageKind, data: []const u8) !bool {
        const sink = self.retainWebSocket(io, id) orelse return false;
        defer sink.release(sink.ptr);
        try sink.send(sink.ptr, "", kind, data);
        return true;
    }

    /// Starts closing the WebSocket `id`. False when no such connection is open.
    pub fn close(self: *Hub, io: Io, id: ConnectionId, code: u16, reason: []const u8) bool {
        const sink = self.retainWebSocket(io, id) orelse return false;
        defer sink.release(sink.ptr);
        sink.close.?(sink.ptr, code, reason);
        return true;
    }

    /// Removes the connection from every topic. Call once, before freeing it.
    pub fn unregister(self: *Hub, io: Io, id: ConnectionId) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        _ = self.sinks.remove(id);
        var it = self.topics.iterator();
        var empty: std.ArrayList([]const u8) = .empty;
        defer empty.deinit(self.allocator);
        while (it.next()) |entry| {
            _ = entry.value_ptr.swapRemove(id);
            if (entry.value_ptr.count() == 0) empty.append(self.allocator, entry.key_ptr.*) catch {};
        }
        for (empty.items) |topic| self.dropTopic(topic);
    }

    pub fn subscribe(self: *Hub, io: Io, id: ConnectionId, topic: []const u8) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!self.sinks.contains(id)) return error.UnknownConnection;
        const gop = try self.topics.getOrPut(self.allocator, topic);
        if (!gop.found_existing) {
            gop.key_ptr.* = self.allocator.dupe(u8, topic) catch |err| {
                _ = self.topics.remove(topic);
                return err;
            };
            gop.value_ptr.* = .empty;
        }
        try gop.value_ptr.put(self.allocator, id, {});
    }

    pub fn unsubscribe(self: *Hub, io: Io, id: ConnectionId, topic: []const u8) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const set = self.topics.getPtr(topic) orelse return;
        _ = set.swapRemove(id);
        if (set.count() == 0) self.dropTopic(topic);
    }

    fn dropTopic(self: *Hub, topic: []const u8) void {
        const kv = self.topics.fetchRemove(topic) orelse return;
        var set = kv.value;
        set.deinit(self.allocator);
        self.allocator.free(kv.key);
    }

    pub fn subscriberCount(self: *Hub, io: Io, topic: []const u8) usize {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return if (self.topics.get(topic)) |set| set.count() else 0;
    }

    /// Sends to every subscriber of `topic` except `except` (e.g. the sender).
    pub fn publish(self: *Hub, io: Io, topic: []const u8, kind: MessageKind, data: []const u8, except: ?ConnectionId) !PublishResult {
        var targets: std.ArrayList(Sink) = .empty;
        defer targets.deinit(self.allocator);
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            const set = self.topics.get(topic) orelse return .{};
            try targets.ensureTotalCapacity(self.allocator, set.count());
            for (set.keys()) |id| {
                if (except != null and id == except.?) continue;
                const sink = self.sinks.get(id) orelse continue;
                sink.retain(sink.ptr);
                targets.appendAssumeCapacity(sink);
            }
        }
        var result: PublishResult = .{};
        for (targets.items) |sink| {
            if (sink.send(sink.ptr, topic, kind, data)) |_| {
                result.delivered += 1;
            } else |_| {
                result.failed += 1;
            }
            sink.release(sink.ptr);
        }
        return result;
    }
};

// ------------------------------------------------------------ tests

const testing = std.testing;

const FakeConn = struct {
    received: std.ArrayList(u8) = .empty,
    refs: usize = 1,
    fail: bool = false,

    fn sink(self: *FakeConn) Sink {
        return .{ .ptr = self, .send = send, .retain = retain, .release = release };
    }
    fn send(ptr: *anyopaque, topic: []const u8, kind: MessageKind, data: []const u8) anyerror!void {
        _ = topic;
        const self: *FakeConn = @ptrCast(@alignCast(ptr));
        if (self.fail) return error.SendTimeout;
        try self.received.append(testing.allocator, if (kind == .text) 'T' else 'B');
        try self.received.appendSlice(testing.allocator, data);
    }
    fn retain(ptr: *anyopaque) void {
        const self: *FakeConn = @ptrCast(@alignCast(ptr));
        self.refs += 1;
    }
    fn release(ptr: *anyopaque) void {
        const self: *FakeConn = @ptrCast(@alignCast(ptr));
        self.refs -= 1;
    }
};

test "publish reaches subscribers, skips the sender, counts failures" {
    const io = testing.io;
    var hub = Hub.init(testing.allocator);
    defer hub.deinit();
    var a: FakeConn = .{};
    var b: FakeConn = .{};
    var c: FakeConn = .{ .fail = true };
    defer a.received.deinit(testing.allocator);
    defer b.received.deinit(testing.allocator);
    const ia = try hub.register(io, a.sink());
    const ib = try hub.register(io, b.sink());
    const ic = try hub.register(io, c.sink());
    try hub.subscribe(io, ia, "pack:1");
    try hub.subscribe(io, ib, "pack:1");
    try hub.subscribe(io, ic, "pack:1");
    try hub.subscribe(io, ib, "pack:2");

    const r = try hub.publish(io, "pack:1", .text, "hi", ia);
    try testing.expectEqual(@as(usize, 1), r.delivered);
    try testing.expectEqual(@as(usize, 1), r.failed);
    try testing.expectEqualStrings("", a.received.items);
    try testing.expectEqualStrings("Thi", b.received.items);
    try testing.expectEqual(@as(usize, 1), b.refs); // released after delivery

    _ = try hub.publish(io, "pack:2", .binary, "x", null);
    try testing.expectEqualStrings("ThiBx", b.received.items);
    try testing.expectEqual(@as(usize, 0), (try hub.publish(io, "nobody", .text, "x", null)).delivered);
}

test "unsubscribe and unregister clean up topics" {
    const io = testing.io;
    var hub = Hub.init(testing.allocator);
    defer hub.deinit();
    var a: FakeConn = .{};
    defer a.received.deinit(testing.allocator);
    const ia = try hub.register(io, a.sink());
    try hub.subscribe(io, ia, "t");
    try hub.subscribe(io, ia, "t"); // idempotent
    try testing.expectEqual(@as(usize, 1), hub.subscriberCount(io, "t"));
    hub.unsubscribe(io, ia, "t");
    try testing.expectEqual(@as(usize, 0), hub.subscriberCount(io, "t"));
    try hub.subscribe(io, ia, "u");
    hub.unregister(io, ia);
    try testing.expectEqual(@as(usize, 0), hub.subscriberCount(io, "u"));
    try testing.expectError(error.UnknownConnection, hub.subscribe(io, ia, "v"));
    try testing.expectEqual(@as(usize, 0), hub.topics.count());
}

test "sendTo and close address WebSockets by id" {
    const io = testing.io;
    var hub = Hub.init(testing.allocator);
    defer hub.deinit();
    var a: FakeConn = .{};
    defer a.received.deinit(testing.allocator);
    const Closer = struct {
        var code: u16 = 0;
        fn close(_: *anyopaque, c: u16, _: []const u8) void {
            code = c;
        }
    };
    var ws_sink = a.sink();
    ws_sink.close = Closer.close;
    const id = hub.reserveId();
    try testing.expect(!try hub.sendTo(io, id, .text, "early")); // not registered yet
    try hub.registerAs(io, id, ws_sink);
    try testing.expect(try hub.sendTo(io, id, .binary, "x"));
    try testing.expectEqualStrings("Bx", a.received.items);
    try testing.expect(hub.close(io, id, 1001, "bye"));
    try testing.expectEqual(@as(u16, 1001), Closer.code);
    try testing.expectEqual(@as(usize, 1), a.refs);
    // An SSE-like sink (no close) is not addressable.
    var b: FakeConn = .{};
    defer b.received.deinit(testing.allocator);
    const ib = try hub.register(io, b.sink());
    try testing.expect(!try hub.sendTo(io, ib, .text, "x"));
    hub.unregister(io, id);
    try testing.expect(!hub.close(io, id, 1000, ""));
}
