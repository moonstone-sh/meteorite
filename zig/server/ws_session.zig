//! One WebSocket connection served on its own thread (thread-per-connection
//! strategy), plus the process-wide topic hub and heartbeat supervisor.
//!
//! A session is the server end of an upgraded request, or (`role = .client`)
//! a connection this process opened (`ws_client.zig`): a client masks the
//! frames it sends and refuses masked ones. Everything else is shared.
//!
//! The session reads frames through its own reader on the raw stream, never the
//! HTTP reader, so request data that handlers still read (path, params, headers,
//! all slices into the HTTP receive buffer) stays valid for the whole session.
//!
//! Timing lives in one supervisor thread for all sessions: it sends due pings,
//! and shuts down the socket of a peer that went quiet or a send that has been
//! stuck too long. Shutting down makes the blocked read or write return, so no
//! socket timeouts are needed (Io.Threaded treats EAGAIN on blocking sockets as
//! a bug). The supervisor only ever `tryLock`s a session's send lock.
const std = @import("std");
const Io = std.Io;
const ws = @import("websocket.zig");
const hub_mod = @import("ws_hub.zig");

pub const Hub = hub_mod.Hub;

pub const Spec = struct {
    max_message_bytes: usize = 1 << 20,
    max_frame_bytes: usize = 1 << 20,
    ping_interval_ms: u32 = 25_000,
    idle_timeout_ms: u32 = 60_000,
    send_timeout_ms: u32 = 10_000,
    max_connections: u32 = 1024,
};

pub const EventKind = enum { open, message, close };

pub const Event = struct {
    kind: EventKind,
    data: []const u8 = "",
    message_kind: ws.MessageKind = .text,
    close_code: ?u16 = null,
    close_reason: []const u8 = "",
};

/// Event-loop sessions (docs/event-loop.md) queue messages published to them
/// and ask the loop to have a worker write them, so publishers never block
/// on a slow peer.
pub const Scheduler = struct {
    ptr: *anyopaque,
    /// Queues a job that calls `flushOutbox` on this session.
    schedule: *const fn (ptr: *anyopaque) void,
};

/// Bounds of an event-loop session's queue of published messages; a peer that
/// falls this far behind is disconnected (it reconnects and catches up).
pub const outbox_max_messages = 256;
pub const outbox_max_bytes = 4 << 20;

/// Called for open, each message, and close. Errors close the connection with 1011.
pub const Handler = struct {
    ptr: *anyopaque,
    call: *const fn (ptr: *anyopaque, session: *Session, event: Event) anyerror!void,
};

// ------------------------------------------------------------ process-wide

var hub_instance: Hub = undefined;
var hub_once = std.atomic.Value(u8).init(0); // 0 none, 1 initializing, 2 ready

/// The process-wide hub (lazily created).
pub fn hub() *Hub {
    if (hub_once.load(.acquire) == 2) return &hub_instance;
    if (hub_once.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
        hub_instance = Hub.init(std.heap.smp_allocator);
        hub_once.store(2, .release);
    } else {
        while (hub_once.load(.acquire) != 2) std.atomic.spinLoopHint();
    }
    return &hub_instance;
}

/// Publish from any handler, WebSocket or plain HTTP.
pub fn publish(io: Io, topic: []const u8, kind: ws.MessageKind, data: []const u8) !hub_mod.PublishResult {
    return hub().publish(io, topic, kind, data, null);
}

const Registry = struct {
    var mutex: Io.Mutex = .init;
    var sessions: std.ArrayList(*Session) = .empty;
    var supervisor_started = std.atomic.Value(bool).init(false);

    fn add(io: Io, s: *Session) !void {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        try sessions.append(std.heap.smp_allocator, s);
        if (!supervisor_started.swap(true, .acq_rel)) {
            const t = std.Thread.spawn(.{}, supervise, .{io}) catch |err| {
                supervisor_started.store(false, .release);
                return err;
            };
            t.detach();
        }
    }

    fn remove(io: Io, s: *Session) void {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        for (sessions.items, 0..) |item, i| {
            if (item == s) {
                _ = sessions.swapRemove(i);
                return;
            }
        }
    }

    fn supervise(io: Io) void {
        while (true) {
            io.sleep(.{ .nanoseconds = 250 * std.time.ns_per_ms }, .awake) catch {};
            const now = nowMs(io);
            mutex.lockUncancelable(io);
            for (sessions.items) |s| s.tick(now);
            mutex.unlock(io);
        }
    }
};

fn nowMs(io: Io) i64 {
    return Io.Timestamp.now(io, .awake).toMilliseconds();
}

// ------------------------------------------------------------ session

pub const Session = struct {
    io: Io,
    stream: Io.net.Stream,
    writer: *Io.Writer,
    spec: Spec,
    id: hub_mod.ConnectionId = 0,
    /// `.client` for outgoing connections (ws_client.zig).
    role: ws.Role = .server,

    send_mutex: Io.Mutex = .init,
    refs: std.atomic.Value(u32) = .init(1),
    shut: std.atomic.Value(bool) = .init(false),
    close_sent: bool = false,

    last_seen_ms: std.atomic.Value(i64) = .init(0),
    last_ping_ms: std.atomic.Value(i64) = .init(0),
    sending_since_ms: std.atomic.Value(i64) = .init(0),
    /// Set when the server started the close handshake: give the peer a moment.
    closing_since_ms: std.atomic.Value(i64) = .init(0),

    /// Per-connection key/value state (handlers may run in a fresh Lua state per
    /// event, so this is where state lives between messages). Owned strings.
    state: std.StringHashMapUnmanaged([]u8) = .empty,
    state_bytes: usize = 0,

    /// Read side, set up by `begin` (the session must not move afterwards).
    handler: Handler = undefined,
    raw: Io.net.Stream.Reader = undefined,
    prefixed: Prefixed = undefined,
    assembler: ws.Assembler = undefined,
    payload: std.ArrayList(u8) = .empty,
    close_event: Event = .{ .kind = .close, .close_code = 1006 },
    /// After the server sends a close (protocol error, handler failure), keep
    /// reading and discarding until the peer's close arrives: closing a socket
    /// with unread data makes the kernel reset it, and the peer would never
    /// see the close frame. The supervisor ends this after a grace period.
    draining: bool = false,

    /// Event-loop sessions only: published messages waiting for a worker.
    scheduler: ?Scheduler = null,
    outbox_mutex: Io.Mutex = .init,
    outbox: std.ArrayList([]u8) = .empty,
    outbox_bytes: usize = 0,
    outbox_closed: bool = false,
    flush_scheduled: bool = false,

    pub const max_state_entries = 64;
    pub const max_state_bytes = 64 * 1024;

    pub fn init(io: Io, stream: Io.net.Stream, writer: *Io.Writer, spec: Spec) Session {
        return .{ .io = io, .stream = stream, .writer = writer, .spec = spec };
    }

    /// Frees per-connection state (`end` does it; also for a session that
    /// never began, such as an outgoing connection that failed).
    pub fn deinitState(self: *Session) void {
        var it = self.state.iterator();
        while (it.next()) |e| {
            std.heap.smp_allocator.free(e.key_ptr.*);
            std.heap.smp_allocator.free(e.value_ptr.*);
        }
        self.state.deinit(std.heap.smp_allocator);
    }

    pub fn stateGet(self: *Session, key: []const u8) ?[]const u8 {
        return self.state.get(key);
    }

    /// Only the connection's own thread touches state, so no lock is needed.
    pub fn stateSet(self: *Session, key: []const u8, value: []const u8) !void {
        const a = std.heap.smp_allocator;
        if (self.state.getEntry(key)) |e| {
            if (self.state_bytes - e.value_ptr.len + value.len > max_state_bytes) return error.StateTooLarge;
            const copy = try a.dupe(u8, value);
            self.state_bytes = self.state_bytes - e.value_ptr.len + value.len;
            a.free(e.value_ptr.*);
            e.value_ptr.* = copy;
            return;
        }
        if (self.state.count() >= max_state_entries) return error.StateTooLarge;
        if (self.state_bytes + key.len + value.len > max_state_bytes) return error.StateTooLarge;
        const k = try a.dupe(u8, key);
        errdefer a.free(k);
        const v = try a.dupe(u8, value);
        errdefer a.free(v);
        try self.state.put(a, k, v);
        self.state_bytes += key.len + value.len;
    }

    // --- sending (any thread)

    fn sendFrame(self: *Session, opcode: ws.Opcode, payload: []const u8) !void {
        self.send_mutex.lockUncancelable(self.io);
        defer self.send_mutex.unlock(self.io);
        if (self.shut.load(.acquire) or self.close_sent) return error.ConnectionClosed;
        self.sending_since_ms.store(nowMs(self.io), .release);
        defer self.sending_since_ms.store(0, .release);
        self.writeFrame(opcode, payload) catch return self.failSend();
        self.writer.flush() catch return self.failSend();
        if (opcode == .close) self.close_sent = true;
    }

    /// Writes one frame (the send lock held): plain from a server, masked
    /// with a fresh key from a client.
    fn writeFrame(self: *Session, opcode: ws.Opcode, payload: []const u8) !void {
        if (self.role == .server) {
            var header: [10]u8 = undefined;
            try self.writer.writeAll(ws.writeHeader(&header, opcode, true, payload.len));
            return self.writer.writeAll(payload);
        }
        var mask: [4]u8 = undefined;
        self.io.random(&mask);
        var header: [14]u8 = undefined;
        try self.writer.writeAll(ws.writeMaskedHeader(&header, opcode, true, payload.len, mask));
        var chunk: [4096]u8 = undefined;
        var offset: usize = 0;
        while (offset < payload.len) {
            const n = @min(chunk.len, payload.len - offset);
            @memcpy(chunk[0..n], payload[offset..][0..n]);
            ws.unmask(chunk[0..n], mask, offset);
            try self.writer.writeAll(chunk[0..n]);
            offset += n;
        }
    }

    fn failSend(self: *Session) error{ConnectionClosed} {
        self.shutdown();
        return error.ConnectionClosed;
    }

    pub fn send(self: *Session, kind: ws.MessageKind, data: []const u8) !void {
        if (data.len > self.spec.max_message_bytes) return error.MessageTooBig;
        return self.sendFrame(if (kind == .text) .text else .binary, data);
    }

    /// Starts the close handshake; the read loop ends when the peer answers
    /// (or the supervisor gives up after a short grace period).
    pub fn close(self: *Session, code: u16, reason: []const u8) void {
        var buffer: [125]u8 = undefined;
        self.sendFrame(.close, ws.closePayload(&buffer, code, reason)) catch {};
        _ = self.closing_since_ms.cmpxchgStrong(0, nowMs(self.io), .acq_rel, .acquire);
    }

    pub fn shutdown(self: *Session) void {
        if (self.shut.swap(true, .acq_rel)) return;
        self.stream.shutdown(self.io, .both) catch {};
    }

    // --- topics

    pub fn subscribe(self: *Session, topic: []const u8) !void {
        try hub().subscribe(self.io, self.id, topic);
    }

    pub fn unsubscribe(self: *Session, topic: []const u8) void {
        hub().unsubscribe(self.io, self.id, topic);
    }

    /// Publish to a topic, skipping this connection.
    pub fn publish(self: *Session, topic: []const u8, kind: ws.MessageKind, data: []const u8) !hub_mod.PublishResult {
        return hub().publish(self.io, topic, kind, data, self.id);
    }

    fn sink(self: *Session) hub_mod.Sink {
        return .{ .ptr = self, .send = sinkSend, .retain = sinkRetain, .release = sinkRelease, .close = sinkClose };
    }
    fn sinkClose(ptr: *anyopaque, code: u16, reason: []const u8) void {
        const self: *Session = @ptrCast(@alignCast(ptr));
        self.close(code, reason);
    }
    fn sinkSend(ptr: *anyopaque, topic: []const u8, kind: ws.MessageKind, data: []const u8) anyerror!void {
        _ = topic;
        const self: *Session = @ptrCast(@alignCast(ptr));
        if (self.scheduler != null) return self.enqueue(kind, data);
        return self.send(kind, data);
    }

    /// Queues a published message (event-loop sessions); a worker writes it.
    fn enqueue(self: *Session, kind: ws.MessageKind, data: []const u8) !void {
        if (data.len > self.spec.max_message_bytes) return error.MessageTooBig;
        if (self.shut.load(.acquire)) return error.ConnectionClosed;
        const opcode: ws.Opcode = if (kind == .text) .text else .binary;
        var header: [14]u8 = undefined;
        var mask: [4]u8 = .{ 0, 0, 0, 0 };
        if (self.role == .client) self.io.random(&mask);
        const head = if (self.role == .client)
            ws.writeMaskedHeader(&header, opcode, true, data.len, mask)
        else
            ws.writeHeader(header[0..10], opcode, true, data.len);
        const frame = try std.heap.smp_allocator.alloc(u8, head.len + data.len);
        @memcpy(frame[0..head.len], head);
        @memcpy(frame[head.len..], data);
        if (self.role == .client) ws.unmask(frame[head.len..], mask, 0);
        var schedule = false;
        {
            self.outbox_mutex.lockUncancelable(self.io);
            defer self.outbox_mutex.unlock(self.io);
            if (self.outbox_closed) {
                std.heap.smp_allocator.free(frame);
                return error.ConnectionClosed;
            }
            if (self.outbox.items.len >= outbox_max_messages or self.outbox_bytes + frame.len > outbox_max_bytes) {
                std.heap.smp_allocator.free(frame);
                self.shutdown(); // too far behind: drop the peer
                return error.SubscriberLagging;
            }
            self.outbox.append(std.heap.smp_allocator, frame) catch |err| {
                std.heap.smp_allocator.free(frame);
                return err;
            };
            self.outbox_bytes += frame.len;
            if (!self.flush_scheduled) {
                self.flush_scheduled = true;
                schedule = true;
            }
        }
        if (schedule) self.scheduler.?.schedule(self.scheduler.?.ptr);
    }

    /// Writes queued messages (a worker, after `Scheduler.schedule`).
    pub fn flushOutbox(self: *Session) void {
        while (true) {
            var frames: std.ArrayList([]u8) = .empty;
            {
                self.outbox_mutex.lockUncancelable(self.io);
                defer self.outbox_mutex.unlock(self.io);
                if (self.outbox.items.len == 0) {
                    self.flush_scheduled = false;
                    return;
                }
                frames = self.outbox;
                self.outbox = .empty;
                self.outbox_bytes = 0;
            }
            defer {
                for (frames.items) |frame| std.heap.smp_allocator.free(frame);
                frames.deinit(std.heap.smp_allocator);
            }
            for (frames.items) |frame| self.writeRawFrame(frame) catch break;
        }
    }

    fn writeRawFrame(self: *Session, frame: []const u8) !void {
        self.send_mutex.lockUncancelable(self.io);
        defer self.send_mutex.unlock(self.io);
        if (self.shut.load(.acquire) or self.close_sent) return error.ConnectionClosed;
        self.sending_since_ms.store(nowMs(self.io), .release);
        defer self.sending_since_ms.store(0, .release);
        self.writer.writeAll(frame) catch return self.failSend();
        self.writer.flush() catch return self.failSend();
    }

    fn closeOutbox(self: *Session) void {
        self.outbox_mutex.lockUncancelable(self.io);
        defer self.outbox_mutex.unlock(self.io);
        self.outbox_closed = true;
        for (self.outbox.items) |frame| std.heap.smp_allocator.free(frame);
        self.outbox.deinit(std.heap.smp_allocator);
        self.outbox = .empty;
        self.outbox_bytes = 0;
    }
    fn sinkRetain(ptr: *anyopaque) void {
        const self: *Session = @ptrCast(@alignCast(ptr));
        _ = self.refs.fetchAdd(1, .acq_rel);
    }
    fn sinkRelease(ptr: *anyopaque) void {
        const self: *Session = @ptrCast(@alignCast(ptr));
        _ = self.refs.fetchSub(1, .acq_rel);
    }

    // --- supervisor (called with the registry lock held; never blocks)

    fn tick(self: *Session, now: i64) void {
        if (self.shut.load(.acquire)) return;
        const closing = self.closing_since_ms.load(.acquire);
        if (closing != 0 and now - closing > 2000) return self.shutdown();
        const sending = self.sending_since_ms.load(.acquire);
        if (sending != 0 and now - sending > self.spec.send_timeout_ms) return self.shutdown();
        if (now - self.last_seen_ms.load(.acquire) > self.spec.idle_timeout_ms) return self.shutdown();
        if (self.spec.ping_interval_ms == 0) return;
        if (now - self.last_ping_ms.load(.acquire) < self.spec.ping_interval_ms) return;
        if (!self.send_mutex.tryLock()) return; // a send is in progress; try next tick
        defer self.send_mutex.unlock(self.io);
        if (self.close_sent) return;
        self.writeFrame(.ping, "") catch return self.shutdown();
        self.writer.flush() catch return self.shutdown();
        self.last_ping_ms.store(now, .release);
    }

    // --- the read loop (the connection's own thread)

    /// Serves the connection until it closes, on the calling thread
    /// (thread-per-connection and pool strategies). `leftover` holds bytes the
    /// client sent after the handshake that the HTTP reader already buffered.
    pub fn run(self: *Session, leftover: []const u8, handler: Handler) !void {
        const read_buffer = try std.heap.smp_allocator.alloc(u8, 16 * 1024);
        defer std.heap.smp_allocator.free(read_buffer);
        try self.begin(leftover, handler, read_buffer);
        defer self.end();
        _ = self.step(false);
    }

    /// Joins the hub, sets up reading (from `read_buffer`, which must outlive
    /// the session) and delivers the open event.
    pub fn begin(self: *Session, leftover: []const u8, handler: Handler, read_buffer: []u8) !void {
        const now = nowMs(self.io);
        self.last_seen_ms.store(now, .release);
        self.last_ping_ms.store(now, .release);
        self.handler = handler;
        self.raw = self.stream.reader(self.io, read_buffer);
        self.prefixed = .{ .leftover = leftover, .inner = &self.raw.interface };
        self.assembler = ws.Assembler.init(std.heap.smp_allocator, self.spec.max_message_bytes);
        errdefer self.assembler.deinit();
        // An outgoing connection reserved its id when it was dialed.
        if (self.id == 0) self.id = hub().reserveId();
        try hub().registerAs(self.io, self.id, self.sink());
        errdefer hub().unregister(self.io, self.id);
        try Registry.add(self.io, self);
        handler.call(handler.ptr, self, .{ .kind = .open }) catch |err| {
            self.close(ws.CloseCode.internal_error, @errorName(err));
        };
    }

    /// True when received bytes are waiting to be handled.
    pub fn hasBuffered(self: *Session) bool {
        return self.prefixed.leftover.len > 0 or self.raw.interface.bufferedLen() > 0;
    }

    pub const Step = enum { idle, closed };

    /// Reads and handles frames. With `park_when_idle` it returns `.idle` once
    /// everything received so far is handled (the caller waits for the socket
    /// to be readable again, then steps again); otherwise it reads until the
    /// connection ends. `.closed`: call `end`.
    pub fn step(self: *Session, park_when_idle: bool) Step {
        const allocator = std.heap.smp_allocator;
        var first = true;
        while (!self.shut.load(.acquire)) {
            if (park_when_idle and !first and !self.hasBuffered()) return .idle;
            first = false;
            var head: [14]u8 = undefined;
            self.prefixed.readExact(head[0..2]) catch return .closed;
            const length_bytes: usize = switch (head[1] & 0x7F) {
                126 => @as(usize, 2),
                127 => @as(usize, 8),
                else => @as(usize, 0),
            };
            // Client frames carry a 4-byte mask; a server's carry none (a
            // masked one is refused by parseFrameHeader below).
            const mask_bytes: usize = if (head[1] & 0x80 != 0) 4 else 0;
            const extra = length_bytes + mask_bytes;
            self.prefixed.readExact(head[2 .. 2 + extra]) catch return .closed;
            const header = (ws.parseFrameHeader(head[0 .. 2 + extra], if (self.draining) std.math.maxInt(u63) else self.spec.max_frame_bytes, self.role) catch |err| {
                if (self.draining) return .closed;
                self.close(ws.closeCodeFor(err), @errorName(err));
                self.close_event.close_code = ws.closeCodeFor(err);
                if (err != error.FrameTooBig) return .closed; // framing is lost; nothing to drain
                self.draining = true;
                // The header was valid apart from its size: skip its payload.
                const length: u64 = switch (length_bytes) {
                    2 => std.mem.readInt(u16, head[2..4], .big),
                    8 => std.mem.readInt(u64, head[2..10], .big),
                    else => head[1] & 0x7F,
                };
                self.prefixed.discard(length) catch return .closed;
                continue;
            }).?;
            if (!self.draining and self.close_sent) self.draining = true; // the handler called ws:close
            if (self.draining) {
                if (header.opcode == .close) {
                    // The peer answered a close this end started: report its
                    // code, unless an error already chose one.
                    if (self.close_event.close_code == 1006 and header.payload_len <= 125) {
                        self.payload.resize(allocator, @intCast(header.payload_len)) catch return .closed;
                        self.prefixed.readExact(self.payload.items) catch return .closed;
                        if (header.masked) ws.unmask(self.payload.items, header.mask, 0);
                        if (ws.parseClose(self.payload.items)) |c| {
                            self.close_event.close_code = c.code orelse 1005;
                            self.close_event.close_reason = c.reason;
                        } else |_| {}
                    }
                    return .closed;
                }
                self.prefixed.discard(header.payload_len) catch return .closed;
                continue;
            }
            self.payload.resize(allocator, @intCast(header.payload_len)) catch {
                self.close(ws.CloseCode.internal_error, "OutOfMemory");
                return .closed;
            };
            self.prefixed.readExact(self.payload.items) catch return .closed;
            if (header.masked) ws.unmask(self.payload.items, header.mask, 0);
            self.last_seen_ms.store(nowMs(self.io), .release);

            const event = self.assembler.feedFrame(header, self.payload.items) catch |err| {
                self.close(ws.closeCodeFor(err), @errorName(err));
                self.close_event.close_code = ws.closeCodeFor(err);
                self.draining = true;
                continue;
            };
            switch (event) {
                .none, .pong => {},
                .ping => |data| self.sendFrame(.pong, data) catch return .closed,
                .close => |c| {
                    self.close_event.close_code = c.code orelse 1005;
                    self.close_event.close_reason = c.reason;
                    if (!self.close_sent) {
                        var buffer: [125]u8 = undefined;
                        self.sendFrame(.close, ws.closePayload(&buffer, c.code orelse ws.CloseCode.normal, "")) catch {};
                    }
                    return .closed;
                },
                .message => |m| self.handler.call(self.handler.ptr, self, .{ .kind = .message, .data = m.data, .message_kind = m.kind }) catch |err| {
                    self.close(ws.CloseCode.internal_error, @errorName(err));
                    self.close_event.close_code = ws.CloseCode.internal_error;
                    self.draining = true;
                },
            }
        }
        return .closed;
    }

    /// Delivers the close event, leaves the hub and frees the read side.
    pub fn end(self: *Session) void {
        // The reason may point into `payload`, still alive here.
        self.handler.call(self.handler.ptr, self, self.close_event) catch {};
        self.closeOutbox();
        self.finish();
        self.assembler.deinit();
        self.payload.deinit(std.heap.smp_allocator);
    }

    fn finish(self: *Session) void {
        hub().unregister(self.io, self.id);
        Registry.remove(self.io, self);
        // Publishers that retained this session before unregister may still be
        // sending; wait for them before the caller frees anything.
        while (self.refs.load(.acquire) > 1) std.Thread.yield() catch {};
        self.deinitState();
    }
};

/// Reads first from bytes the HTTP reader had already buffered, then the stream.
const Prefixed = struct {
    leftover: []const u8,
    inner: *Io.Reader,

    fn readExact(self: *Prefixed, out: []u8) !void {
        var filled: usize = 0;
        if (self.leftover.len > 0) {
            const n = @min(self.leftover.len, out.len);
            @memcpy(out[0..n], self.leftover[0..n]);
            self.leftover = self.leftover[n..];
            filled = n;
        }
        if (filled < out.len) try self.inner.readSliceAll(out[filled..]);
    }

    fn discard(self: *Prefixed, count: u64) !void {
        var left = count;
        const from_leftover = @min(left, self.leftover.len);
        self.leftover = self.leftover[@intCast(from_leftover)..];
        left -= from_leftover;
        if (left > 0) try self.inner.discardAll64(left);
    }
};

/// Per-route connection caps, keyed by route id at comptime.
pub fn RouteSlots(comptime route_id: []const u8) type {
    return struct {
        /// Referenced so each route gets its own type (and counter): Zig gives
        /// generic structs that capture nothing a single shared identity.
        pub const id = route_id;
        var active = std.atomic.Value(u32).init(0);

        pub fn acquire(max: u32) bool {
            var current = active.load(.acquire);
            while (current < max) {
                current = active.cmpxchgWeak(current, current + 1, .acq_rel, .acquire) orelse return true;
            }
            return false;
        }

        pub fn release() void {
            _ = active.fetchSub(1, .acq_rel);
        }
    };
}

// ------------------------------------------------------------ tests

const testing = std.testing;

const Echo = struct {
    events: std.ArrayList(u8) = .empty,

    fn call(ptr: *anyopaque, session: *Session, event: Event) anyerror!void {
        const self: *Echo = @ptrCast(@alignCast(ptr));
        try self.events.append(std.heap.smp_allocator, switch (event.kind) {
            .open => 'o',
            .message => 'm',
            .close => 'c',
        });
        if (event.kind == .message) {
            if (std.mem.eql(u8, event.data, "count")) {
                const n = if (session.stateGet("n")) |v| v.len else 0;
                var buf: [64]u8 = undefined;
                @memset(buf[0 .. n + 1], 'x');
                try session.stateSet("n", buf[0 .. n + 1]);
                return session.send(.text, buf[0 .. n + 1]);
            }
            if (std.mem.eql(u8, event.data, "fail")) return error.HandlerFailed;
            try session.send(event.message_kind, event.data);
        }
    }
};

fn serveOne(io: Io, server: *Io.net.Server, echo: *Echo) void {
    var stream = server.accept(io) catch return;
    defer stream.close(io);
    var send_buffer: [4096]u8 = undefined;
    var w = stream.writer(io, &send_buffer);
    var session = Session.init(io, stream, &w.interface, .{ .max_message_bytes = 64, .max_frame_bytes = 64, .ping_interval_ms = 0 });
    session.run("", .{ .ptr = echo, .call = Echo.call }) catch {};
}

fn clientFrame(buf: []u8, opcode: u8, fin: bool, payload: []const u8) []const u8 {
    const mask = [4]u8{ 1, 2, 3, 4 };
    buf[0] = (if (fin) @as(u8, 0x80) else 0) | opcode;
    buf[1] = 0x80 | @as(u8, @intCast(payload.len));
    @memcpy(buf[2..6], &mask);
    for (payload, 0..) |b, i| buf[6 + i] = b ^ mask[i % 4];
    return buf[0 .. 6 + payload.len];
}

fn readServerFrame(r: *Io.Reader, out: []u8) !struct { opcode: u8, data: []const u8 } {
    var head: [2]u8 = undefined;
    try r.readSliceAll(&head);
    const len = head[1] & 0x7F; // tests stay under 126 bytes
    try r.readSliceAll(out[0..len]);
    return .{ .opcode = head[0] & 0x0F, .data = out[0..len] };
}

test "session over a real socket: echo, fragments, ping, state, close" {
    const io = testing.io;
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var echo: Echo = .{};
    defer echo.events.deinit(std.heap.smp_allocator);
    const thread = try std.Thread.spawn(.{}, serveOne, .{ io, &server, &echo });

    var client = try server.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    var rbuf: [1024]u8 = undefined;
    var wbuf: [1024]u8 = undefined;
    var cr = client.reader(io, &rbuf);
    var cw = client.writer(io, &wbuf);
    var frame: [256]u8 = undefined;
    var out: [256]u8 = undefined;

    try cw.interface.writeAll(clientFrame(&frame, 0x1, true, "hello"));
    try cw.interface.flush();
    var got = try readServerFrame(&cr.interface, &out);
    try testing.expectEqual(@as(u8, 0x1), got.opcode);
    try testing.expectEqualStrings("hello", got.data);

    // fragmented binary with a ping in between
    try cw.interface.writeAll(clientFrame(&frame, 0x2, false, "ab"));
    try cw.interface.writeAll(clientFrame(&frame, 0x9, true, "p!"));
    try cw.interface.writeAll(clientFrame(&frame, 0x0, true, "cd"));
    try cw.interface.flush();
    got = try readServerFrame(&cr.interface, &out);
    try testing.expectEqual(@as(u8, 0xA), got.opcode);
    try testing.expectEqualStrings("p!", got.data);
    got = try readServerFrame(&cr.interface, &out);
    try testing.expectEqual(@as(u8, 0x2), got.opcode);
    try testing.expectEqualStrings("abcd", got.data);

    // per-connection state survives between messages
    try cw.interface.writeAll(clientFrame(&frame, 0x1, true, "count"));
    try cw.interface.writeAll(clientFrame(&frame, 0x1, true, "count"));
    try cw.interface.flush();
    try testing.expectEqualStrings("x", (try readServerFrame(&cr.interface, &out)).data);
    try testing.expectEqualStrings("xx", (try readServerFrame(&cr.interface, &out)).data);

    // close handshake: the server echoes the code
    try cw.interface.writeAll(clientFrame(&frame, 0x8, true, &.{ 0x03, 0xE8 }));
    try cw.interface.flush();
    got = try readServerFrame(&cr.interface, &out);
    try testing.expectEqual(@as(u8, 0x8), got.opcode);
    try testing.expectEqualSlices(u8, &.{ 0x03, 0xE8 }, got.data);
    thread.join();
    try testing.expectEqualStrings("ommmmc", echo.events.items);
}

test "session closes with the right code on protocol errors" {
    const io = testing.io;
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var echo: Echo = .{};
    defer echo.events.deinit(std.heap.smp_allocator);
    const thread = try std.Thread.spawn(.{}, serveOne, .{ io, &server, &echo });
    var client = try server.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    var rbuf: [1024]u8 = undefined;
    var wbuf: [1024]u8 = undefined;
    var cr = client.reader(io, &rbuf);
    var cw = client.writer(io, &wbuf);
    var frame: [256]u8 = undefined;
    var out: [256]u8 = undefined;

    // 70 bytes > max_message_bytes (64): close 1009
    try cw.interface.writeAll(clientFrame(&frame, 0x1, true, "a" ** 70));
    try cw.interface.flush();
    const got = try readServerFrame(&cr.interface, &out);
    try testing.expectEqual(@as(u8, 0x8), got.opcode);
    try testing.expectEqual(@as(u16, 1009), std.mem.readInt(u16, got.data[0..2], .big));
    client.shutdown(io, .both) catch {};
    thread.join();
    try testing.expectEqualStrings("oc", echo.events.items);
}

test "route slots are per route" {
    const A = RouteSlots("a");
    const B = RouteSlots("b");
    try testing.expect(A.acquire(1));
    try testing.expect(!A.acquire(1));
    try testing.expect(B.acquire(1)); // a separate counter
    A.release();
    B.release();
    try testing.expect(A.acquire(1));
    A.release();
}
