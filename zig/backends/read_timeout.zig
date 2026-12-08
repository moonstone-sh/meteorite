//! Read timeouts for the concurrent backends (fast_http in every strategy,
//! ipc_unixsocket_http, ipc_unixsocket): how long a connection may keep the
//! server waiting for it.
//!
//! - **idle** (`idle_ms`): waiting for the first byte of a request (or frame)
//!   on a connection with nothing buffered: a new connection, or a keep-alive
//!   one between requests. Out of time, the connection is closed.
//! - **read** (`read_ms`): once the first byte has arrived, the whole request
//!   head (HTTP) or the whole frame (meteorite.ipc.v0) must arrive within it;
//!   after the head, each body read waits at most this long.
//!
//! 0 disables either. A connection out of time is closed without a response
//! (a client that stalled will not read one), and later reads on it fail at
//! once.
//!
//! Responses being written (SSE, `ctx:stream`, `send_file`) do not read, so
//! the timeouts do not apply to them. WebSocket sessions read through their
//! own reader with their own `idle_timeout_ms`/ping (docs/websockets.md).
//!
//! The backends read through `Io.net.Stream.Reader`; the timeout wraps its
//! vtable so each read that would block first poll()s the socket, bounded.
//! SO_RCVTIMEO is no option: Zig 0.16's Io.Threaded treats EAGAIN from a read
//! as a bug. Under the event-loop strategy, parked connections are closed by
//! the loop after `idle_ms` instead (they hold no worker meanwhile). Not
//! applied on Windows.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const supported = builtin.os.tag != .windows;

pub const Timeouts = struct {
    /// A started request head or frame must arrive within this; each body
    /// read waits at most this long. 0: no limit.
    read_ms: u32 = 10_000,
    /// A connection with no request under way is closed after this. 0: never.
    idle_ms: u32 = 60_000,
};

/// Per-connection state; a Request keeps it in a field named `timeout`.
pub const State = struct {
    base_vtable: *const Io.Reader.VTable = undefined,
    installed: bool = false,
    phase: Phase = .body,
    /// While `.head`: reads give up at this time.
    deadline: ?Io.Timestamp = null,
    /// A read ran out of time: later reads fail at once.
    timed_out: bool = false,
    /// The socket is known to be readable (the event loop just reported it):
    /// the next read needs no poll first.
    known_readable: bool = false,
};

pub const Phase = enum {
    /// Waiting for a request to start (idle limit).
    idle,
    /// A request head or frame has started (read limit for all of it).
    head,
    /// Body and anything else (read limit per read).
    body,
};

/// Read timeouts for `Request`, which has `stream: Io.net.Stream`,
/// `reader: Io.net.Stream.Reader` and `timeout: State`, with the limits in
/// `settings`.
pub fn Timed(comptime Request: type, comptime settings: *const Timeouts) type {
    return struct {
        /// Wraps `req.reader` (call again whenever it is re-created).
        pub fn install(req: *Request) void {
            req.timeout = .{};
            if (comptime !supported) return;
            req.timeout.base_vtable = req.reader.interface.vtable;
            req.timeout.installed = true;
            req.reader.interface.vtable = &vtable;
        }

        /// A request head (or frame) is about to be read: the idle limit
        /// applies until its first byte, then the read limit for all of it.
        pub fn beginHead(req: *Request) void {
            if (req.reader.interface.bufferedLen() > 0) {
                startHead(req);
            } else {
                req.timeout.phase = .idle;
                req.timeout.deadline = null;
            }
        }

        /// The head is in: from now on each read waits at most `read_ms`.
        pub fn endHead(req: *Request) void {
            req.timeout.phase = .body;
            req.timeout.deadline = null;
        }

        /// The socket was just reported readable: skip the next poll.
        pub fn readable(req: *Request) void {
            req.timeout.known_readable = true;
        }

        pub fn timedOut(req: *const Request) bool {
            return req.timeout.timed_out;
        }

        fn startHead(req: *Request) void {
            req.timeout.phase = .head;
            req.timeout.deadline = if (settings.read_ms > 0)
                Io.Timestamp.now(req.reader.io, .awake).addDuration(.fromMilliseconds(settings.read_ms))
            else
                null;
        }

        const vtable: Io.Reader.VTable = .{ .stream = timedStream, .readVec = timedReadVec };

        fn owner(r: *Io.Reader) *Request {
            const stream_reader: *Io.net.Stream.Reader = @alignCast(@fieldParentPtr("interface", r));
            return @alignCast(@fieldParentPtr("reader", stream_reader));
        }

        fn timedStream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
            const req = owner(r);
            try waitReadable(req);
            return req.timeout.base_vtable.stream(r, w, limit);
        }

        fn timedReadVec(r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
            const req = owner(r);
            try waitReadable(req);
            return req.timeout.base_vtable.readVec(r, data);
        }

        /// Waits, bounded by the phase's limit, until the socket is readable.
        /// Out of time: error.ReadFailed with `reader.err` = error.Timeout.
        fn waitReadable(req: *Request) error{ReadFailed}!void {
            const state = &req.timeout;
            if (state.timed_out) return error.ReadFailed;
            if (state.known_readable) {
                state.known_readable = false;
                if (state.phase == .idle) startHead(req);
                return;
            }
            // null: nothing to bound; -1: wait for readability without limit
            // (to start the head's clock at its first byte).
            const wait_ms: ?i32 = switch (state.phase) {
                .idle => if (settings.idle_ms > 0) clampMs(settings.idle_ms) else if (settings.read_ms > 0) -1 else null,
                .head => if (state.deadline) |deadline|
                    clampMs(@max(0, Io.Timestamp.now(req.reader.io, .awake).durationTo(deadline).toMilliseconds()))
                else
                    null,
                .body => if (settings.read_ms > 0) clampMs(settings.read_ms) else null,
            };
            if (wait_ms) |ms| {
                var fds = [_]std.posix.pollfd{.{ .fd = req.stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
                // A failed poll leaves the outcome to the read itself.
                const ready = std.posix.poll(&fds, ms) catch 1;
                if (ready == 0) {
                    req.reader.err = error.Timeout;
                    state.timed_out = true;
                    return error.ReadFailed;
                }
            }
            if (state.phase == .idle) startHead(req);
        }

        fn clampMs(ms: i64) i32 {
            return @intCast(std.math.clamp(ms, 0, std.math.maxInt(i32)));
        }
    };
}

const TestRequest = struct {
    stream: Io.net.Stream,
    reader: Io.net.Stream.Reader = undefined,
    timeout: State = .{},
    buffer: [64]u8 = undefined,
};

var test_settings: Timeouts = .{ .read_ms = 150, .idle_ms = 300 };

/// A connected pair over a Unix socket in a temp dir: (server side, client).
fn testPair(io: Io, tmp: *std.testing.TmpDir) !struct { Io.net.Server, Io.net.Stream, Io.net.Stream } {
    var dir_buf: [Io.net.UnixAddress.max_len]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    var path_buf: [Io.net.UnixAddress.max_len]u8 = undefined;
    const socket_path = try std.fmt.bufPrint(&path_buf, "{s}/t.sock", .{dir_buf[0..dir_len]});
    const address = try Io.net.UnixAddress.init(socket_path);
    var server = try address.listen(io, .{});
    errdefer server.deinit(io);
    const client = try address.connect(io);
    const accepted = try server.accept(io);
    return .{ server, accepted, client };
}

fn elapsedMs(io: Io, since: Io.Timestamp) i64 {
    return since.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
}

test "idle limit until the first byte, then the read limit for the whole head" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    const timed = Timed(TestRequest, &test_settings);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Nothing sent: the idle limit closes it.
    {
        var server, const accepted, const client = try testPair(io, &tmp);
        defer server.deinit(io);
        defer client.close(io);
        defer accepted.close(io);
        var req: TestRequest = .{ .stream = accepted };
        req.reader = accepted.reader(io, &req.buffer);
        timed.install(&req);
        timed.beginHead(&req);
        const started = Io.Timestamp.now(io, .awake);
        try std.testing.expectError(error.ReadFailed, req.reader.interface.takeByte());
        const waited = elapsedMs(io, started);
        try std.testing.expect(waited >= 250 and waited < 1000);
        try std.testing.expect(timed.timedOut(&req));
        // Later reads fail at once.
        try std.testing.expectError(error.ReadFailed, req.reader.interface.takeByte());
    }
    try Io.Dir.deleteFile(tmp.dir, io, "t.sock");

    // Part of a head: the read limit, counted from its first byte.
    {
        var server, const accepted, const client = try testPair(io, &tmp);
        defer server.deinit(io);
        defer client.close(io);
        defer accepted.close(io);
        var req: TestRequest = .{ .stream = accepted };
        req.reader = accepted.reader(io, &req.buffer);
        timed.install(&req);
        timed.beginHead(&req);
        var writer_buffer: [16]u8 = undefined;
        var writer = client.writer(io, &writer_buffer);
        try writer.interface.writeAll("GE");
        try writer.interface.flush();
        const started = Io.Timestamp.now(io, .awake);
        try std.testing.expectEqual(@as(u8, 'G'), try req.reader.interface.takeByte());
        try std.testing.expectEqual(@as(u8, 'E'), try req.reader.interface.takeByte());
        try std.testing.expectError(error.ReadFailed, req.reader.interface.takeByte());
        const waited = elapsedMs(io, started);
        try std.testing.expect(waited >= 100 and waited < 290);
    }
    try Io.Dir.deleteFile(tmp.dir, io, "t.sock");

    // After the head each read waits at most the read limit; data in time is read.
    {
        var server, const accepted, const client = try testPair(io, &tmp);
        defer server.deinit(io);
        defer client.close(io);
        defer accepted.close(io);
        var req: TestRequest = .{ .stream = accepted };
        req.reader = accepted.reader(io, &req.buffer);
        timed.install(&req);
        timed.endHead(&req);
        var writer_buffer: [16]u8 = undefined;
        var writer = client.writer(io, &writer_buffer);
        try writer.interface.writeAll("x");
        try writer.interface.flush();
        try std.testing.expectEqual(@as(u8, 'x'), try req.reader.interface.takeByte());
        const started = Io.Timestamp.now(io, .awake);
        try std.testing.expectError(error.ReadFailed, req.reader.interface.takeByte());
        const waited = elapsedMs(io, started);
        try std.testing.expect(waited >= 100 and waited < 290);
    }
}
