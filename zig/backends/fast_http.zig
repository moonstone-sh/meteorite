const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");
const proto = @import("meteorite_protocol");
const http_date = @import("../server/http_date.zig");
const peer_addr = @import("peer_addr.zig");
const unix_listen = @import("unix_listen.zig");
/// Windows: the local listener is a named pipe relayed to a loopback socket
/// (zig/backends/windows_pipe.zig, docs/unix-socket.md "Windows").
const windows_pipe = @import("windows_pipe.zig");
const event_poller = @import("../server/event_poller.zig");
const read_timeout = @import("read_timeout.zig");

/// `ipc_unixsocket_http` is fast_http listening only on the Unix socket given
/// by -Dunix-socket-path / -Dunix-socket-mode (docs/ipc-unix-socket.md).
pub const unix_alias = std.mem.eql(u8, build_options.backend, "ipc_unixsocket_http");
pub const name = if (unix_alias) "ipc_unixsocket_http" else "fast_http";
pub const connection_strategy = "fast_http_" ++ build_options.fast_http_strategy;
const strategy_is_event_loop = std.mem.eql(u8, build_options.fast_http_strategy, "event_loop");
/// `event_loop` (docs/event-loop.md) where the OS has epoll or kqueue; elsewhere it runs as `pool`.
pub const event_loop_connections = strategy_is_event_loop and event_poller.supported;
pub const pooled_connections = std.mem.eql(u8, build_options.fast_http_strategy, "pool") or (strategy_is_event_loop and !event_poller.supported);
pub const bounded = pooled_connections or event_loop_connections;
pub const threaded_connections = std.mem.eql(u8, build_options.fast_http_strategy, "threaded_probe");

comptime {
    if (!threaded_connections and !pooled_connections and !event_loop_connections)
        @compileError("unknown -Dfast-http-strategy=" ++ build_options.fast_http_strategy ++ " (threaded_probe, pool or event_loop)");
}
pub const configured_workers: u16 = build_options.fast_http_workers;
pub const queue_limit: usize = build_options.fast_http_queue;

/// Read and idle timeouts (zig/backends/read_timeout.zig): the build options
/// -Dfast-http-read-timeout-ms / -Dfast-http-idle-timeout-ms, replaced at
/// start-up by the app's `read_timeout_ms` / `idle_timeout_ms`.
pub var timeouts: read_timeout.Timeouts = .{
    .read_ms = build_options.fast_http_read_timeout_ms,
    .idle_ms = build_options.fast_http_idle_timeout_ms,
};
const timed = read_timeout.Timed(Request, &timeouts);
pub const timedOut = timed.timedOut;

pub const Method = proto.Method;
pub const Header = proto.Header;
pub const Counters = proto.Counters;

const AtomicCounters = proto.AtomicCounters;
var counters = AtomicCounters{};

pub fn snapshotCounters() Counters {
    var c = proto.snapshotCounters(&counters);
    c.budget_capacity = queue_limit;
    return c;
}

pub fn connectionStarted() void {
    proto.connectionStarted(&counters);
}
pub fn connectionEnded() void {
    proto.connectionEnded(&counters);
}
pub fn requestStarted() void {
    proto.requestStarted(&counters);
}
pub fn requestCompleted() void {
    proto.requestCompleted(&counters);
}
pub fn threadSpawned() void {
    proto.threadSpawned(&counters);
}
pub fn connectionError() void {
    proto.connectionError(&counters);
}
pub fn droppedConnection() void {
    proto.droppedConnection(&counters);
}
pub fn setQueueDepth(value: u64) void {
    proto.setQueueDepth(&counters, value);
}
pub fn resetAuditCounters() void {
    proto.resetAuditCounters(&counters);
}

pub const ListenConfig = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 8080,
    /// Listen on host:port. False needs `unix_path`.
    tcp: bool = true,
    /// Also (or only) listen on this Unix-domain socket (docs/unix-socket.md);
    /// on Windows, a named pipe path (`\\.\pipe\name`).
    unix_path: []const u8 = "",
    unix_mode: []const u8 = "0600",
    /// Replace a stale socket left at `unix_path` (never a live one or another file).
    unlink_stale: bool = true,
    io: Io,
};

/// One or two listeners: TCP and/or a Unix-domain socket, serving the same
/// routes. `inner` is the first of them. On Windows the local listener is the
/// named pipe's relay socket (`pipe`), which the pipe listener owns.
pub const Server = struct {
    io: Io,
    inner: Io.net.Server,
    inner_is_unix: bool = false,
    unix: ?Io.net.Server = null,
    unix_path: []const u8 = "",
    pipe: if (windows_pipe.supported) ?*windows_pipe.Listener else void = if (windows_pipe.supported) null else {},

    pub fn deinit(self: *Server) void {
        if (comptime windows_pipe.supported) {
            if (!self.inner_is_unix) self.inner.deinit(self.io);
            if (self.pipe) |local| local.close();
            return;
        }
        if (self.inner_is_unix) unix_listen.close(self.io, &self.inner, self.unix_path) else self.inner.deinit(self.io);
        if (self.unix) |*listener| unix_listen.close(self.io, listener, self.unix_path);
    }
};

pub const Request = struct {
    stream: Io.net.Stream,
    recv_buffer: [16384]u8 = undefined,
    send_buffer: [8192]u8 = undefined,
    reader: Io.net.Stream.Reader = undefined,
    writer: Io.net.Stream.Writer = undefined,
    closed: bool = false,
    close_after_response: bool = true,
    body_cache: ?[]const u8 = null,
    body_read: bool = false,
    /// Set by bodyStream.
    body_stream: Io.Reader.Limited = undefined,
    method_value: Method = .OTHER,
    target_value: []const u8 = "",
    path_value: []const u8 = "",
    query_value: []const u8 = "",
    keep_alive: bool = true,
    content_length: usize = 0,
    has_chunked_encoding: bool = false,
    headers: [32]Header = undefined,
    header_count: usize = 0,
    request_count: u64 = 0,
    date_seconds: i64 = 0,
    /// Status last written to the wire for this request; 0 until a respond*
    /// call sets it. Observability only — nothing in the response path reads it.
    status_code: u16 = 0,
    /// Peer address, rendered once at accept() time. Inline storage keeps a
    /// Request copyable (it is moved into the thread box / pool queue).
    remote_addr_storage: peer_addr.Storage = undefined,
    remote_addr_len: u8 = 0,
    /// Set for connections over the Unix socket (where the platform reports
    /// credentials); null over TCP.
    peer: ?proto.Peer = null,
    /// Accepted from the Unix socket: the peer credential policy applies.
    from_unix: bool = false,
    /// Windows: accepted from the pipe relay; the relay preamble (the
    /// client's identity) comes before the first request.
    relay_pending: bool = false,
    timeout: read_timeout.State = .{},

    pub fn close(self: *Request, io: Io) void {
        if (!self.closed) {
            self.closed = true;
            proto.inc(&counters.connection_close_count);
            self.stream.close(io);
        }
    }
};

pub fn listen(config: ListenConfig) !Server {
    if (comptime windows_pipe.supported) return listenWindows(config);
    const unix_options: unix_listen.Options = .{ .path = config.unix_path, .mode = config.unix_mode, .unlink_stale = config.unlink_stale };
    if (!config.tcp) {
        if (config.unix_path.len == 0) return error.NoListener;
        return .{ .io = config.io, .inner = try unix_listen.listen(config.io, unix_options), .inner_is_unix = true, .unix_path = config.unix_path };
    }
    const address = Io.net.IpAddress.parse(config.host, config.port) catch unreachable;
    var server: Server = .{
        .io = config.io,
        .inner = try address.listen(config.io, .{ .reuse_address = true }),
    };
    if (config.unix_path.len > 0) {
        server.unix = unix_listen.listen(config.io, unix_options) catch |err| {
            server.inner.deinit(config.io);
            return err;
        };
        server.unix_path = config.unix_path;
    }
    return server;
}

/// Windows: TCP and/or the named pipe (its relay socket is what the accept
/// loop polls).
fn listenWindows(config: ListenConfig) !Server {
    if (!config.tcp and config.unix_path.len == 0) return error.NoListener;
    const local: ?*windows_pipe.Listener = if (config.unix_path.len > 0)
        try windows_pipe.listen(config.io, .{ .path = config.unix_path, .mode = config.unix_mode })
    else
        null;
    errdefer if (local) |pipe| pipe.close();
    if (!config.tcp) return .{ .io = config.io, .inner = local.?.relay, .inner_is_unix = true, .unix_path = config.unix_path, .pipe = local };
    const address = Io.net.IpAddress.parse(config.host, config.port) catch unreachable;
    var server: Server = .{ .io = config.io, .inner = try address.listen(config.io, .{ .reuse_address = true }), .pipe = local };
    if (local) |pipe| {
        server.unix = pipe.relay;
        server.unix_path = config.unix_path;
    }
    return server;
}

/// The listening descriptors, for the accept loop to poll.
pub fn listenerFds(server: *const Server, out: *[2]Io.net.Socket.Handle) []const Io.net.Socket.Handle {
    out[0] = server.inner.socket.handle;
    if (server.unix) |listener| {
        out[1] = listener.socket.handle;
        return out[0..2];
    }
    return out[0..1];
}

pub fn accept(server: *Server, req: *Request) !void {
    return acceptFrom(server, req, 0);
}

/// Accepts from listener `index` of `listenerFds`.
pub fn acceptFrom(server: *Server, req: *Request, index: usize) !void {
    const from_unix = if (index == 0) server.inner_is_unix else true;
    const listener = if (index == 0) &server.inner else &server.unix.?;
    req.* = Request{ .stream = try listener.accept(server.io) };
    proto.inc(&counters.total_connections);
    if (from_unix) {
        req.from_unix = true;
        if (comptime windows_pipe.supported) {
            // The worker reads who the pipe client is (`receiveRelayPreamble`).
            req.relay_pending = true;
        } else if (unix_listen.peerCredentials(req.stream)) |credentials| {
            req.peer = .{ .uid = credentials.uid, .gid = credentials.gid, .pid = credentials.pid };
        }
    } else {
        peer_addr.capture(req.stream, &req.remote_addr_storage, &req.remote_addr_len);
    }
    rebind(req, server.io);
}

/// Windows: reads the preamble the pipe relay writes before the client's
/// bytes (zig/backends/windows_pipe.zig): the process secret, then the
/// client's pid, user SID and whether it is the server's user. A connection
/// to the relay port without the secret did not come through the pipe: it is
/// closed unanswered.
fn receiveRelayPreamble(req: *Request) !void {
    req.relay_pending = false;
    const r = &req.reader.interface;
    var head: [windows_pipe.header_len]u8 = undefined;
    r.readSliceAll(&head) catch return error.HttpConnectionClosing;
    const decoded = windows_pipe.decodeHeader(&head, &windows_pipe.secret) orelse {
        proto.inc(&counters.unauthorized_peers);
        return error.HttpConnectionClosing;
    };
    var identity: proto.Peer = .{ .pid = decoded.pid, .same_user = decoded.same_user };
    if (decoded.sid_len > identity.sid_storage.len) return error.HttpConnectionClosing;
    r.readSliceAll(identity.sid_storage[0..decoded.sid_len]) catch return error.HttpConnectionClosing;
    identity.sid_len = decoded.sid_len;
    req.peer = identity;
}

/// The peer's credentials over the Unix socket; null over TCP.
pub fn peer(req: *Request) ?proto.Peer {
    return req.peer;
}

/// The peer credential policy (-Drequire-peer-credentials, -Dpeer-allow-uid,
/// -Dpeer-allow-gid) for connections over the Unix socket. TCP connections are
/// not subject to it.
pub fn peerAuthorized(req: *Request, allow_uid: []const u8, allow_gid: []const u8) bool {
    if (!req.from_unix) return true;
    return proto.peerAllowed(req.peer, allow_uid, allow_gid);
}

/// Answers a refused peer with 403 and closes the connection.
pub fn unauthorizedPeer(req: *Request) void {
    proto.inc(&counters.unauthorized_peers);
    respondParseError(req, 403, "unauthorized peer");
}

/// Connected peer's address, or null when it could not be determined.
pub fn remoteAddr(req: *Request) ?[]const u8 {
    if (req.remote_addr_len == 0) return null;
    return req.remote_addr_storage[0..req.remote_addr_len];
}

/// What a connection parked by the event loop keeps between requests: no
/// buffers (it is parked only when nothing is buffered).
pub const Parked = struct {
    stream: Io.net.Stream,
    remote_addr_storage: peer_addr.Storage = undefined,
    remote_addr_len: u8 = 0,
    peer: ?proto.Peer = null,
    from_unix: bool = false,
    request_count: u64 = 0,
};

pub fn park(req: *const Request) Parked {
    return .{ .stream = req.stream, .remote_addr_storage = req.remote_addr_storage, .remote_addr_len = req.remote_addr_len, .peer = req.peer, .from_unix = req.from_unix, .request_count = req.request_count };
}

/// Sets `req` up to serve a parked connection.
pub fn unpark(req: *Request, parked: *const Parked, io: Io) void {
    req.* = Request{ .stream = parked.stream, .remote_addr_storage = parked.remote_addr_storage, .remote_addr_len = parked.remote_addr_len, .peer = parked.peer, .from_unix = parked.from_unix, .request_count = parked.request_count };
    rebind(req, io);
    // The event loop unparks a connection when it became readable.
    timed.readable(req);
}

/// Bytes received and not handled yet (pipelined requests).
pub fn hasBuffered(req: *Request) bool {
    return req.reader.interface.bufferedLen() > 0;
}

pub fn rebind(req: *Request, io: Io) void {
    req.reader = req.stream.reader(io, &req.recv_buffer);
    timed.install(req);
    req.writer = req.stream.writer(io, &req.send_buffer);
}

pub fn receiveHead(req: *Request) !void {
    req.body_cache = null;
    req.body_read = false;
    req.header_count = 0;
    req.content_length = 0;
    req.has_chunked_encoding = false;
    req.keep_alive = true;

    if (comptime windows_pipe.supported) {
        if (req.relay_pending) try receiveRelayPreamble(req);
    }
    timed.beginHead(req);
    defer timed.endHead(req);
    // The whole head is buffered before it is parsed, and consumed after:
    // the request line and headers are slices of the receive buffer, and a
    // read made once everything buffered was consumed refills that buffer
    // from its start (a head that arrives in pieces would overwrite them).
    const r = &req.reader.interface;
    const head_len = while (true) {
        const buffered = r.buffered();
        if (buffered.len > 0 and buffered[0] == '\n') return error.HttpConnectionClosing;
        if (buffered.len > 1 and buffered[0] == '\r' and buffered[1] == '\n') return error.HttpConnectionClosing;
        if (headEnd(buffered)) |end| break end;
        if (buffered.len >= r.buffer.len) return error.HeaderTooLarge;
        r.fillMore() catch |err| switch (err) {
            error.EndOfStream => return if (buffered.len == 0) error.HttpConnectionClosing else error.BadRequest,
            error.ReadFailed => return error.ReadFailed,
        };
    };
    const head = r.buffered()[0..head_len];
    r.toss(head_len);
    proto.add(&counters.bytes_read, head_len);

    var lines = std.mem.splitScalar(u8, head, '\n');
    const clean_line = proto.trimCr(lines.next().?);

    var parts = std.mem.splitScalar(u8, clean_line, ' ');
    const method_text = parts.next() orelse return error.BadRequest;
    const target_text = parts.next() orelse return error.BadRequest;
    const version_text = parts.next() orelse return error.BadRequest;
    if (parts.next() != null) return error.BadRequest;
    if (!proto.isToken(method_text)) return error.BadRequest;
    if (!std.mem.eql(u8, version_text, "HTTP/1.1") and !std.mem.eql(u8, version_text, "HTTP/1.0")) return error.BadRequest;

    req.method_value = proto.parseMethod(method_text);
    req.target_value = target_text;
    if (std.mem.indexOfScalar(u8, target_text, '?')) |idx| {
        req.path_value = target_text[0..idx];
        req.query_value = target_text[idx + 1 ..];
    } else {
        req.path_value = target_text;
        req.query_value = "";
    }
    req.keep_alive = !std.mem.eql(u8, version_text, "HTTP/1.0");

    while (lines.next()) |line| {
        const clean = proto.trimCr(line);
        if (clean.len == 0) break;
        if (clean[0] == ' ' or clean[0] == '\t') return error.BadRequest;
        const colon = std.mem.indexOfScalar(u8, clean, ':') orelse return error.BadRequest;
        const header_name = std.mem.trim(u8, clean[0..colon], " \t");
        const value = std.mem.trim(u8, clean[colon + 1 ..], " \t");
        if (!proto.isToken(header_name)) return error.BadRequest;

        // Reject header values containing CR (header injection prevention)
        if (std.mem.indexOfScalar(u8, value, '\r') != null) return error.BadRequest;

        if (req.header_count < req.headers.len) {
            req.headers[req.header_count] = .{ .name = header_name, .value = value };
            req.header_count += 1;
        }
        if (std.ascii.eqlIgnoreCase(header_name, "content-length")) {
            req.content_length = std.fmt.parseInt(usize, value, 10) catch return error.BadRequest;
        } else if (std.ascii.eqlIgnoreCase(header_name, "connection")) {
            if (std.ascii.eqlIgnoreCase(value, "close")) req.keep_alive = false;
            if (std.ascii.eqlIgnoreCase(value, "keep-alive")) req.keep_alive = true;
        } else if (std.ascii.eqlIgnoreCase(header_name, "transfer-encoding")) {
            if (std.ascii.eqlIgnoreCase(value, "chunked")) {
                req.has_chunked_encoding = true;
                req.keep_alive = false; // chunked not supported; close after response
            }
        }
    }

    req.request_count += 1;
    if (req.request_count > 1) proto.inc(&counters.keepalive_reuse_count);
    req.close_after_response = !req.keep_alive;
}

/// Length of the request head in `bytes` up to and including the empty line
/// that ends it ("\n\n" or "\n\r\n"), or null when it has not all arrived.
fn headEnd(bytes: []const u8) ?usize {
    var from: usize = 0;
    while (std.mem.indexOfScalarPos(u8, bytes, from, '\n')) |nl| {
        if (nl + 1 < bytes.len and bytes[nl + 1] == '\n') return nl + 2;
        if (nl + 2 < bytes.len and bytes[nl + 1] == '\r' and bytes[nl + 2] == '\n') return nl + 3;
        from = nl + 1;
    }
    return null;
}

test "headEnd finds the empty line that ends a head" {
    try std.testing.expectEqual(@as(?usize, 18), headEnd("GET / HTTP/1.1\r\n\r\nbody"));
    try std.testing.expectEqual(@as(?usize, 16), headEnd("GET / HTTP/1.1\n\nbody"));
    try std.testing.expectEqual(@as(?usize, null), headEnd("GET / HTTP/1.1\r\nHost: x\r\n"));
    try std.testing.expectEqual(@as(?usize, null), headEnd("GET / HTTP/1.1\r\n\r"));
}

pub fn respondParseError(req: *Request, status: u16, body: []const u8) void {
    req.status_code = status;
    const reason = proto.reasonPhrase(status);
    var response_buffer: [512]u8 = undefined;
    const bytes = std.fmt.bufPrint(&response_buffer, "HTTP/1.1 {d} {s}\r\ncontent-type: text/plain; charset=utf-8\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}", .{ status, reason, body.len, body }) catch return;
    req.writer.interface.writeAll(bytes) catch return;
    req.writer.interface.flush() catch return;
    proto.inc(&counters.requests_served);
    proto.add(&counters.bytes_written, bytes.len);
    req.keep_alive = false;
    req.close_after_response = true;
}

pub fn method(req: *Request) Method {
    return req.method_value;
}

pub fn path(req: *Request) []const u8 {
    return req.path_value;
}

pub fn target(req: *Request) []const u8 {
    return req.target_value;
}

pub fn query(req: *Request) []const u8 {
    return req.query_value;
}

pub fn header(req: *Request, header_name: []const u8) ?[]const u8 {
    for (req.headers[0..req.header_count]) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, header_name)) return h.value;
    }
    return null;
}

/// Calls `cb(ctx, name, value)` for every request header, in the order the
/// client sent them (repeats included). Used by the dev-event emitter,
/// which needs the whole set rather than a lookup by name.
pub fn forEachHeader(req: *Request, ctx: anytype, comptime cb: fn (@TypeOf(ctx), []const u8, []const u8) void) void {
    for (req.headers[0..req.header_count]) |h| cb(ctx, h.name, h.value);
}

pub fn readBody(req: *Request, allocator: std.mem.Allocator, max_bytes: usize) ![]const u8 {
    if (req.body_cache) |body| return body;
    if (req.has_chunked_encoding) {
        // Chunked transfer encoding is not supported.
        // Mark as read and return empty so the connection can close cleanly.
        req.body_read = true;
        req.body_cache = &.{};
        return req.body_cache.?;
    }
    if (max_bytes == 0) {
        if (req.content_length > 0) return error.PayloadTooLarge;
        req.body_read = true;
        req.body_cache = &.{};
        return req.body_cache.?;
    }
    if (req.content_length > max_bytes) return error.PayloadTooLarge;
    const body = try allocator.alloc(u8, req.content_length);
    try req.reader.interface.readSliceAll(body);
    proto.add(&counters.bytes_read, body.len);
    req.body_cache = body;
    req.body_read = true;
    return body;
}

/// Declared body length; null for chunked bodies (not supported).
pub fn bodyLength(req: *Request) ?u64 {
    if (req.has_chunked_encoding) return null;
    return req.content_length;
}

/// The request body as a stream that ends with the body (multipart uploads,
/// docs/multipart.md). Answers `Expect: 100-continue` first. Call once, then
/// `bodyStreamDone` with whether the stream was read to its end.
pub fn bodyStream(req: *Request, buffer: []u8) !*Io.Reader {
    if (header(req, "expect")) |expect| {
        if (!std.ascii.eqlIgnoreCase(expect, "100-continue")) return error.ExpectationFailed;
        try req.writer.interface.writeAll("HTTP/1.1 100 Continue\r\n\r\n");
        try req.writer.interface.flush();
    }
    req.body_read = true; // the stream owns the body now; no drain afterwards
    req.body_stream = req.reader.interface.limited(.limited64(req.content_length), buffer);
    return &req.body_stream.interface;
}

/// The body will not be read (e.g. a guard answered before an upload sent
/// with `Expect: 100-continue`, whose client holds the body back): close
/// instead of draining it.
pub fn abandonBody(req: *Request) void {
    req.body_read = true;
    req.keep_alive = false;
    req.close_after_response = true;
}

/// A body stream that stopped early leaves bytes on the socket: close.
pub fn bodyStreamDone(req: *Request, complete: bool) void {
    if (complete) {
        proto.add(&counters.bytes_read, req.content_length);
    } else {
        req.keep_alive = false;
        req.close_after_response = true;
    }
}

/// Drain any unread body so the connection can be reused for the next request.
/// Must be called after serveRequest if keep-alive is desired.
pub fn drainBody(req: *Request) void {
    if (req.body_read or req.content_length == 0 or req.has_chunked_encoding) return;
    // Drain content_length bytes from the reader
    var remaining = req.content_length;
    var buf: [4096]u8 = undefined;
    while (remaining > 0) {
        const to_read = @min(remaining, buf.len);
        req.reader.interface.readSliceAll(buf[0..to_read]) catch {
            // If drain fails, force close the connection
            req.keep_alive = false;
            req.close_after_response = true;
            return;
        };
        proto.add(&counters.bytes_read, to_read);
        remaining -= to_read;
    }
    req.body_read = true;
}

pub fn respondText(req: *Request, status: u16, body: []const u8) !void {
    if (method(req) != .HEAD and status == 200 and std.mem.eql(u8, body, "ok")) return respondRawOk(req);
    try respondBytes(req, status, "text/plain; charset=utf-8", body);
}

pub fn respondTextWithHeaders(req: *Request, status: u16, body: []const u8, extra_headers: []const proto.Header) !void {
    try respondBytesWithHeaders(req, status, "text/plain; charset=utf-8", body, extra_headers);
}

pub fn respondBytes(req: *Request, status: u16, content_type: []const u8, body: []const u8) !void {
    try respondBytesWithHeaders(req, status, content_type, body, &.{});
}

pub fn respondBytesWithHeaders(req: *Request, status: u16, content_type: []const u8, body: []const u8, extra_headers: []const proto.Header) !void {
    req.status_code = status;
    const reason = proto.reasonPhrase(status);
    const connection = if (req.keep_alive) "keep-alive" else "close";
    const date = http_date.formatHttpDate(req.date_seconds);

    var header_buffer: [4096]u8 = undefined;
    var stream = std.Io.Writer.fixed(&header_buffer);
    try stream.print("HTTP/1.1 {d} {s}\r\ncontent-type: {s}\r\ncontent-length: {d}\r\nconnection: {s}\r\ndate: {s}\r\n", .{ status, reason, content_type, body.len, connection, date });
    for (extra_headers) |header_item| {
        try stream.print("{s}: {s}\r\n", .{ header_item.name, header_item.value });
    }
    try stream.writeAll("\r\n");
    const headers = stream.buffered();

    try req.writer.interface.writeAll(headers);
    const head_only = method(req) == .HEAD;
    if (!head_only and body.len > 0) {
        try req.writer.interface.writeAll(body);
    }
    try req.writer.interface.flush();

    proto.inc(&counters.requests_served);
    proto.add(&counters.bytes_written, headers.len + if (head_only) 0 else body.len);
    req.close_after_response = !req.keep_alive;
}

// --- Minimal streaming response primitive -----------------------------
// See std_http.zig's copy of this comment for the full rationale: chunked
// transfer-encoding, no coroutines needed, backpressure comes from the
// same blocking req.writer.interface.flush() every buffered response here
// already uses.
pub fn beginStream(req: *Request, status: u16, content_type: []const u8) !void {
    return beginStreamWith(req, status, content_type, null, &.{});
}

/// Sends the response head for a streamed body: `content-length` when the
/// length is known (write with `writeBody`, finish with `endFixed`), chunked
/// otherwise (`writeChunk`, `endStream`). Headers must already be validated.
pub fn beginStreamWith(req: *Request, status: u16, content_type: []const u8, content_length: ?u64, extra_headers: []const proto.Header) !void {
    req.status_code = status;
    const reason = proto.reasonPhrase(status);
    const connection = if (req.keep_alive) "keep-alive" else "close";
    const date = http_date.formatHttpDate(req.date_seconds);
    var header_buffer: [4096]u8 = undefined;
    var stream = std.Io.Writer.fixed(&header_buffer);
    try stream.print("HTTP/1.1 {d} {s}\r\ncontent-type: {s}\r\n", .{ status, reason, content_type });
    if (content_length) |length| {
        try stream.print("content-length: {d}\r\n", .{length});
    } else {
        try stream.writeAll("transfer-encoding: chunked\r\n");
    }
    try stream.print("connection: {s}\r\ndate: {s}\r\n", .{ connection, date });
    for (extra_headers) |header_item| try stream.print("{s}: {s}\r\n", .{ header_item.name, header_item.value });
    try stream.writeAll("\r\n");
    const headers = stream.buffered();
    try req.writer.interface.writeAll(headers);
    try req.writer.interface.flush();
    proto.add(&counters.bytes_written, headers.len);
}

/// Body bytes of a fixed-length stream, written as they are.
pub fn writeBody(req: *Request, bytes: []const u8) !void {
    if (bytes.len == 0) return;
    try req.writer.interface.writeAll(bytes);
    try req.writer.interface.flush();
    proto.add(&counters.bytes_written, bytes.len);
}

/// Ends a fixed-length stream (all `content-length` bytes written).
pub fn endFixed(req: *Request) !void {
    try req.writer.interface.flush();
    proto.inc(&counters.requests_served);
    req.close_after_response = !req.keep_alive;
}

pub fn writeChunk(req: *Request, chunk: []const u8) !void {
    if (chunk.len == 0) return;
    var size_buffer: [18]u8 = undefined;
    const size_line = try std.fmt.bufPrint(&size_buffer, "{x}\r\n", .{chunk.len});
    try req.writer.interface.writeAll(size_line);
    try req.writer.interface.writeAll(chunk);
    try req.writer.interface.writeAll("\r\n");
    try req.writer.interface.flush();
    proto.add(&counters.bytes_written, size_line.len + chunk.len + 2);
}

pub fn endStream(req: *Request) !void {
    try req.writer.interface.writeAll("0\r\n\r\n");
    try req.writer.interface.flush();
    proto.inc(&counters.requests_served);
    req.close_after_response = !req.keep_alive;
}

pub fn respondStatic(req: *Request, status: u16, content_type: []const u8, content_length: u64, cache_control: []const u8, etag: []const u8, content_encoding: ?[]const u8, body: []const u8, head_only: bool) !void {
    req.status_code = status;
    const reason = proto.reasonPhrase(status);
    var response_buffer: [16384]u8 = undefined;
    const connection = if (req.keep_alive) "keep-alive" else "close";
    const encoding = content_encoding orelse "";
    const date = http_date.formatHttpDate(req.date_seconds);
    const response = if (status == 304 and content_encoding != null)
        try std.fmt.bufPrint(&response_buffer, "HTTP/1.1 304 Not Modified\r\ncache-control: {s}\r\netag: {s}\r\nvary: Accept-Encoding\r\nconnection: {s}\r\ndate: {s}\r\n\r\n", .{ cache_control, etag, connection, date })
    else if (status == 304)
        try std.fmt.bufPrint(&response_buffer, "HTTP/1.1 304 Not Modified\r\ncache-control: {s}\r\netag: {s}\r\nconnection: {s}\r\ndate: {s}\r\n\r\n", .{ cache_control, etag, connection, date })
    else if (content_encoding != null)
        try std.fmt.bufPrint(&response_buffer, "HTTP/1.1 {d} {s}\r\ncontent-type: {s}\r\ncontent-length: {d}\r\ncache-control: {s}\r\netag: {s}\r\ncontent-encoding: {s}\r\nvary: Accept-Encoding\r\nconnection: {s}\r\ndate: {s}\r\n\r\n", .{ status, reason, content_type, content_length, cache_control, etag, encoding, connection, date })
    else
        try std.fmt.bufPrint(&response_buffer, "HTTP/1.1 {d} {s}\r\ncontent-type: {s}\r\ncontent-length: {d}\r\ncache-control: {s}\r\netag: {s}\r\nconnection: {s}\r\ndate: {s}\r\n\r\n", .{ status, reason, content_type, content_length, cache_control, etag, connection, date });
    try req.writer.interface.writeAll(response);
    if (!head_only and status != 304) try req.writer.interface.writeAll(body);
    try req.writer.interface.flush();
    proto.inc(&counters.requests_served);
    proto.add(&counters.bytes_written, response.len + if (head_only or status == 304) 0 else body.len);
    req.close_after_response = !req.keep_alive;
}

pub fn respondRawOk(req: *Request) !void {
    req.status_code = 200;
    var response_buffer: [256]u8 = undefined;
    const connection = if (req.keep_alive) "keep-alive" else "close";
    const date = http_date.formatHttpDate(req.date_seconds);
    const bytes = try std.fmt.bufPrint(&response_buffer, "HTTP/1.1 200 OK\r\ncontent-type: text/plain; charset=utf-8\r\ncontent-length: 2\r\nconnection: {s}\r\ndate: {s}\r\n\r\nok", .{ connection, date });
    try writeRaw(req, bytes);
}

pub fn writeRaw(req: *Request, bytes: []const u8) !void {
    try req.writer.interface.writeAll(bytes);
    try req.writer.interface.flush();
    proto.inc(&counters.requests_served);
    proto.add(&counters.bytes_written, bytes.len);
    req.close_after_response = !req.keep_alive;
}

pub fn finish(_: *Request) !void {}
