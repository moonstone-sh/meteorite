//! Watchdog for blocked stream writes (docs/streaming.md).
//!
//! A write to a client that stopped reading blocks once the socket buffers
//! are full. If that client then closes without unread data, its kernel sends
//! a FIN, not a reset, and the server only learns the peer is gone from its
//! next zero-window probe, which TCP backs off to seconds or minutes. Until
//! then the producer stays blocked in the write.
//!
//! Every stream write registers its socket here while it runs. One thread
//! checks the registered sockets every 250 ms: when a write has been blocked
//! for a while and the peer has hung up, it shuts the socket down, so the
//! write fails and the producer sees the disconnect. POSIX only; elsewhere
//! writes are not watched.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const sse = @import("sse.zig");

pub const enabled = builtin.os.tag != .windows;

/// How long a write must have been blocked before its socket is checked.
pub const blocked_ms = 200;
const tick_ms = 250;

pub const Entry = struct {
    socket: std.posix.fd_t,
    since_ms: i64,
    shut: bool = false,
};

var mutex: Io.Mutex = .init;
var entries: std.ArrayList(*Entry) = .empty;
var started = std.atomic.Value(bool).init(false);

/// Registers a write on `socket` until `end`. `entry` must stay put meanwhile.
pub fn begin(io: Io, entry: *Entry, socket: std.posix.fd_t) void {
    if (comptime !enabled) return;
    entry.* = .{ .socket = socket, .since_ms = nowMs(io) };
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    entries.append(std.heap.smp_allocator, entry) catch return; // unwatched, as before
    if (!started.swap(true, .acq_rel)) {
        const thread = std.Thread.spawn(.{}, watch, .{io}) catch {
            started.store(false, .release);
            return;
        };
        thread.detach();
    }
}

/// The write returned. After this the socket may be closed and reused.
pub fn end(io: Io, entry: *Entry) void {
    if (comptime !enabled) return;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    for (entries.items, 0..) |item, i| {
        if (item == entry) {
            _ = entries.swapRemove(i);
            return;
        }
    }
}

fn nowMs(io: Io) i64 {
    return Io.Timestamp.now(io, .awake).toMilliseconds();
}

fn watch(io: Io) void {
    while (true) {
        io.sleep(.{ .nanoseconds = tick_ms * std.time.ns_per_ms }, .awake) catch {};
        const now = nowMs(io);
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        for (entries.items) |entry| check(entry, now);
    }
}

fn check(entry: *Entry, now: i64) void {
    if (entry.shut or now - entry.since_ms < blocked_ms) return;
    if (!sse.peerClosed(entry.socket)) return;
    entry.shut = true;
    // The socket stays open (its owner closes it): this only fails the write.
    _ = std.posix.system.shutdown(entry.socket, std.posix.system.SHUT.RDWR);
}

// ------------------------------------------------------------ tests

const testing = std.testing;

test "a long write to a peer that hung up gets its socket shut down" {
    if (comptime !enabled) return error.SkipZigTest;
    const io = testing.io;
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var client = try server.socket.address.connect(io, .{ .mode = .stream });
    var conn = try server.accept(io);
    defer conn.close(io);

    var entry: Entry = .{ .socket = conn.socket.handle, .since_ms = 0 };
    // A recent write, or a live peer: left alone.
    check(&entry, blocked_ms - 1);
    try testing.expect(!entry.shut);
    check(&entry, 10_000);
    try testing.expect(!entry.shut);

    // The peer sends its FIN (closes with nothing unread).
    client.close(io);
    io.sleep(.{ .nanoseconds = 20 * std.time.ns_per_ms }, .awake) catch {};
    check(&entry, blocked_ms - 1); // still too recent
    try testing.expect(!entry.shut);
    check(&entry, 10_000);
    try testing.expect(entry.shut);

    // Writes on the shut-down socket now fail instead of waiting.
    var wbuf: [64]u8 = undefined;
    var w = conn.writer(io, &wbuf);
    const failed = blk: {
        w.interface.writeAll("data") catch break :blk true;
        w.interface.flush() catch break :blk true;
        break :blk false;
    };
    try testing.expect(failed);
}

test "begin and end register and forget a write" {
    if (comptime !enabled) return error.SkipZigTest;
    const io = testing.io;
    var entry: Entry = undefined;
    begin(io, &entry, 0);
    try testing.expect(std.mem.indexOfScalar(*Entry, entries.items, &entry) != null);
    end(io, &entry);
    try testing.expect(std.mem.indexOfScalar(*Entry, entries.items, &entry) == null);
}
