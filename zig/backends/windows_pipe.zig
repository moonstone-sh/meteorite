//! fast_http's local listener on Windows (docs/unix-socket.md, "Windows"): a
//! named pipe in place of the Unix-domain socket.
//!
//! Why a pipe and not AF_UNIX: Windows' AF_UNIX (Windows 10 1803+) has no
//! SO_PEERCRED, and Zig drives its sockets through AFD directly, where the
//! Winsock peer-pid ioctl is not available. A named pipe gives the client's
//! identity from the kernel (ImpersonateNamedPipeClient: the client's token,
//! hence its user SID; GetNamedPipeClientProcessId: its pid), a DACL that
//! lets only the server's user open it, and FILE_FLAG_FIRST_PIPE_INSTANCE,
//! which refuses a second server on the same name.
//!
//! How it plugs into the server: the HTTP code reads and writes sockets
//! (requests, WebSockets, SSE, streams, the accept loop's poll), so each pipe
//! client is relayed to a socket of the server's own. The server listens on
//! an extra loopback port (`relay`) next to TCP and polls it like the Unix
//! socket listener. For every pipe client a thread identifies the client,
//! connects to `relay`, writes a preamble (a per-process random secret and
//! the client's identity) and then copies bytes both ways (a second thread
//! does pipe <- socket). fast_http reads the preamble before the first
//! request (`decodeHeader`); a connection to `relay` without the secret is
//! closed unanswered, so nothing else on the machine can pass for a pipe
//! client. Costs: two threads and one copy per local connection, which suits
//! a local API (a desktop app, a CLI), not a high-volume front end.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const unix_listen = @import("unix_listen.zig");

pub const supported = builtin.os.tag == .windows;

/// `\\.\pipe\` and a name: the pipe paths the listener accepts.
pub const pipe_prefix = "\\\\.\\pipe\\";
/// Windows limits a pipe path to 256 characters.
pub const max_path_len = 256;

pub fn validatePath(path: []const u8) !void {
    if (path.len == 0) return error.EmptySocketPath;
    if (path.len <= pipe_prefix.len or !std.ascii.startsWithIgnoreCase(path, pipe_prefix)) return error.NotAPipePath;
    if (path.len > max_path_len) return error.NameTooLong;
    const name = path[pipe_prefix.len..];
    if (std.mem.indexOfScalar(u8, name, '\\') != null or std.mem.indexOfScalar(u8, name, 0) != null) return error.InvalidSocketPath;
}

/// Whether `mode` lets other users connect: any "other" permission bit. The
/// owner bits map to the server's user, the group bits to nothing (Windows
/// has no file group to match): "0600" and "0660" are both owner-only.
pub fn othersAllowed(mode: []const u8) !bool {
    return (try unix_listen.parseMode(mode)) & 0o007 != 0;
}

/// The pipe's security descriptor: a protected DACL that grants the owner
/// (the server's user) full access and, when `others` is set, read/write to
/// Authenticated Users without FILE_CREATE_PIPE_INSTANCE (0x12019b), so no
/// one else can create instances of the pipe.
pub fn sddl(buf: []u8, owner_sid: []const u8, others: bool) ![:0]const u8 {
    return std.fmt.bufPrintZ(buf, "D:P(A;;GA;;;{s}){s}", .{ owner_sid, if (others) "(A;;0x12019b;;;AU)" else "" });
}

/// Who a pipe client is.
pub const Identity = struct {
    pid: ?u32 = null,
    same_user: bool = false,
    sid_storage: [sid_capacity]u8 = undefined,
    sid_len: u8 = 0,

    pub fn sid(self: *const Identity) []const u8 {
        return self.sid_storage[0..self.sid_len];
    }
};
/// A SID string is at most "S-1-" + 15 digits + 15 x ("-" + 10 digits).
pub const sid_capacity = 192;

// --- The preamble a relay connection starts with ---------------------------
//
// magic(4) secret(32) flags(1) pid(4, little endian) sid_len(1) sid(sid_len)

pub const secret_len = 32;
const magic = "MTPL";
pub const header_len = magic.len + secret_len + 1 + 4 + 1;
pub const preamble_max = header_len + sid_capacity;
const flag_same_user: u8 = 1;
const flag_pid: u8 = 2;

/// The secret preambles carry: random, set once by `listen`, never sent
/// outside this process.
pub var secret: [secret_len]u8 = undefined;

pub fn encodePreamble(out: *[preamble_max]u8, key: *const [secret_len]u8, identity: *const Identity) []const u8 {
    @memcpy(out[0..magic.len], magic);
    @memcpy(out[magic.len..][0..secret_len], key);
    var flags: u8 = 0;
    if (identity.same_user) flags |= flag_same_user;
    if (identity.pid != null) flags |= flag_pid;
    out[magic.len + secret_len] = flags;
    std.mem.writeInt(u32, out[magic.len + secret_len + 1 ..][0..4], identity.pid orelse 0, .little);
    out[header_len - 1] = identity.sid_len;
    @memcpy(out[header_len..][0..identity.sid_len], identity.sid());
    return out[0 .. header_len + identity.sid_len];
}

pub const Header = struct {
    pid: ?u32,
    same_user: bool,
    sid_len: u8,
};

/// The fixed part of a preamble, or null when it does not carry `key` (the
/// connection did not come from this process's pipe listener).
pub fn decodeHeader(bytes: *const [header_len]u8, key: *const [secret_len]u8) ?Header {
    const magic_ok = std.mem.eql(u8, bytes[0..magic.len], magic);
    const secret_ok = std.crypto.timing_safe.eql([secret_len]u8, bytes[magic.len..][0..secret_len].*, key.*);
    if (!magic_ok or !secret_ok) return null;
    const flags = bytes[magic.len + secret_len];
    const sid_len = bytes[header_len - 1];
    if (sid_len > sid_capacity) return null;
    return .{
        .pid = if (flags & flag_pid != 0) std.mem.readInt(u32, bytes[magic.len + secret_len + 1 ..][0..4], .little) else null,
        .same_user = flags & flag_same_user != 0,
        .sid_len = sid_len,
    };
}

// --- The listener (Windows) -------------------------------------------------

pub const Options = struct {
    path: []const u8,
    /// Octal permission bits; see `othersAllowed`.
    mode: []const u8 = "0600",
};

pub const Listener = if (supported) WindowsListener else struct {
    relay: Io.net.Server,
    pub fn close(_: *@This()) void {}
};

pub fn listen(io: Io, options: Options) !*Listener {
    if (comptime supported) return WindowsListener.open(io, options) else return error.UnixSocketUnsupported;
}

const win = struct {
    const windows = std.os.windows;
    const HANDLE = windows.HANDLE;
    const OVERLAPPED = extern struct {
        Internal: usize = 0,
        InternalHigh: usize = 0,
        Offset: u32 = 0,
        OffsetHigh: u32 = 0,
        hEvent: ?HANDLE = null,
    };
    const PIPE_ACCESS_DUPLEX: u32 = 0x3;
    const FILE_FLAG_OVERLAPPED: u32 = 0x40000000;
    const FILE_FLAG_FIRST_PIPE_INSTANCE: u32 = 0x00080000;
    const PIPE_REJECT_REMOTE_CLIENTS: u32 = 0x8;
    const PIPE_UNLIMITED_INSTANCES: u32 = 255;
    const INFINITE: u32 = 0xFFFFFFFF;
    const WAIT_OBJECT_0: u32 = 0;
    const TOKEN_QUERY: u32 = 0x0008;
    const TokenUser: u32 = 1;
    const SDDL_REVISION_1: u32 = 1;
    const GENERIC_READ: u32 = 0x80000000;
    const GENERIC_WRITE: u32 = 0x40000000;
    const OPEN_EXISTING: u32 = 3;

    extern "kernel32" fn CreateNamedPipeW(name: [*:0]const u16, open_mode: u32, pipe_mode: u32, max_instances: u32, out_size: u32, in_size: u32, default_timeout: u32, attributes: ?*windows.SECURITY_ATTRIBUTES) callconv(.winapi) HANDLE;
    extern "kernel32" fn ConnectNamedPipe(pipe: HANDLE, overlapped: ?*OVERLAPPED) callconv(.winapi) c_int;
    extern "kernel32" fn GetNamedPipeClientProcessId(pipe: HANDLE, pid: *u32) callconv(.winapi) c_int;
    extern "kernel32" fn ReadFile(file: HANDLE, buffer: [*]u8, len: u32, read: ?*u32, overlapped: ?*OVERLAPPED) callconv(.winapi) c_int;
    extern "kernel32" fn WriteFile(file: HANDLE, buffer: [*]const u8, len: u32, written: ?*u32, overlapped: ?*OVERLAPPED) callconv(.winapi) c_int;
    extern "kernel32" fn GetOverlappedResult(file: HANDLE, overlapped: *OVERLAPPED, transferred: *u32, wait: c_int) callconv(.winapi) c_int;
    extern "kernel32" fn CancelIoEx(file: HANDLE, overlapped: ?*OVERLAPPED) callconv(.winapi) c_int;
    extern "kernel32" fn CreateEventW(attributes: ?*windows.SECURITY_ATTRIBUTES, manual_reset: c_int, initial_state: c_int, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn SetEvent(event: HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn WaitForMultipleObjects(count: u32, handles: [*]const HANDLE, wait_all: c_int, ms: u32) callconv(.winapi) u32;
    // Same declaration as zig/server/dev_events.zig.
    extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?windows.HANDLE) callconv(.winapi) windows.HANDLE;
    extern "kernel32" fn LocalFree(memory: ?*anyopaque) callconv(.winapi) ?*anyopaque;
    extern "advapi32" fn ImpersonateNamedPipeClient(pipe: HANDLE) callconv(.winapi) c_int;
    extern "advapi32" fn RevertToSelf() callconv(.winapi) c_int;
    extern "advapi32" fn OpenThreadToken(thread: HANDLE, access: u32, open_as_self: c_int, token: *HANDLE) callconv(.winapi) c_int;
    extern "advapi32" fn OpenProcessToken(process: HANDLE, access: u32, token: *HANDLE) callconv(.winapi) c_int;
    extern "advapi32" fn GetTokenInformation(token: HANDLE, class: u32, info: ?*anyopaque, len: u32, returned: *u32) callconv(.winapi) c_int;
    extern "advapi32" fn ConvertSidToStringSidA(sid: *anyopaque, text: *?[*:0]u8) callconv(.winapi) c_int;
    extern "advapi32" fn EqualSid(a: *anyopaque, b: *anyopaque) callconv(.winapi) c_int;
    extern "advapi32" fn ConvertStringSecurityDescriptorToSecurityDescriptorA(text: [*:0]const u8, revision: u32, descriptor: *?*anyopaque, size: ?*u32) callconv(.winapi) c_int;

    /// TOKEN_USER: a SID_AND_ATTRIBUTES whose first field is the SID pointer.
    const token_user_capacity = 256;
    const TokenUserBuffer = [token_user_capacity]u8;

    fn tokenUser(token: HANDLE, out: *align(@alignOf(usize)) TokenUserBuffer) ?*anyopaque {
        var len: u32 = 0;
        if (GetTokenInformation(token, TokenUser, out, out.len, &len) == 0) return null;
        return @as(*const *anyopaque, @ptrCast(out)).*;
    }

    fn sidString(sid: *anyopaque, out: []u8) ?[]u8 {
        var text: ?[*:0]u8 = null;
        if (ConvertSidToStringSidA(sid, &text) == 0) return null;
        defer _ = LocalFree(text);
        const value = std.mem.span(text.?);
        if (value.len > out.len) return null;
        @memcpy(out[0..value.len], value);
        return out[0..value.len];
    }

    fn event() !HANDLE {
        return CreateEventW(null, 1, 0, null) orelse error.SystemResources;
    }

    /// Waits for an overlapped operation; when `cancel` is signalled first,
    /// cancels it. Returns the bytes transferred, 0 at the end of the pipe
    /// (client gone, or cancelled).
    fn finish(file: HANDLE, overlapped: *OVERLAPPED, cancel: ?HANDLE) !usize {
        if (cancel) |stop| {
            const handles = [2]HANDLE{ overlapped.hEvent.?, stop };
            if (WaitForMultipleObjects(2, &handles, 0, INFINITE) != WAIT_OBJECT_0) _ = CancelIoEx(file, overlapped);
        }
        var transferred: u32 = 0;
        if (GetOverlappedResult(file, overlapped, &transferred, 1) == 0) return switch (windows.GetLastError()) {
            .BROKEN_PIPE, .PIPE_NOT_CONNECTED, .NO_DATA, .OPERATION_ABORTED => 0,
            else => error.PipeIoFailed,
        };
        return transferred;
    }

    fn read(pipe: HANDLE, buffer: []u8, event_handle: HANDLE, cancel: ?HANDLE) !usize {
        var overlapped: OVERLAPPED = .{ .hEvent = event_handle };
        if (ReadFile(pipe, buffer.ptr, @intCast(@min(buffer.len, std.math.maxInt(u32))), null, &overlapped) == 0) {
            switch (windows.GetLastError()) {
                .IO_PENDING => {},
                .BROKEN_PIPE, .PIPE_NOT_CONNECTED, .NO_DATA => return 0,
                else => return error.PipeIoFailed,
            }
        }
        return finish(pipe, &overlapped, cancel);
    }

    fn writeAll(pipe: HANDLE, bytes: []const u8, event_handle: HANDLE) !void {
        var rest = bytes;
        while (rest.len > 0) {
            var overlapped: OVERLAPPED = .{ .hEvent = event_handle };
            const chunk: u32 = @intCast(@min(rest.len, 1 << 20));
            if (WriteFile(pipe, rest.ptr, chunk, null, &overlapped) == 0 and windows.GetLastError() != .IO_PENDING) return error.PipeIoFailed;
            const written = try finish(pipe, &overlapped, null);
            if (written == 0) return error.PipeIoFailed;
            rest = rest[written..];
        }
    }
};

const WindowsListener = struct {
    io: Io,
    /// The pipe path, UTF-16 and NUL-terminated.
    name: [:0]u16,
    attributes: std.os.windows.SECURITY_ATTRIBUTES,
    descriptor: ?*anyopaque,
    own_user: win.TokenUserBuffer align(@alignOf(usize)) = undefined,
    own_sid: *anyopaque = undefined,
    others_allowed: bool,
    /// The loopback listener pipe clients are relayed to; the accept loop
    /// polls it in place of a Unix socket.
    relay: Io.net.Server = undefined,
    /// `relay`'s address (connection threads read it after `close` may have
    /// released `relay`).
    relay_address: Io.net.IpAddress = undefined,
    /// The pipe instance waiting for the next client.
    pending: win.HANDLE = undefined,
    stop: win.HANDLE = undefined,
    stopping: std.atomic.Value(bool) = .init(false),

    const allocator = std.heap.smp_allocator;

    fn open(io: Io, options: Options) !*WindowsListener {
        try validatePath(options.path);
        const others = try othersAllowed(options.mode);
        const self = try allocator.create(WindowsListener);
        errdefer allocator.destroy(self);
        self.* = .{ .io = io, .name = undefined, .attributes = undefined, .descriptor = null, .others_allowed = others };
        self.name = try std.unicode.utf8ToUtf16LeAllocZ(allocator, options.path);
        errdefer allocator.free(self.name);

        // The server's own user: the pipe's only trustee by default, and
        // what `same_user` compares clients with.
        var process_token: win.HANDLE = undefined;
        if (win.OpenProcessToken(std.os.windows.GetCurrentProcess(), win.TOKEN_QUERY, &process_token) == 0) return error.AccessDenied;
        defer std.os.windows.CloseHandle(process_token);
        self.own_sid = win.tokenUser(process_token, &self.own_user) orelse return error.AccessDenied;
        var sid_buf: [sid_capacity]u8 = undefined;
        const own_sid_text = win.sidString(self.own_sid, &sid_buf) orelse return error.AccessDenied;
        var sddl_buf: [sid_capacity + 64]u8 = undefined;
        const descriptor_text = try sddl(&sddl_buf, own_sid_text, others);
        if (win.ConvertStringSecurityDescriptorToSecurityDescriptorA(descriptor_text.ptr, win.SDDL_REVISION_1, &self.descriptor, null) == 0) return error.InvalidSocketMode;
        errdefer _ = win.LocalFree(self.descriptor);
        self.attributes = .{ .nLength = @sizeOf(std.os.windows.SECURITY_ATTRIBUTES), .lpSecurityDescriptor = self.descriptor, .bInheritHandle = .FALSE };

        // The first instance claims the name: another server on it (or
        // anything else that created it first) makes this fail.
        self.pending = try self.instance(true);
        errdefer std.os.windows.CloseHandle(self.pending);

        try io.randomSecure(&secret);
        const loopback = Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
        self.relay = try loopback.listen(io, .{});
        errdefer self.relay.deinit(io);
        self.relay_address = self.relay.socket.address;
        self.stop = try win.event();
        errdefer std.os.windows.CloseHandle(self.stop);

        const thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
        thread.detach();
        return self;
    }

    fn instance(self: *WindowsListener, first: bool) !win.HANDLE {
        const open_mode = win.PIPE_ACCESS_DUPLEX | win.FILE_FLAG_OVERLAPPED | (if (first) win.FILE_FLAG_FIRST_PIPE_INSTANCE else 0);
        const handle = win.CreateNamedPipeW(self.name.ptr, open_mode, win.PIPE_REJECT_REMOTE_CLIENTS, win.PIPE_UNLIMITED_INSTANCES, 64 * 1024, 64 * 1024, 0, &self.attributes);
        if (handle == std.os.windows.INVALID_HANDLE_VALUE) return switch (std.os.windows.GetLastError()) {
            .ACCESS_DENIED, .PIPE_BUSY => error.AddressInUse,
            .INVALID_NAME, .BAD_PATHNAME => error.InvalidSocketPath,
            else => error.PipeCreateFailed,
        };
        return handle;
    }

    /// Stops accepting pipe clients and closes the relay listener. The
    /// listener stays allocated: connection threads may still hold it while
    /// the process exits.
    pub fn close(self: *WindowsListener) void {
        if (self.stopping.swap(true, .acq_rel)) return;
        _ = win.SetEvent(self.stop);
        self.relay.deinit(self.io);
    }

    fn acceptLoop(self: *WindowsListener) void {
        const connected_event = win.event() catch return;
        defer std.os.windows.CloseHandle(connected_event);
        while (!self.stopping.load(.acquire)) {
            const pipe = self.pending;
            var overlapped: win.OVERLAPPED = .{ .hEvent = connected_event };
            var connected = win.ConnectNamedPipe(pipe, &overlapped) != 0;
            if (!connected) switch (std.os.windows.GetLastError()) {
                .PIPE_CONNECTED => connected = true,
                .IO_PENDING => {
                    const handles = [2]win.HANDLE{ connected_event, self.stop };
                    if (win.WaitForMultipleObjects(2, &handles, 0, win.INFINITE) != win.WAIT_OBJECT_0) {
                        _ = win.CancelIoEx(pipe, &overlapped);
                        var ignored: u32 = 0;
                        _ = win.GetOverlappedResult(pipe, &overlapped, &ignored, 1);
                        std.os.windows.CloseHandle(pipe);
                        return;
                    }
                    var ignored: u32 = 0;
                    connected = win.GetOverlappedResult(pipe, &overlapped, &ignored, 0) != 0;
                },
                else => {},
            };
            // The next instance first, so new clients find one while this
            // one is served.
            while (true) {
                self.pending = self.instance(false) catch {
                    if (self.stopping.load(.acquire)) {
                        std.os.windows.CloseHandle(pipe);
                        return;
                    }
                    self.io.sleep(.{ .nanoseconds = 100 * std.time.ns_per_ms }, .real) catch {};
                    continue;
                };
                break;
            }
            if (connected) Connection.start(self, pipe) else std.os.windows.CloseHandle(pipe);
        }
        std.os.windows.CloseHandle(self.pending);
    }
};

const forbidden_response = "HTTP/1.1 403 Forbidden\r\ncontent-type: text/plain; charset=utf-8\r\ncontent-length: 35\r\nconnection: close\r\n\r\nlocal clients of the same user only";

/// One pipe client relayed to the server: this thread copies pipe -> socket,
/// a second one socket -> pipe. The last of the two to finish closes both.
const Connection = struct {
    listener: *WindowsListener,
    pipe: win.HANDLE,
    stream: Io.net.Stream = undefined,
    read_event: win.HANDLE,
    write_event: win.HANDLE,
    /// Set when the server side ended: stop reading the pipe.
    done: win.HANDLE,
    refs: std.atomic.Value(u8) = .init(2),
    buffer: [16384]u8 = undefined,

    const allocator = std.heap.smp_allocator;

    fn start(listener: *WindowsListener, pipe: win.HANDLE) void {
        const conn = allocator.create(Connection) catch return std.os.windows.CloseHandle(pipe);
        conn.* = .{ .listener = listener, .pipe = pipe, .read_event = undefined, .write_event = undefined, .done = undefined };
        conn.read_event = win.event() catch return conn.abandonAt(0);
        conn.write_event = win.event() catch return conn.abandonAt(1);
        conn.done = win.event() catch return conn.abandonAt(2);
        const thread = std.Thread.spawn(.{}, toServer, .{conn}) catch return conn.abandon();
        thread.detach();
    }

    /// Frees a connection that never reached the relay (`events` of its
    /// events were created).
    fn abandonAt(conn: *Connection, events: u2) void {
        if (events > 0) std.os.windows.CloseHandle(conn.read_event);
        if (events > 1) std.os.windows.CloseHandle(conn.write_event);
        if (events > 2) std.os.windows.CloseHandle(conn.done);
        std.os.windows.CloseHandle(conn.pipe);
        allocator.destroy(conn);
    }

    fn abandon(conn: *Connection) void {
        conn.abandonAt(3);
    }

    fn release(conn: *Connection) void {
        if (conn.refs.fetchSub(1, .acq_rel) != 1) return;
        conn.stream.close(conn.listener.io);
        // Data already written stays readable by the client after this.
        conn.abandon();
    }

    /// Who the client is: its token's user (impersonation needs a first
    /// read, which the caller has done) and its pid.
    fn identify(conn: *Connection) ?Identity {
        var identity: Identity = .{};
        var pid: u32 = 0;
        if (win.GetNamedPipeClientProcessId(conn.pipe, &pid) != 0) identity.pid = pid;
        if (win.ImpersonateNamedPipeClient(conn.pipe) == 0) return null;
        var token: win.HANDLE = undefined;
        const opened = win.OpenThreadToken(std.os.windows.GetCurrentThread(), win.TOKEN_QUERY, 1, &token) != 0;
        // Never go on running as the client.
        if (win.RevertToSelf() == 0) @panic("meteorite: RevertToSelf failed after reading a pipe client's token");
        if (!opened) return null;
        defer std.os.windows.CloseHandle(token);
        var user: win.TokenUserBuffer align(@alignOf(usize)) = undefined;
        const sid = win.tokenUser(token, &user) orelse return null;
        identity.same_user = win.EqualSid(sid, conn.listener.own_sid) != 0;
        const text = win.sidString(sid, &identity.sid_storage) orelse return null;
        identity.sid_len = @intCast(text.len);
        return identity;
    }

    fn toServer(conn: *Connection) void {
        const io = conn.listener.io;
        const first = win.read(conn.pipe, &conn.buffer, conn.read_event, null) catch 0;
        if (first == 0) return conn.abandon();
        const identity = conn.identify() orelse return conn.abandon();
        if (!identity.same_user and !conn.listener.others_allowed) {
            win.writeAll(conn.pipe, forbidden_response, conn.write_event) catch {};
            return conn.abandon();
        }
        if (conn.listener.stopping.load(.acquire)) return conn.abandon();
        conn.stream = conn.listener.relay_address.connect(io, .{ .mode = .stream }) catch return conn.abandon();
        var send_buffer: [4096]u8 = undefined;
        var writer = conn.stream.writer(io, &send_buffer);
        var preamble: [preamble_max]u8 = undefined;
        writer.interface.writeAll(encodePreamble(&preamble, &secret, &identity)) catch return conn.closeEarly();
        writer.interface.writeAll(conn.buffer[0..first]) catch return conn.closeEarly();
        writer.interface.flush() catch return conn.closeEarly();
        const thread = std.Thread.spawn(.{}, toClient, .{conn}) catch return conn.closeEarly();
        thread.detach();

        while (true) {
            const n = win.read(conn.pipe, &conn.buffer, conn.read_event, conn.done) catch break;
            if (n == 0) break;
            writer.interface.writeAll(conn.buffer[0..n]) catch break;
            writer.interface.flush() catch break;
        }
        // The client is done sending (or gone): the server reads the end of
        // its request stream and closes when it has answered.
        conn.stream.shutdown(io, .send) catch {};
        conn.release();
    }

    fn closeEarly(conn: *Connection) void {
        conn.stream.close(conn.listener.io);
        conn.abandon();
    }

    fn toClient(conn: *Connection) void {
        const io = conn.listener.io;
        var receive_buffer: [16384]u8 = undefined;
        var reader = conn.stream.reader(io, &receive_buffer);
        while (true) {
            reader.interface.fillMore() catch break;
            const data = reader.interface.buffered();
            if (data.len == 0) continue;
            win.writeAll(conn.pipe, data, conn.write_event) catch {
                // The client went away: make the server's writes fail.
                conn.stream.shutdown(io, .both) catch {};
                break;
            };
            reader.interface.tossBuffered();
        }
        _ = win.SetEvent(conn.done);
        conn.release();
    }
};

test "validatePath wants \\\\.\\pipe\\ and a name without backslashes" {
    try validatePath("\\\\.\\pipe\\modman-node");
    try validatePath("\\\\.\\PIPE\\x");
    try std.testing.expectError(error.NotAPipePath, validatePath("\\\\.\\pipe\\"));
    try std.testing.expectError(error.NotAPipePath, validatePath("/run/user/1000/node.sock"));
    try std.testing.expectError(error.NotAPipePath, validatePath("C:\\node.sock"));
    try std.testing.expectError(error.InvalidSocketPath, validatePath("\\\\.\\pipe\\a\\b"));
    try std.testing.expectError(error.EmptySocketPath, validatePath(""));
    try std.testing.expectError(error.NameTooLong, validatePath("\\\\.\\pipe\\" ++ "a" ** 250));
}

test "othersAllowed reads only the other bits" {
    try std.testing.expect(!try othersAllowed("0600"));
    try std.testing.expect(!try othersAllowed("0660"));
    try std.testing.expect(try othersAllowed("0666"));
    try std.testing.expect(try othersAllowed("604"));
    try std.testing.expectError(error.InvalidSocketMode, othersAllowed("0999"));
}

test "sddl grants the owner, and Authenticated Users only when asked" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("D:P(A;;GA;;;S-1-5-21-1-2-3-1001)", try sddl(&buf, "S-1-5-21-1-2-3-1001", false));
    try std.testing.expectEqualStrings("D:P(A;;GA;;;S-1-5-21-1-2-3-1001)(A;;0x12019b;;;AU)", try sddl(&buf, "S-1-5-21-1-2-3-1001", true));
}

test "a preamble round-trips and needs the secret" {
    var key: [secret_len]u8 = undefined;
    for (&key, 0..) |*b, i| b.* = @intCast(i);
    var identity: Identity = .{ .pid = 4242, .same_user = true };
    const sid = "S-1-5-21-1004336348-1177238915-682003330-512";
    @memcpy(identity.sid_storage[0..sid.len], sid);
    identity.sid_len = sid.len;
    var out: [preamble_max]u8 = undefined;
    const bytes = encodePreamble(&out, &key, &identity);
    try std.testing.expectEqual(header_len + sid.len, bytes.len);
    const header = decodeHeader(bytes[0..header_len], &key).?;
    try std.testing.expectEqual(@as(?u32, 4242), header.pid);
    try std.testing.expect(header.same_user);
    try std.testing.expectEqualStrings(sid, bytes[header_len..][0..header.sid_len]);

    var other = key;
    other[7] ^= 1;
    try std.testing.expectEqual(@as(?Header, null), decodeHeader(bytes[0..header_len], &other));

    const anonymous: Identity = .{};
    const plain = encodePreamble(&out, &key, &anonymous);
    const no_pid = decodeHeader(plain[0..header_len], &key).?;
    try std.testing.expectEqual(@as(?u32, null), no_pid.pid);
    try std.testing.expect(!no_pid.same_user);
    try std.testing.expectEqual(@as(u8, 0), no_pid.sid_len);
}
