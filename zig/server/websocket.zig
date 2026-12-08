//! WebSocket protocol core (RFC 6455), server and client roles, backend-neutral.
//!
//! Pure functions and small state machines with no I/O, so every connection
//! strategy (thread per connection, pool, event loop) shares one implementation:
//!
//! - `validateUpgrade` / `acceptKey`: the opening handshake.
//! - `parseHeader`: incremental frame-header parsing with every server-side
//!   validity rule (client frames masked, no RSV bits without extensions,
//!   control frames short and unfragmented, size limits).
//! - `unmask`: payload unmasking, resumable at any offset.
//! - `Assembler`: joins fragments into messages, enforces the message limit,
//!   interleaves control frames, and validates UTF-8 for text messages.
//! - `writeHeader`, `closePayload`, `parseClose`: building server frames.
//! - Client role (`ws_client.zig`): `parseFrameHeader(.., .client)` (server
//!   frames are never masked), `writeMaskedHeader`, `writeUpgradeRequest`
//!   and `validateUpgradeResponse`.
//!
//! No extensions (permessage-deflate) and no subprotocol negotiation yet.
const std = @import("std");

pub const guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

pub const Opcode = enum(u4) {
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xA,
    _,

    pub fn isControl(op: Opcode) bool {
        return @intFromEnum(op) & 0x8 != 0;
    }
};

/// Close status codes (RFC 6455 §7.4.1) used by the server.
pub const CloseCode = struct {
    pub const normal: u16 = 1000;
    pub const going_away: u16 = 1001;
    pub const protocol_error: u16 = 1002;
    pub const unsupported_data: u16 = 1003;
    pub const invalid_payload: u16 = 1007;
    pub const policy_violation: u16 = 1008;
    pub const message_too_big: u16 = 1009;
    pub const internal_error: u16 = 1011;
};

/// A close code that may appear on the wire (§7.4).
pub fn isValidCloseCode(code: u16) bool {
    return switch (code) {
        1000...1003, 1007...1011 => true,
        3000...4999 => true,
        else => false,
    };
}

// ------------------------------------------------------------ handshake

pub const UpgradeError = error{
    NotGet,
    MissingUpgrade,
    MissingConnectionUpgrade,
    UnsupportedVersion,
    InvalidKey,
};

/// True when a comma-separated header value contains `token` (case-insensitive).
pub fn headerHasToken(value: []const u8, token: []const u8) bool {
    var it = std.mem.splitScalar(u8, value, ',');
    while (it.next()) |part| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, part, " \t"), token)) return true;
    }
    return false;
}

pub const UpgradeRequest = struct {
    is_get: bool,
    upgrade: ?[]const u8,
    connection: ?[]const u8,
    version: ?[]const u8,
    key: ?[]const u8,
};

/// Checks a client's opening handshake. Returns the trimmed Sec-WebSocket-Key.
/// Callers answer `UnsupportedVersion` with 426 and `Sec-WebSocket-Version: 13`,
/// everything else with 400.
pub fn validateUpgrade(req: UpgradeRequest) UpgradeError![]const u8 {
    if (!req.is_get) return error.NotGet;
    const upgrade = req.upgrade orelse return error.MissingUpgrade;
    if (!headerHasToken(upgrade, "websocket")) return error.MissingUpgrade;
    const connection = req.connection orelse return error.MissingConnectionUpgrade;
    if (!headerHasToken(connection, "upgrade")) return error.MissingConnectionUpgrade;
    const version = std.mem.trim(u8, req.version orelse return error.UnsupportedVersion, " \t");
    if (!std.mem.eql(u8, version, "13")) return error.UnsupportedVersion;
    const key = std.mem.trim(u8, req.key orelse return error.InvalidKey, " \t");
    // The key is 16 random bytes, base64: exactly 24 characters.
    if (key.len != 24) return error.InvalidKey;
    var decoded: [18]u8 = undefined;
    const n = std.base64.standard.Decoder.calcSizeForSlice(key) catch return error.InvalidKey;
    if (n != 16) return error.InvalidKey;
    std.base64.standard.Decoder.decode(decoded[0..n], key) catch return error.InvalidKey;
    return key;
}

/// Sec-WebSocket-Accept for a client key: base64(SHA-1(key ++ guid)).
pub fn acceptKey(key: []const u8) [28]u8 {
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(key);
    sha.update(guid);
    var digest: [20]u8 = undefined;
    sha.final(&digest);
    var out: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &digest);
    return out;
}

/// The 101 response head. `buffer` needs 160 bytes.
pub fn writeUpgradeResponse(buffer: []u8, key: []const u8) ![]const u8 {
    const accept = acceptKey(key);
    return std.fmt.bufPrint(
        buffer,
        "HTTP/1.1 101 Switching Protocols\r\nupgrade: websocket\r\nconnection: Upgrade\r\nsec-websocket-accept: {s}\r\n\r\n",
        .{&accept},
    );
}

// ------------------------------------------------------------ frames

pub const FrameHeader = struct {
    fin: bool,
    opcode: Opcode,
    masked: bool,
    mask: [4]u8,
    payload_len: u64,
    /// Bytes the header occupied.
    header_len: usize,
};

pub const FrameError = error{
    /// RSV bits set: no extension was negotiated. Close 1002.
    ReservedBits,
    /// Opcode 3-7 or 0xB-0xF. Close 1002.
    UnknownOpcode,
    /// Control frame fragmented or longer than 125 bytes. Close 1002.
    BadControlFrame,
    /// Client frame without a mask. Close 1002.
    UnmaskedClientFrame,
    /// Server frame with a mask (client role). Close 1002.
    MaskedServerFrame,
    /// 64-bit length with the high bit set, or a non-minimal length. Close 1002.
    BadLength,
    /// Payload over the configured frame limit. Close 1009.
    FrameTooBig,
};

/// Close code a frame or message error maps to.
pub fn closeCodeFor(err: anyerror) u16 {
    return switch (err) {
        error.FrameTooBig, error.MessageTooBig => CloseCode.message_too_big,
        error.InvalidUtf8, error.InvalidClosePayload => CloseCode.invalid_payload,
        else => CloseCode.protocol_error,
    };
}

/// Which end of the connection this is: a server reads masked frames and
/// writes unmasked ones, a client the other way round (§5.1).
pub const Role = enum { server, client };

/// Parses a client frame header from the start of `buf`. Returns null when more
/// bytes are needed (at most 14 are ever required).
pub fn parseHeader(buf: []const u8, max_frame_bytes: u64) FrameError!?FrameHeader {
    return parseFrameHeader(buf, max_frame_bytes, .server);
}

/// Parses the header of a frame received by `role`: a server requires masked
/// frames, a client refuses them (`MaskedServerFrame`, close 1002).
pub fn parseFrameHeader(buf: []const u8, max_frame_bytes: u64, role: Role) FrameError!?FrameHeader {
    if (buf.len < 2) return null;
    const b0 = buf[0];
    const b1 = buf[1];
    if (b0 & 0x70 != 0) return error.ReservedBits;
    const opcode: Opcode = @enumFromInt(@as(u4, @truncate(b0 & 0x0F)));
    switch (opcode) {
        .continuation, .text, .binary, .close, .ping, .pong => {},
        _ => return error.UnknownOpcode,
    }
    const fin = b0 & 0x80 != 0;
    const masked = b1 & 0x80 != 0;
    switch (role) {
        .server => if (!masked) return error.UnmaskedClientFrame,
        .client => if (masked) return error.MaskedServerFrame,
    }
    var len: u64 = b1 & 0x7F;
    var pos: usize = 2;
    if (len == 126) {
        if (buf.len < pos + 2) return null;
        len = std.mem.readInt(u16, buf[pos..][0..2], .big);
        if (len < 126) return error.BadLength;
        pos += 2;
    } else if (len == 127) {
        if (buf.len < pos + 8) return null;
        len = std.mem.readInt(u64, buf[pos..][0..8], .big);
        if (len >> 63 != 0 or len <= 0xFFFF) return error.BadLength;
        pos += 8;
    }
    if (opcode.isControl() and (!fin or len > 125)) return error.BadControlFrame;
    var mask: [4]u8 = .{ 0, 0, 0, 0 };
    if (masked) {
        if (buf.len < pos + 4) return null;
        @memcpy(&mask, buf[pos..][0..4]);
        pos += 4;
    }
    if (len > max_frame_bytes) return error.FrameTooBig;
    return .{ .fin = fin, .opcode = opcode, .masked = masked, .mask = mask, .payload_len = len, .header_len = pos };
}

/// XORs `data` in place with the mask; `offset` is how many payload bytes of
/// this frame came before `data`, so a payload can be unmasked in pieces.
pub fn unmask(data: []u8, mask: [4]u8, offset: u64) void {
    for (data, 0..) |*byte, i| byte.* ^= mask[@intCast((offset + i) % 4)];
}

/// A server frame header (never masked). `buffer` needs 10 bytes.
pub fn writeHeader(buffer: *[10]u8, opcode: Opcode, fin: bool, payload_len: u64) []const u8 {
    buffer[0] = (if (fin) @as(u8, 0x80) else 0) | @as(u8, @intFromEnum(opcode));
    if (payload_len < 126) {
        buffer[1] = @intCast(payload_len);
        return buffer[0..2];
    } else if (payload_len <= 0xFFFF) {
        buffer[1] = 126;
        std.mem.writeInt(u16, buffer[2..4], @intCast(payload_len), .big);
        return buffer[0..4];
    }
    buffer[1] = 127;
    std.mem.writeInt(u64, buffer[2..10], payload_len, .big);
    return buffer[0..10];
}

/// A client frame header: mask bit set, followed by the masking key. `buffer`
/// needs 14 bytes. The payload must be masked with `mask` (`unmask` does both).
pub fn writeMaskedHeader(buffer: *[14]u8, opcode: Opcode, fin: bool, payload_len: u64, mask: [4]u8) []const u8 {
    var plain: [10]u8 = undefined;
    const head = writeHeader(&plain, opcode, fin, payload_len);
    @memcpy(buffer[0..head.len], head);
    buffer[1] |= 0x80;
    @memcpy(buffer[head.len..][0..4], &mask);
    return buffer[0 .. head.len + 4];
}

// ------------------------------------------------------------ client handshake

/// The opening handshake of a client (§4.1). `key` is 16 random bytes in
/// base64; `host` is the Host header value; `extra` holds the caller's
/// headers as complete `name: value\r\n` lines (already checked).
pub fn writeUpgradeRequest(buffer: []u8, host: []const u8, target: []const u8, key: []const u8, extra: []const u8) ![]const u8 {
    return std.fmt.bufPrint(
        buffer,
        "GET {s} HTTP/1.1\r\nhost: {s}\r\nupgrade: websocket\r\nconnection: Upgrade\r\nsec-websocket-key: {s}\r\nsec-websocket-version: 13\r\n{s}\r\n",
        .{ target, host, key, extra },
    );
}

/// Where the response head ends (the index after its blank line), or null
/// while more bytes are needed.
pub fn findHeadEnd(buf: []const u8) ?usize {
    const at = std.mem.indexOf(u8, buf, "\r\n\r\n") orelse return null;
    return at + 4;
}

pub const HandshakeError = error{
    /// Not an HTTP/1.1 status line.
    BadResponse,
    /// A status other than 101 (`status` of `validateUpgradeResponse` says which).
    UpgradeRefused,
    MissingUpgrade,
    MissingConnectionUpgrade,
    /// Sec-WebSocket-Accept missing or not the one for our key.
    BadAcceptKey,
    /// The server picked an extension or subprotocol this client never offered.
    UnexpectedExtension,
};

/// Checks a server's handshake response head (status line and headers, the
/// blank line included or not). `status` is set even when it is refused.
pub fn validateUpgradeResponse(head: []const u8, key: []const u8, status: *u16) HandshakeError!void {
    status.* = 0;
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    const status_line = lines.next() orelse return error.BadResponse;
    if (!std.mem.startsWith(u8, status_line, "HTTP/1.1 ") or status_line.len < 12) return error.BadResponse;
    status.* = std.fmt.parseInt(u16, status_line[9..12], 10) catch return error.BadResponse;
    if (status.* != 101) return error.UpgradeRefused;
    var upgrade = false;
    var connection = false;
    var accept_ok = false;
    const expected = acceptKey(key);
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.BadResponse;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "upgrade")) {
            upgrade = headerHasToken(value, "websocket");
        } else if (std.ascii.eqlIgnoreCase(name, "connection")) {
            connection = headerHasToken(value, "upgrade");
        } else if (std.ascii.eqlIgnoreCase(name, "sec-websocket-accept")) {
            accept_ok = std.mem.eql(u8, value, &expected);
        } else if (std.ascii.eqlIgnoreCase(name, "sec-websocket-extensions") or std.ascii.eqlIgnoreCase(name, "sec-websocket-protocol")) {
            if (value.len > 0) return error.UnexpectedExtension;
        }
    }
    if (!upgrade) return error.MissingUpgrade;
    if (!connection) return error.MissingConnectionUpgrade;
    if (!accept_ok) return error.BadAcceptKey;
}

/// Close frame payload: code then a reason, cut so the payload stays ≤ 125 bytes
/// without splitting a UTF-8 sequence.
pub fn closePayload(buffer: *[125]u8, code: u16, reason: []const u8) []const u8 {
    std.mem.writeInt(u16, buffer[0..2], code, .big);
    var n = @min(reason.len, buffer.len - 2);
    while (n > 0 and n < reason.len and (reason[n] & 0xC0) == 0x80) n -= 1;
    @memcpy(buffer[2..][0..n], reason[0..n]);
    return buffer[0 .. 2 + n];
}

pub const Close = struct { code: ?u16, reason: []const u8 };

/// Parses a received close payload (§5.5.1): empty, or a valid code plus UTF-8.
pub fn parseClose(payload: []const u8) error{InvalidClosePayload}!Close {
    if (payload.len == 0) return .{ .code = null, .reason = "" };
    if (payload.len == 1) return error.InvalidClosePayload;
    const code = std.mem.readInt(u16, payload[0..2], .big);
    if (!isValidCloseCode(code)) return error.InvalidClosePayload;
    const reason = payload[2..];
    if (!std.unicode.utf8ValidateSlice(reason)) return error.InvalidClosePayload;
    return .{ .code = code, .reason = reason };
}

// ------------------------------------------------------------ messages

pub const MessageKind = enum { text, binary };

pub const Event = union(enum) {
    /// A complete data message; the slice lives until the next `feedFrame`.
    message: struct { kind: MessageKind, data: []const u8 },
    ping: []const u8,
    pong: []const u8,
    close: Close,
    /// A data fragment was buffered; nothing to deliver yet.
    none,
};

pub const MessageError = error{
    MessageTooBig,
    InvalidUtf8,
    /// Continuation without a started message, or a new message mid-fragmentation.
    BadFragmentation,
    InvalidClosePayload,
    OutOfMemory,
};

/// Joins frames into messages. Feed each complete, unmasked frame payload.
pub const Assembler = struct {
    allocator: std.mem.Allocator,
    max_message_bytes: usize,
    buffer: std.ArrayList(u8) = .empty,
    kind: ?MessageKind = null,

    pub fn init(allocator: std.mem.Allocator, max_message_bytes: usize) Assembler {
        return .{ .allocator = allocator, .max_message_bytes = max_message_bytes };
    }

    pub fn deinit(self: *Assembler) void {
        self.buffer.deinit(self.allocator);
    }

    pub fn feedFrame(self: *Assembler, header: FrameHeader, payload: []const u8) MessageError!Event {
        switch (header.opcode) {
            .ping => return .{ .ping = payload },
            .pong => return .{ .pong = payload },
            .close => return .{ .close = try parseClose(payload) },
            .text, .binary => {
                if (self.kind != null) return error.BadFragmentation;
                const kind: MessageKind = if (header.opcode == .text) .text else .binary;
                if (header.fin) {
                    if (payload.len > self.max_message_bytes) return error.MessageTooBig;
                    if (kind == .text and !std.unicode.utf8ValidateSlice(payload)) return error.InvalidUtf8;
                    return .{ .message = .{ .kind = kind, .data = payload } };
                }
                self.buffer.clearRetainingCapacity();
                self.kind = kind;
                try self.append(payload);
                return .none;
            },
            .continuation => {
                const kind = self.kind orelse return error.BadFragmentation;
                try self.append(payload);
                if (!header.fin) return .none;
                self.kind = null;
                if (kind == .text and !std.unicode.utf8ValidateSlice(self.buffer.items)) return error.InvalidUtf8;
                return .{ .message = .{ .kind = kind, .data = self.buffer.items } };
            },
            _ => return error.BadFragmentation,
        }
    }

    fn append(self: *Assembler, payload: []const u8) MessageError!void {
        if (self.buffer.items.len + payload.len > self.max_message_bytes) return error.MessageTooBig;
        try self.buffer.appendSlice(self.allocator, payload);
    }
};

// ------------------------------------------------------------ tests

const testing = std.testing;

test "accept key matches RFC 6455 §1.3" {
    try testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &acceptKey("dGhlIHNhbXBsZSBub25jZQ=="));
}

test "upgrade validation" {
    const ok: UpgradeRequest = .{
        .is_get = true,
        .upgrade = "WebSocket",
        .connection = "keep-alive, Upgrade",
        .version = "13",
        .key = " dGhlIHNhbXBsZSBub25jZQ== ",
    };
    try testing.expectEqualStrings("dGhlIHNhbXBsZSBub25jZQ==", try validateUpgrade(ok));
    var r = ok;
    r.is_get = false;
    try testing.expectError(error.NotGet, validateUpgrade(r));
    r = ok;
    r.upgrade = "h2c";
    try testing.expectError(error.MissingUpgrade, validateUpgrade(r));
    r = ok;
    r.connection = "keep-alive";
    try testing.expectError(error.MissingConnectionUpgrade, validateUpgrade(r));
    r = ok;
    r.version = "8";
    try testing.expectError(error.UnsupportedVersion, validateUpgrade(r));
    r = ok;
    r.key = "short";
    try testing.expectError(error.InvalidKey, validateUpgrade(r));
    r = ok;
    r.key = "dGhlIHNhbXBsZSBub25jZQ=!";
    try testing.expectError(error.InvalidKey, validateUpgrade(r));

    var buffer: [160]u8 = undefined;
    const head = try writeUpgradeResponse(&buffer, "dGhlIHNhbXBsZSBub25jZQ==");
    try testing.expect(std.mem.indexOf(u8, head, "sec-websocket-accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n") != null);
}

test "RFC 6455 §5.7 masked text frame" {
    var frame = [_]u8{ 0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58 };
    const h = (try parseHeader(&frame, 1 << 20)).?;
    try testing.expect(h.fin);
    try testing.expectEqual(Opcode.text, h.opcode);
    try testing.expectEqual(@as(u64, 5), h.payload_len);
    try testing.expectEqual(@as(usize, 6), h.header_len);
    const payload = frame[h.header_len..];
    unmask(payload[0..2], h.mask, 0);
    unmask(payload[2..], h.mask, 2); // resumable
    try testing.expectEqualStrings("Hello", payload);
}

test "headers need more bytes, and extended lengths" {
    try testing.expectEqual(@as(?FrameHeader, null), try parseHeader(&.{0x82}, 1 << 20));
    try testing.expectEqual(@as(?FrameHeader, null), try parseHeader(&.{ 0x82, 0xFE, 0x01 }, 1 << 20));
    const h16 = (try parseHeader(&.{ 0x82, 0xFE, 0x01, 0x00, 1, 2, 3, 4 }, 1 << 20)).?;
    try testing.expectEqual(@as(u64, 256), h16.payload_len);
    try testing.expectEqual(@as(usize, 8), h16.header_len);
    const h64 = (try parseHeader(&.{ 0x82, 0xFF, 0, 0, 0, 0, 0, 1, 0, 0, 1, 2, 3, 4 }, 1 << 20)).?;
    try testing.expectEqual(@as(u64, 65536), h64.payload_len);
    try testing.expectError(error.FrameTooBig, parseHeader(&.{ 0x82, 0xFF, 0, 0, 0, 0, 0, 1, 0, 0, 1, 2, 3, 4 }, 1000));
}

test "invalid frames are refused" {
    try testing.expectError(error.UnmaskedClientFrame, parseHeader(&.{ 0x81, 0x05 }, 100));
    try testing.expectError(error.ReservedBits, parseHeader(&.{ 0xC1, 0x80 }, 100));
    try testing.expectError(error.UnknownOpcode, parseHeader(&.{ 0x83, 0x80 }, 100));
    try testing.expectError(error.BadControlFrame, parseHeader(&.{ 0x09, 0x80 }, 100)); // fragmented ping
    try testing.expectError(error.BadControlFrame, parseHeader(&.{ 0x89, 0xFE, 0x00, 0x7E }, 1000)); // 126-byte ping
    try testing.expectError(error.BadLength, parseHeader(&.{ 0x82, 0xFE, 0x00, 0x05 }, 100)); // non-minimal
    try testing.expectError(error.BadLength, parseHeader(&.{ 0x82, 0xFF, 0x80, 0, 0, 0, 0, 0, 0, 0 }, 1 << 62));
    try testing.expectEqual(CloseCode.message_too_big, closeCodeFor(error.FrameTooBig));
    try testing.expectEqual(CloseCode.protocol_error, closeCodeFor(error.ReservedBits));
    try testing.expectEqual(CloseCode.invalid_payload, closeCodeFor(error.InvalidUtf8));
}

test "server headers" {
    var buffer: [10]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 0x81, 5 }, writeHeader(&buffer, .text, true, 5));
    try testing.expectEqualSlices(u8, &.{ 0x02, 126, 0x01, 0x00 }, writeHeader(&buffer, .binary, false, 256));
    try testing.expectEqualSlices(u8, &.{ 0x82, 127, 0, 0, 0, 0, 0, 1, 0, 0 }, writeHeader(&buffer, .binary, true, 65536));
}

test "close payloads" {
    var buffer: [125]u8 = undefined;
    const p = closePayload(&buffer, 1000, "bye");
    try testing.expectEqualSlices(u8, &.{ 0x03, 0xE8, 'b', 'y', 'e' }, p);
    const c = try parseClose(p);
    try testing.expectEqual(@as(?u16, 1000), c.code);
    try testing.expectEqualStrings("bye", c.reason);
    try testing.expectEqual(@as(?u16, null), (try parseClose("")).code);
    try testing.expectError(error.InvalidClosePayload, parseClose(&.{0x03}));
    try testing.expectError(error.InvalidClosePayload, parseClose(&.{ 0x03, 0xED })); // 1005 not on the wire
    try testing.expectError(error.InvalidClosePayload, parseClose(&.{ 0x03, 0xE8, 0xFF }));
    // A long reason is cut on a character boundary.
    const long = "é" ** 80; // 160 bytes
    const cut = closePayload(&buffer, 1000, long);
    try testing.expect(cut.len <= 125);
    try testing.expect(std.unicode.utf8ValidateSlice(cut[2..]));
}

test "assembler joins fragments and interleaves control frames" {
    var a = Assembler.init(testing.allocator, 16);
    defer a.deinit();
    const frag = FrameHeader{ .fin = false, .opcode = .text, .masked = true, .mask = .{ 0, 0, 0, 0 }, .payload_len = 0, .header_len = 0 };
    var h = frag;
    try testing.expectEqual(Event.none, try a.feedFrame(h, "Hel"));
    h.opcode = .ping;
    h.fin = true;
    try testing.expectEqualStrings("p", (try a.feedFrame(h, "p")).ping);
    h.opcode = .continuation;
    const done = try a.feedFrame(h, "lo");
    try testing.expectEqualStrings("Hello", done.message.data);
    try testing.expectEqual(MessageKind.text, done.message.kind);
    // continuation with nothing started
    try testing.expectError(error.BadFragmentation, a.feedFrame(h, "x"));
    // new data frame mid-message
    h = frag;
    _ = try a.feedFrame(h, "a");
    try testing.expectError(error.BadFragmentation, a.feedFrame(h, "b"));
}

test "assembler limits and UTF-8" {
    var a = Assembler.init(testing.allocator, 4);
    defer a.deinit();
    var h = FrameHeader{ .fin = true, .opcode = .text, .masked = true, .mask = .{ 0, 0, 0, 0 }, .payload_len = 0, .header_len = 0 };
    try testing.expectError(error.MessageTooBig, a.feedFrame(h, "12345"));
    try testing.expectError(error.InvalidUtf8, a.feedFrame(h, &.{ 0xC3, 0x28 }));
    h.opcode = .binary;
    try testing.expectEqualSlices(u8, &.{ 0xC3, 0x28 }, (try a.feedFrame(h, &.{ 0xC3, 0x28 })).message.data);
    // UTF-8 split across fragments is fine; checked on the whole message
    var b = Assembler.init(testing.allocator, 16);
    defer b.deinit();
    h.opcode = .text;
    h.fin = false;
    _ = try b.feedFrame(h, &.{0xC3});
    h.opcode = .continuation;
    h.fin = true;
    try testing.expectEqualStrings("é", (try b.feedFrame(h, &.{0xA9})).message.data);
}

test "client role: server frames are unmasked, masked ones refused" {
    const h = (try parseFrameHeader(&.{ 0x81, 0x05 }, 100, .client)).?;
    try testing.expect(!h.masked);
    try testing.expectEqual(@as(usize, 2), h.header_len);
    try testing.expectEqual(@as(u64, 5), h.payload_len);
    try testing.expectError(error.MaskedServerFrame, parseFrameHeader(&.{ 0x81, 0x85, 1, 2, 3, 4 }, 100, .client));
    try testing.expectError(error.UnmaskedClientFrame, parseFrameHeader(&.{ 0x81, 0x05 }, 100, .server));
    try testing.expectEqual(CloseCode.protocol_error, closeCodeFor(error.MaskedServerFrame));
    const h16 = (try parseFrameHeader(&.{ 0x82, 0x7E, 0x01, 0x00 }, 1000, .client)).?;
    try testing.expectEqual(@as(u64, 256), h16.payload_len);
    try testing.expectEqual(@as(usize, 4), h16.header_len);
}

test "client frames round-trip through the server parser" {
    var buffer: [14]u8 = undefined;
    const mask = [4]u8{ 0x37, 0xfa, 0x21, 0x3d };
    const head = writeMaskedHeader(&buffer, .text, true, 5, mask);
    try testing.expectEqualSlices(u8, &.{ 0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d }, head);
    var frame: [11]u8 = undefined;
    @memcpy(frame[0..6], head);
    @memcpy(frame[6..], "Hello");
    unmask(frame[6..], mask, 0); // masking and unmasking are the same XOR
    try testing.expectEqualSlices(u8, &.{ 0x7f, 0x9f, 0x4d, 0x51, 0x58 }, frame[6..]); // RFC 6455 §5.7
    const h = (try parseHeader(&frame, 100)).?;
    unmask(frame[h.header_len..], h.mask, 0);
    try testing.expectEqualStrings("Hello", frame[h.header_len..]);
    try testing.expectEqual(@as(usize, 8), writeMaskedHeader(&buffer, .binary, true, 300, mask).len);
    try testing.expectEqual(@as(usize, 14), writeMaskedHeader(&buffer, .binary, true, 70000, mask).len);
}

test "client handshake: request and response checks" {
    var buffer: [512]u8 = undefined;
    const request = try writeUpgradeRequest(&buffer, "example.com:80", "/chat?x=1", "dGhlIHNhbXBsZSBub25jZQ==", "x-token: abc\r\n");
    try testing.expect(std.mem.startsWith(u8, request, "GET /chat?x=1 HTTP/1.1\r\nhost: example.com:80\r\n"));
    try testing.expect(std.mem.indexOf(u8, request, "sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n") != null);
    try testing.expect(std.mem.endsWith(u8, request, "x-token: abc\r\n\r\n"));

    const key = "dGhlIHNhbXBsZSBub25jZQ==";
    var status: u16 = 0;
    const good = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n";
    try testing.expectEqual(@as(?usize, good.len), findHeadEnd(good ++ "\x81\x00"));
    try testing.expectEqual(@as(?usize, null), findHeadEnd(good[0 .. good.len - 1]));
    try validateUpgradeResponse(good, key, &status);
    try testing.expectEqual(@as(u16, 101), status);
    try testing.expectError(error.UpgradeRefused, validateUpgradeResponse("HTTP/1.1 503 Service Unavailable\r\n\r\n", key, &status));
    try testing.expectEqual(@as(u16, 503), status);
    try testing.expectError(error.BadAcceptKey, validateUpgradeResponse("HTTP/1.1 101 x\r\nupgrade: websocket\r\nconnection: upgrade\r\nsec-websocket-accept: nope\r\n\r\n", key, &status));
    try testing.expectError(error.MissingUpgrade, validateUpgradeResponse("HTTP/1.1 101 x\r\nconnection: upgrade\r\n\r\n", key, &status));
    try testing.expectError(error.UnexpectedExtension, validateUpgradeResponse("HTTP/1.1 101 x\r\nupgrade: websocket\r\nconnection: upgrade\r\nsec-websocket-accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\nsec-websocket-extensions: permessage-deflate\r\n\r\n", key, &status));
    try testing.expectError(error.BadResponse, validateUpgradeResponse("SSH-2.0\r\n\r\n", key, &status));
}
