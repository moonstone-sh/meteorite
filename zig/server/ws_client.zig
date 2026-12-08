//! Outgoing WebSocket connections (docs/websockets.md, "Client connections").
//!
//! `connect` reserves a hub id, starts a dial thread and returns at once. The
//! dial thread connects, runs the opening handshake and then either serves
//! the session itself until it closes (thread-per-connection, pool and
//! std_http servers) or hands it to the event loop (`Mode.event_loop`),
//! where it is parked between messages like a server session. From then on
//! a client session is an ordinary `ws_session.Session` in the client role:
//! same limits, heartbeats, close handshake, topics and per-connection state.
//!
//! A connect that fails (refused, timed out, handshake rejected) delivers a
//! `failed` call and then a close event with code 1006, like a browser's
//! error-then-close. `connect_timeout_ms` bounds TCP connect plus handshake:
//! a watchdog timer shuts the socket down when the handshake stalls, and when
//! the TCP connect itself hangs (Io.Threaded has no connect timeout) it
//! reports the failure itself and leaves the dial thread to close whatever
//! it eventually gets.
//!
//! Only `ws://` (no TLS). The Lua dispatch lives in meteorite.zig.
const std = @import("std");
const Io = std.Io;
const ws = @import("websocket.zig");
const ws_session = @import("ws_session.zig");
const scheduler_mod = @import("scheduler.zig");

const Session = ws_session.Session;
const allocator = std.heap.smp_allocator;

// ------------------------------------------------------------ URLs and headers

pub const Url = struct {
    host: []const u8,
    port: u16,
    /// Path and query, starting with '/'.
    target: []const u8,
    /// The Host header: the authority as written.
    authority: []const u8,
};

pub const UrlError = error{ BadUrl, TlsUnsupported };

/// Parses `ws://host[:port][/path][?query]`; `host` may be `[ipv6]`.
pub fn parseUrl(text: []const u8) UrlError!Url {
    const rest = if (std.ascii.startsWithIgnoreCase(text, "ws://"))
        text[5..]
    else if (std.ascii.startsWithIgnoreCase(text, "wss://"))
        return error.TlsUnsupported
    else
        return error.BadUrl;
    for (text) |byte| if (byte <= ' ' or byte == 0x7f or byte == '#') return error.BadUrl;
    const authority_end = std.mem.indexOfAny(u8, rest, "/?") orelse rest.len;
    const authority = rest[0..authority_end];
    var target = rest[authority_end..];
    if (target.len == 0) target = "/";
    if (target[0] != '/') return error.BadUrl;
    if (authority.len == 0 or std.mem.indexOfScalar(u8, authority, '@') != null) return error.BadUrl;
    var host: []const u8 = authority;
    var port_text: ?[]const u8 = null;
    if (authority[0] == '[') {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return error.BadUrl;
        host = authority[1..close];
        const after = authority[close + 1 ..];
        if (after.len > 0) {
            if (after[0] != ':') return error.BadUrl;
            port_text = after[1..];
        }
    } else if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| {
        host = authority[0..colon];
        port_text = authority[colon + 1 ..];
    }
    if (host.len == 0) return error.BadUrl;
    const port: u16 = if (port_text) |p| (std.fmt.parseInt(u16, p, 10) catch return error.BadUrl) else 80;
    if (port == 0) return error.BadUrl;
    return .{ .host = host, .port = port, .target = target, .authority = authority };
}

pub const HeaderError = error{ BadHeader, ReservedHeader };

/// Appends `name: value\r\n` after checking it: a token name, no control
/// characters in the value, and none of the headers the handshake sets.
pub fn appendHeader(list: *std.ArrayList(u8), name: []const u8, value: []const u8) (HeaderError || error{OutOfMemory})!void {
    if (name.len == 0) return error.BadHeader;
    for (name) |byte| {
        const ok = std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", byte) != null;
        if (!ok) return error.BadHeader;
    }
    for (value) |byte| if ((byte < ' ' and byte != '\t') or byte == 0x7f) return error.BadHeader;
    const reserved = [_][]const u8{ "host", "upgrade", "connection", "content-length", "transfer-encoding" };
    for (reserved) |r| if (std.ascii.eqlIgnoreCase(name, r)) return error.ReservedHeader;
    if (std.ascii.startsWithIgnoreCase(name, "sec-websocket-")) return error.ReservedHeader;
    try list.appendSlice(allocator, name);
    try list.appendSlice(allocator, ": ");
    try list.appendSlice(allocator, value);
    try list.appendSlice(allocator, "\r\n");
}

// ------------------------------------------------------------ clients

pub const Pair = struct { key: []const u8, value: []const u8 };

/// What the server side supplies: how events reach the app, and where the
/// open session lives.
pub const Dispatch = struct {
    /// open, message and close events of the session.
    event: *const fn (client: *Client, event: ws_session.Event) anyerror!void,
    /// A connect that failed, before its close event (code 1006).
    failed: *const fn (client: *Client, message: []const u8) void,
};

pub const Mode = union(enum) {
    /// The dial thread serves the session until it closes.
    thread,
    event_loop: struct {
        /// Takes over the open session (its socket is `client.stream.?`).
        adopt: *const fn (client: *Client) void,
        /// The session's `ws_session.Scheduler.schedule` (published messages).
        schedule: *const fn (ptr: *anyopaque) void,
    },
};

pub const Options = struct {
    /// The app's client declaration this connection belongs to.
    kind: u32,
    spec: ws_session.Spec,
    connect_timeout_ms: u32 = 10_000,
    /// Connections open or dialing for this declaration, bounded by `spec.max_connections`.
    slot: *std.atomic.Value(u32),
    headers: []const Pair = &.{},
    /// Seeds the per-connection state (`ws:get`).
    state: []const Pair = &.{},
    dispatch: Dispatch,
    mode: Mode = .thread,
    /// For the connect timeout.
    scheduler: *scheduler_mod.Scheduler,
};

const Phase = enum { connecting, open, failed };

pub const Client = struct {
    io: Io,
    id: u64,
    kind: u32,
    spec: ws_session.Spec,
    connect_timeout_ms: u32,
    slot: *std.atomic.Value(u32),
    dispatch: Dispatch,
    mode: Mode,
    scheduler: *scheduler_mod.Scheduler,
    url_text: []u8,
    url: Url,
    headers: []u8,

    mutex: Io.Mutex = .init,
    phase: Phase = .connecting,
    timed_out: bool = false,
    stream: ?Io.net.Stream = null,
    watchdog: u64 = 0,
    /// Lifetime, the dial thread, the watchdog, lookups and flush jobs.
    refs: std.atomic.Value(u32) = .init(2),
    begun: bool = false,
    finished: std.atomic.Value(bool) = .init(false),

    head_buffer: [8192]u8 = undefined,
    stream_reader: Io.net.Stream.Reader = undefined,
    write_buffer: [8192]u8 = undefined,
    stream_writer: Io.net.Stream.Writer = undefined,
    read_buffer: []u8 = &.{},
    /// Also the placeholder that a failed connect's events point at (shut).
    session: Session,

    pub fn retain(self: *Client) void {
        _ = self.refs.fetchAdd(1, .acq_rel);
    }

    pub fn release(self: *Client) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (!self.begun) self.session.deinitState();
        if (self.stream) |s| s.close(self.io);
        if (self.read_buffer.len > 0) allocator.free(self.read_buffer);
        allocator.free(self.url_text);
        allocator.free(self.headers);
        allocator.destroy(self);
    }

    /// The session's `ws_session.Handler`.
    fn sessionCall(ptr: *anyopaque, session: *Session, event: ws_session.Event) anyerror!void {
        _ = session;
        const self: *Client = @ptrCast(@alignCast(ptr));
        return self.dispatch.event(self, event);
    }

    pub fn handler(self: *Client) ws_session.Handler {
        return .{ .ptr = self, .call = sessionCall };
    }

    /// Leaves the registry and frees the declaration's slot (once).
    pub fn finish(self: *Client) void {
        if (self.finished.swap(true, .acq_rel)) return;
        Registry.remove(self.io, self.id);
        _ = self.slot.fetchSub(1, .acq_rel);
        self.release();
    }

    /// Reports a failed connect (unless the watchdog already did) and ends
    /// the client.
    fn fail(self: *Client, message: []const u8) void {
        var stream: ?Io.net.Stream = null;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.phase != .connecting) return;
            self.phase = .failed;
            stream = self.stream;
            self.stream = null;
        }
        if (stream) |s| s.close(self.io);
        self.cancelWatchdog();
        self.deliverFailure(message);
    }

    fn deliverFailure(self: *Client, message: []const u8) void {
        self.dispatch.failed(self, message);
        self.dispatch.event(self, .{ .kind = .close, .close_code = 1006 }) catch {};
        self.finish();
    }

    fn cancelWatchdog(self: *Client) void {
        const id = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const id = self.watchdog;
            self.watchdog = 0;
            break :blk id;
        };
        if (id != 0 and self.scheduler.cancelPending(id)) self.release();
    }

    fn onTimeout(ptr: *anyopaque) void {
        const self: *Client = @ptrCast(@alignCast(ptr));
        defer self.release();
        var report = false;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.watchdog = 0;
            if (self.phase != .connecting) return;
            self.timed_out = true;
            if (self.stream) |s| {
                // The handshake is stuck: its read fails and the dial thread reports.
                s.shutdown(self.io, .both) catch {};
            } else {
                // Still in the TCP connect, which cannot be interrupted.
                self.phase = .failed;
                report = true;
            }
        }
        if (report) self.deliverFailure("connect timed out");
    }
};

const Registry = struct {
    var mutex: Io.Mutex = .init;
    var clients: std.AutoHashMapUnmanaged(u64, *Client) = .empty;
    var closing: bool = false;

    fn add(io: Io, client: *Client) !void {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        if (closing) return error.ShuttingDown;
        try clients.put(allocator, client.id, client);
    }

    fn remove(io: Io, id: u64) void {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        _ = clients.remove(id);
    }

    fn count(io: Io) usize {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        return clients.count();
    }
};

pub const ConnectError = UrlError || HeaderError || error{ TooManyConnections, ShuttingDown, OutOfMemory, SystemResources, Unexpected, StateTooLarge };

/// Starts an outgoing connection; returns its id at once (the hub id the
/// session will have, `ws.id` in its events). Events arrive through
/// `options.dispatch` on the dial thread or the event loop.
pub fn connect(io: Io, url_text: []const u8, options: Options) ConnectError!u64 {
    _ = try parseUrl(url_text);
    var headers: std.ArrayList(u8) = .empty;
    errdefer headers.deinit(allocator);
    for (options.headers) |h| try appendHeader(&headers, h.key, h.value);

    if (!acquireSlot(options.slot, options.spec.max_connections)) return error.TooManyConnections;
    var slot_held = true;
    errdefer if (slot_held) {
        _ = options.slot.fetchSub(1, .acq_rel);
    };

    const client = try allocator.create(Client);
    errdefer allocator.destroy(client);
    const owned_url = try allocator.dupe(u8, url_text);
    errdefer allocator.free(owned_url);
    const owned_headers = try headers.toOwnedSlice(allocator);
    errdefer allocator.free(owned_headers);
    client.* = .{
        .io = io,
        .id = ws_session.hub().reserveId(),
        .kind = options.kind,
        .spec = options.spec,
        .connect_timeout_ms = options.connect_timeout_ms,
        .slot = options.slot,
        .dispatch = options.dispatch,
        .mode = options.mode,
        .scheduler = options.scheduler,
        .url_text = owned_url,
        .url = parseUrl(owned_url) catch unreachable,
        .headers = owned_headers,
        .session = Session.init(io, undefined, undefined, options.spec),
    };
    client.session.role = .client;
    client.session.id = client.id;
    // Until it is open, sends fail with ConnectionClosed.
    client.session.shut.store(true, .release);
    errdefer client.session.deinitState();
    for (options.state) |pair| try client.session.stateSet(pair.key, pair.value);

    try Registry.add(io, client);
    errdefer Registry.remove(io, client.id);

    if (options.connect_timeout_ms > 0) {
        client.retain();
        client.watchdog = options.scheduler.addNative(options.connect_timeout_ms, .{ .ptr = client, .run = Client.onTimeout }) catch blk: {
            client.release();
            break :blk 0;
        };
    }
    const thread = std.Thread.spawn(.{}, dialThread, .{client}) catch {
        if (client.watchdog != 0 and options.scheduler.cancelPending(client.watchdog)) client.release();
        return error.SystemResources;
    };
    thread.detach();
    slot_held = false;
    return client.id;
}

fn acquireSlot(slot: *std.atomic.Value(u32), max: u32) bool {
    var current = slot.load(.acquire);
    while (current < max) {
        current = slot.cmpxchgWeak(current, current + 1, .acq_rel, .acquire) orelse return true;
    }
    return false;
}

fn connectStream(c: *Client) !Io.net.Stream {
    if (Io.net.IpAddress.parse(c.url.host, c.url.port)) |address| {
        return address.connect(c.io, .{ .mode = .stream });
    } else |_| {}
    const host = try Io.net.HostName.init(c.url.host);
    return host.connect(c.io, c.url.port, .{ .mode = .stream });
}

/// Sends the upgrade request and reads the response head; returns the bytes
/// the server sent after it (the start of the first frames).
fn handshake(c: *Client, stream: Io.net.Stream) ![]const u8 {
    var key_bytes: [16]u8 = undefined;
    c.io.random(&key_bytes);
    var key: [24]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&key, &key_bytes);
    c.stream_writer = stream.writer(c.io, &c.write_buffer);
    var request_buffer: [8192]u8 = undefined;
    const request = ws.writeUpgradeRequest(&request_buffer, c.url.authority, c.url.target, &key, c.headers) catch return error.HeadersTooLarge;
    try c.stream_writer.interface.writeAll(request);
    try c.stream_writer.interface.flush();
    c.stream_reader = stream.reader(c.io, &c.head_buffer);
    const r = &c.stream_reader.interface;
    while (true) {
        if (ws.findHeadEnd(r.buffered())) |end| {
            var status: u16 = 0;
            ws.validateUpgradeResponse(r.buffered()[0..end], &key, &status) catch |err| {
                if (err == error.UpgradeRefused) return switch (status) {
                    400...499 => error.HandshakeRefused4xx,
                    500...599 => error.HandshakeRefused5xx,
                    else => error.HandshakeRefused,
                };
                return err;
            };
            return r.buffered()[end..];
        }
        if (r.bufferedLen() == c.head_buffer.len) return error.ResponseHeadTooLarge;
        try r.fillMore();
    }
}

fn describe(c: *Client, err: anyerror) []const u8 {
    if (c.timed_out) return "connect timed out";
    return switch (err) {
        error.ConnectionRefused => "connection refused",
        error.UnknownHostName, error.NameServerFailure, error.ResolvConfParseFailed, error.InvalidDnsARecord, error.InvalidDnsAAAARecord, error.InvalidDnsCnameRecord => "cannot resolve host",
        error.NetworkUnreachable, error.HostUnreachable => "host unreachable",
        error.EndOfStream, error.ReadFailed, error.ConnectionResetByPeer => "connection closed during the handshake",
        error.HandshakeRefused4xx => "handshake refused (4xx)",
        error.HandshakeRefused5xx => "handshake refused (5xx)",
        error.HandshakeRefused => "handshake refused",
        error.BadAcceptKey => "bad sec-websocket-accept",
        error.MissingUpgrade, error.MissingConnectionUpgrade, error.BadResponse => "not a websocket handshake response",
        error.UnexpectedExtension => "server chose an extension or subprotocol",
        else => @errorName(err),
    };
}

fn dialThread(c: *Client) void {
    defer c.release(); // the dial thread's reference
    const stream = connectStream(c) catch |err| return c.fail(describe(c, err));
    {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        if (c.phase != .connecting) {
            // The watchdog reported a timeout while connect() hung.
            stream.close(c.io);
            return;
        }
        c.stream = stream;
    }
    const leftover = handshake(c, stream) catch |err| return c.fail(describe(c, err));
    {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        if (c.phase != .connecting or c.timed_out) {
            c.mutex.unlock(c.io);
            defer c.mutex.lockUncancelable(c.io);
            return c.fail("connect timed out");
        }
        c.phase = .open;
    }
    c.cancelWatchdog();

    // The placeholder session becomes the real one; seeded state is kept.
    const state = c.session.state;
    const state_bytes = c.session.state_bytes;
    c.session = Session.init(c.io, stream, &c.stream_writer.interface, c.spec);
    c.session.role = .client;
    c.session.id = c.id;
    c.session.state = state;
    c.session.state_bytes = state_bytes;
    c.begun = true;
    switch (c.mode) {
        .thread => {
            c.session.run(leftover, c.handler()) catch |err| {
                // run fails before the open event only (out of memory).
                c.dispatch.failed(c, @errorName(err));
                c.dispatch.event(c, .{ .kind = .close, .close_code = 1006 }) catch {};
                c.session.deinitState();
            };
            c.finish();
        },
        .event_loop => |loop| {
            c.read_buffer = allocator.alloc(u8, 4 * 1024) catch {
                c.dispatch.failed(c, "OutOfMemory");
                c.dispatch.event(c, .{ .kind = .close, .close_code = 1006 }) catch {};
                c.session.deinitState();
                return c.finish();
            };
            c.session.scheduler = .{ .ptr = c, .schedule = loop.schedule };
            c.session.begin(leftover, c.handler(), c.read_buffer) catch |err| {
                c.dispatch.failed(c, @errorName(err));
                c.dispatch.event(c, .{ .kind = .close, .close_code = 1006 }) catch {};
                c.session.deinitState();
                return c.finish();
            };
            c.retain(); // the event loop's reference, released by `endParked`
            loop.adopt(c);
        },
    }
}

/// Event loop: the parked session ended (`Session.step` returned `.closed`).
pub fn endParked(c: *Client) void {
    c.session.end();
    c.finish();
    c.release();
}

/// Starts closing every client connection (1001) and waits up to
/// `timeout_ms` for them to end. New connects fail from now on.
pub fn closeAll(io: Io, timeout_ms: u32) void {
    {
        Registry.mutex.lockUncancelable(io);
        defer Registry.mutex.unlock(io);
        Registry.closing = true;
        var it = Registry.clients.valueIterator();
        while (it.next()) |entry| {
            const c = entry.*;
            c.mutex.lockUncancelable(io);
            defer c.mutex.unlock(io);
            switch (c.phase) {
                .open => c.session.close(ws.CloseCode.going_away, "shutting down"),
                .connecting => if (c.stream) |s| s.shutdown(io, .both) catch {},
                .failed => {},
            }
        }
    }
    var waited: u32 = 0;
    while (waited < timeout_ms and Registry.count(io) > 0) : (waited += 10) {
        io.sleep(.fromMilliseconds(10), .awake) catch return;
    }
}

/// Connections dialing or open.
pub fn openCount(io: Io) usize {
    return Registry.count(io);
}

// ------------------------------------------------------------ tests

const testing = std.testing;

test "ws urls" {
    const u = try parseUrl("ws://example.com:8080/a/b?c=1");
    try testing.expectEqualStrings("example.com", u.host);
    try testing.expectEqual(@as(u16, 8080), u.port);
    try testing.expectEqualStrings("/a/b?c=1", u.target);
    try testing.expectEqualStrings("example.com:8080", u.authority);
    const d = try parseUrl("WS://h");
    try testing.expectEqual(@as(u16, 80), d.port);
    try testing.expectEqualStrings("/", d.target);
    const v6 = try parseUrl("ws://[::1]:9/x");
    try testing.expectEqualStrings("::1", v6.host);
    try testing.expectEqual(@as(u16, 9), v6.port);
    try testing.expectError(error.TlsUnsupported, parseUrl("wss://h/"));
    try testing.expectError(error.BadUrl, parseUrl("http://h/"));
    try testing.expectError(error.BadUrl, parseUrl("ws://h:0/"));
    try testing.expectError(error.BadUrl, parseUrl("ws://h:99999/"));
    try testing.expectError(error.BadUrl, parseUrl("ws://user@h/"));
    try testing.expectError(error.BadUrl, parseUrl("ws:///x"));
    try testing.expectError(error.BadUrl, parseUrl("ws://h/a b"));
    try testing.expectError(error.BadUrl, parseUrl("ws://h/#frag"));
    try testing.expectError(error.BadUrl, parseUrl("ws://[::1/"));
}

test "extra handshake headers are checked" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(allocator);
    try appendHeader(&list, "x-token", "abc def");
    try testing.expectEqualStrings("x-token: abc def\r\n", list.items);
    try testing.expectError(error.BadHeader, appendHeader(&list, "bad name", "x"));
    try testing.expectError(error.BadHeader, appendHeader(&list, "x-a", "line\r\nx-b: y"));
    try testing.expectError(error.ReservedHeader, appendHeader(&list, "Host", "x"));
    try testing.expectError(error.ReservedHeader, appendHeader(&list, "Sec-WebSocket-Key", "x"));
}

// A real connection: a minimal server (this file's test) accepts the
// handshake and echoes; the client runs on its dial thread.
const TestServer = struct {
    fn serve(io: Io, server: *Io.net.Server, mode: u8) void {
        var stream = server.accept(io) catch return;
        defer stream.close(io);
        var rbuf: [4096]u8 = undefined;
        var wbuf: [4096]u8 = undefined;
        var r = stream.reader(io, &rbuf);
        var w = stream.writer(io, &wbuf);
        while (ws.findHeadEnd(r.interface.buffered()) == null) r.interface.fillMore() catch return;
        const head = r.interface.buffered();
        if (mode == 1) {
            w.interface.writeAll("HTTP/1.1 403 Forbidden\r\ncontent-length: 0\r\n\r\n") catch return;
            w.interface.flush() catch {};
            return;
        }
        const key_at = std.ascii.indexOfIgnoreCase(head, "sec-websocket-key: ").? + 19;
        const key = head[key_at..][0..24];
        const end = ws.findHeadEnd(head).?;
        r.interface.toss(end);
        var response: [256]u8 = undefined;
        w.interface.writeAll(ws.writeUpgradeResponse(&response, key) catch return) catch return;
        w.interface.flush() catch return;
        // Echo frames back unmasked until a close.
        var session = Session.init(io, stream, &w.interface, .{ .ping_interval_ms = 0 });
        const Echo = struct {
            fn call(_: *anyopaque, s: *Session, event: ws_session.Event) anyerror!void {
                if (event.kind == .message) try s.send(event.message_kind, event.data);
            }
        };
        var dummy: u8 = 0;
        session.run(r.interface.buffered(), .{ .ptr = &dummy, .call = Echo.call }) catch {};
    }
};

const Events = struct {
    var mutex: Io.Mutex = .init;
    var log: [512]u8 = undefined;
    var len: usize = 0;
    var done = std.atomic.Value(bool).init(false);

    fn add(io: Io, text: []const u8) void {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        @memcpy(log[len..][0..text.len], text);
        len += text.len;
    }

    fn event(client: *Client, e: ws_session.Event) anyerror!void {
        switch (e.kind) {
            .open => {
                add(client.io, "open;");
                try client.session.send(.text, "hi");
                try client.session.send(.binary, &.{ 0, 1, 2 });
            },
            .message => {
                add(client.io, if (e.message_kind == .text) "text:" else "binary:");
                add(client.io, if (e.message_kind == .text) e.data else "3");
                add(client.io, ";");
                if (e.message_kind == .binary) client.session.close(1000, "done");
            },
            .close => {
                var buf: [32]u8 = undefined;
                add(client.io, std.fmt.bufPrint(&buf, "close:{d};", .{e.close_code orelse 0}) catch "close;");
                done.store(true, .release);
            },
        }
    }

    fn failed(client: *Client, message: []const u8) void {
        add(client.io, "error:");
        add(client.io, message);
        add(client.io, ";");
    }

    fn wait(io: Io) void {
        var i: usize = 0;
        while (!done.load(.acquire) and i < 300) : (i += 1) io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
};

fn testFire(_: *const scheduler_mod.Timer) void {}
fn testSubmit(_: Io, job: scheduler_mod.Job) void {
    job.run(job.ptr);
}

test "client: handshake, text and binary echo, close handshake" {
    const io = testing.io;
    Events.len = 0;
    Events.done.store(false, .release);
    var sched = scheduler_mod.Scheduler.init(io, testSubmit, testFire);
    defer sched.stop(1000);
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const thread = try std.Thread.spawn(.{}, TestServer.serve, .{ io, &server, 0 });
    var slot = std.atomic.Value(u32).init(0);
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "ws://127.0.0.1:{d}/echo", .{server.socket.address.getPort()});
    const id = try connect(io, url, .{
        .kind = 0,
        .spec = .{ .ping_interval_ms = 0, .max_connections = 1 },
        .slot = &slot,
        .dispatch = .{ .event = Events.event, .failed = Events.failed },
        .scheduler = &sched,
        .state = &.{.{ .key = "peer", .value = "a" }},
    });
    try testing.expect(id != 0);
    // The declaration allows one connection.
    try testing.expectError(error.TooManyConnections, connect(io, url, .{ .kind = 0, .spec = .{ .max_connections = 1 }, .slot = &slot, .dispatch = .{ .event = Events.event, .failed = Events.failed }, .scheduler = &sched }));
    Events.wait(io);
    thread.join();
    try testing.expectEqualStrings("open;text:hi;binary:3;close:1000;", Events.log[0..Events.len]);
    var i: usize = 0;
    while (slot.load(.acquire) != 0 and i < 100) : (i += 1) try io.sleep(.fromMilliseconds(10), .awake);
    try testing.expectEqual(@as(u32, 0), slot.load(.acquire));
}

test "client: refused handshake and refused connection report error then close" {
    const io = testing.io;
    var sched = scheduler_mod.Scheduler.init(io, testSubmit, testFire);
    defer sched.stop(1000);
    var slot = std.atomic.Value(u32).init(0);
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(io, .{ .reuse_address = true });
    const port = server.socket.address.getPort();
    const thread = try std.Thread.spawn(.{}, TestServer.serve, .{ io, &server, 1 });
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "ws://127.0.0.1:{d}/", .{port});
    Events.len = 0;
    Events.done.store(false, .release);
    _ = try connect(io, url, .{ .kind = 0, .spec = .{}, .slot = &slot, .dispatch = .{ .event = Events.event, .failed = Events.failed }, .scheduler = &sched });
    Events.wait(io);
    thread.join();
    server.deinit(io);
    try testing.expectEqualStrings("error:handshake refused (4xx);close:1006;", Events.log[0..Events.len]);

    // Nothing listens there any more.
    Events.len = 0;
    Events.done.store(false, .release);
    _ = try connect(io, url, .{ .kind = 0, .spec = .{}, .slot = &slot, .dispatch = .{ .event = Events.event, .failed = Events.failed }, .scheduler = &sched });
    Events.wait(io);
    try testing.expectEqualStrings("error:connection refused;close:1006;", Events.log[0..Events.len]);
    try testing.expectError(error.TlsUnsupported, connect(io, "wss://x/", .{ .kind = 0, .spec = .{}, .slot = &slot, .dispatch = .{ .event = Events.event, .failed = Events.failed }, .scheduler = &sched }));
}
