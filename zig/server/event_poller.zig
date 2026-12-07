//! One-shot read readiness for the event-loop strategy (docs/event-loop.md):
//! epoll on Linux, kqueue on macOS and the BSDs. A socket is armed with a
//! pointer; when it becomes readable (or the peer hangs up) `wait` returns
//! that pointer once and the socket stays disarmed until `arm` is called
//! again, so exactly one worker handles a connection at a time.
const std = @import("std");
const builtin = @import("builtin");

pub const supported = switch (builtin.os.tag) {
    .linux => true,
    .macos, .ios, .freebsd, .netbsd, .openbsd, .dragonfly => true,
    else => false,
};

const is_linux = builtin.os.tag == .linux;
const linux = std.os.linux;

pub const Poller = struct {
    fd: i32,

    pub fn init() !Poller {
        if (comptime !supported) return error.EventLoopUnsupported;
        if (comptime is_linux) {
            const rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
            if (linux.errno(rc) != .SUCCESS) return error.PollerInitFailed;
            return .{ .fd = @intCast(rc) };
        } else {
            const fd = std.c.kqueue();
            if (fd < 0) return error.PollerInitFailed;
            return .{ .fd = fd };
        }
    }

    pub fn deinit(self: *Poller) void {
        if (comptime is_linux) {
            _ = linux.close(self.fd);
        } else {
            _ = std.c.close(self.fd);
        }
    }

    /// Arms `socket` for one readiness event carrying `ptr`. The first call
    /// registers it; later calls re-arm it.
    pub fn arm(self: *Poller, socket: i32, ptr: *anyopaque, first: bool) !void {
        if (comptime is_linux) {
            var event: linux.epoll_event = .{
                .events = linux.EPOLL.IN | linux.EPOLL.RDHUP | linux.EPOLL.ONESHOT,
                .data = .{ .ptr = @intFromPtr(ptr) },
            };
            const op: u32 = if (first) linux.EPOLL.CTL_ADD else linux.EPOLL.CTL_MOD;
            const rc = linux.epoll_ctl(self.fd, op, socket, &event);
            if (linux.errno(rc) != .SUCCESS) return error.PollerArmFailed;
        } else {
            const change = std.c.Kevent{
                .ident = @intCast(socket),
                .filter = std.c.EVFILT.READ,
                .flags = std.c.EV.ADD | std.c.EV.ONESHOT,
                .fflags = 0,
                .data = 0,
                .udata = @intFromPtr(ptr),
            };
            var none: [0]std.c.Kevent = undefined;
            const rc = std.c.kevent(self.fd, @ptrCast(&change), 1, &none, 0, null);
            if (rc < 0) return error.PollerArmFailed;
        }
    }

    /// Forgets `socket` (call before closing it while it may still be armed).
    pub fn remove(self: *Poller, socket: i32) void {
        if (comptime is_linux) {
            _ = linux.epoll_ctl(self.fd, linux.EPOLL.CTL_DEL, socket, null);
        } else {
            const change = std.c.Kevent{
                .ident = @intCast(socket),
                .filter = std.c.EVFILT.READ,
                .flags = std.c.EV.DELETE,
                .fflags = 0,
                .data = 0,
                .udata = 0,
            };
            var none: [0]std.c.Kevent = undefined;
            _ = std.c.kevent(self.fd, @ptrCast(&change), 1, &none, 0, null);
        }
    }

    pub const max_batch = 256;

    /// Waits up to `timeout_ms` (-1: forever) and fills `out` with the
    /// pointers of ready sockets. Returns how many.
    pub fn wait(self: *Poller, out: *[max_batch]*anyopaque, timeout_ms: i32) usize {
        if (comptime is_linux) {
            var events: [max_batch]linux.epoll_event = undefined;
            const rc = linux.epoll_wait(self.fd, &events, max_batch, timeout_ms);
            if (linux.errno(rc) != .SUCCESS) return 0; // EINTR
            for (events[0..rc], 0..) |event, i| out[i] = @ptrFromInt(event.data.ptr);
            return rc;
        } else {
            var events: [max_batch]std.c.Kevent = undefined;
            var ts: std.c.timespec = .{ .sec = @divTrunc(timeout_ms, 1000), .nsec = @rem(timeout_ms, 1000) * std.time.ns_per_ms };
            var none: [0]std.c.Kevent = undefined;
            const rc = std.c.kevent(self.fd, &none, 0, &events, max_batch, if (timeout_ms < 0) null else &ts);
            if (rc <= 0) return 0;
            const n: usize = @intCast(rc);
            for (events[0..n], 0..) |event, i| out[i] = @ptrFromInt(event.udata);
            return n;
        }
    }
};

// ------------------------------------------------------------ tests

const testing = std.testing;

test "one-shot readiness: reported once, again after re-arming" {
    if (comptime !supported) return error.SkipZigTest;
    const io = testing.io;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var client = try server.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    var conn = try server.accept(io);
    defer conn.close(io);

    var poller = try Poller.init();
    defer poller.deinit();
    var marker: u8 = 0;
    var ready: [Poller.max_batch]*anyopaque = undefined;
    try poller.arm(conn.socket.handle, &marker, true);
    try testing.expectEqual(@as(usize, 0), poller.wait(&ready, 20)); // idle

    var wbuf: [16]u8 = undefined;
    var w = client.writer(io, &wbuf);
    try w.interface.writeAll("ping");
    try w.interface.flush();
    try testing.expectEqual(@as(usize, 1), poller.wait(&ready, 1000));
    try testing.expectEqual(@as(*anyopaque, &marker), ready[0]);
    // One-shot: still readable, but not reported until re-armed.
    try testing.expectEqual(@as(usize, 0), poller.wait(&ready, 20));
    try poller.arm(conn.socket.handle, &marker, false);
    try testing.expectEqual(@as(usize, 1), poller.wait(&ready, 1000));

    // A hang-up is reported as readiness too.
    var rbuf: [16]u8 = undefined;
    var r = conn.reader(io, &rbuf);
    try r.interface.fill(4);
    r.interface.toss(4);
    try poller.arm(conn.socket.handle, &marker, false);
    try testing.expectEqual(@as(usize, 0), poller.wait(&ready, 20));
    client.close(io);
    client = try server.socket.address.connect(io, .{ .mode = .stream }); // keep defer valid
    try testing.expectEqual(@as(usize, 1), poller.wait(&ready, 1000));
    poller.remove(conn.socket.handle);
}
