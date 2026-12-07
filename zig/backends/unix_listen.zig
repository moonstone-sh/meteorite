//! Listening on a Unix-domain socket safely, shared by the backends that do
//! (`ipc_unixsocket_http`, and `fast_http` alongside TCP): path checks, stale
//! socket replacement, permissions, cleanup, and peer credentials.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const supported = builtin.os.tag != .windows;

/// The connected peer as the kernel reports it.
pub const Credentials = struct {
    uid: ?u32 = null,
    gid: ?u32 = null,
    pid: ?u32 = null,
};
pub const supports_peer_credentials = builtin.os.tag == .linux or builtin.os.tag == .macos;

pub const Options = struct {
    path: []const u8,
    /// Octal permission bits, "0600" or "600".
    mode: []const u8 = "0600",
    /// Replace a socket left behind by a previous run (never any other file).
    unlink_stale: bool = true,
};

pub fn validatePath(socket_path: []const u8) !void {
    if (socket_path.len == 0) return error.EmptySocketPath;
    if (socket_path[0] != '/') return error.RelativeSocketPath;
    if (std.mem.indexOfScalar(u8, socket_path, 0) != null) return error.InvalidSocketPath;
    if (socket_path.len > Io.net.UnixAddress.max_len) return error.NameTooLong;
}

pub fn parseMode(mode: []const u8) !u16 {
    var text = mode;
    if (text.len == 4 and text[0] == '0') text = text[1..];
    if (text.len != 3) return error.InvalidSocketMode;
    return std.fmt.parseInt(u16, text, 8) catch error.InvalidSocketMode;
}

pub fn unlinkStale(io: Io, socket_path: []const u8, enabled: bool) !void {
    const stat = Io.Dir.statFile(Io.Dir.cwd(), io, socket_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    // Anything but a socket is someone's file: never delete it.
    if (stat.kind != .unix_domain_socket) return error.StalePathIsNotSocket;
    if (!enabled) return error.AddressInUse;
    // A socket something still listens on is not stale: another instance
    // owns it.
    if (hasListener(socket_path)) return error.AddressInUse;
    try Io.Dir.deleteFileAbsolute(io, socket_path);
}

/// Whether a listener accepts connections on `socket_path`. Plain libc calls:
/// std's Unix connect reports ECONNREFUSED (the stale case) as unexpected.
fn hasListener(socket_path: []const u8) bool {
    if (!builtin.link_libc) return false;
    const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
    if (fd < 0) return false;
    defer _ = std.c.close(fd);
    var addr: std.c.sockaddr.un = .{ .family = std.c.AF.UNIX, .path = @splat(0) };
    if (socket_path.len >= addr.path.len) return false;
    @memcpy(addr.path[0..socket_path.len], socket_path);
    return std.c.connect(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.un)) == 0;
}

fn chmodPath(socket_path: []const u8, mode: u16) !void {
    if (!builtin.link_libc) return;
    var path_z: [Io.net.UnixAddress.max_len + 1:0]u8 = undefined;
    @memcpy(path_z[0..socket_path.len], socket_path);
    path_z[socket_path.len] = 0;
    if (std.c.chmod(&path_z, @intCast(mode)) != 0) return error.ChmodFailed;
}

/// Binds and listens. The socket is created under a umask that leaves at most
/// `mode`'s bits, so it never exists with looser permissions than asked for,
/// then set to exactly `mode`.
pub fn listen(io: Io, options: Options) !Io.net.Server {
    if (!supported) return error.UnixSocketUnsupported;
    try validatePath(options.path);
    const mode = try parseMode(options.mode);
    try unlinkStale(io, options.path, options.unlink_stale);
    const address = try Io.net.UnixAddress.init(options.path);
    const previous_umask = if (builtin.link_libc) std.c.umask(@intCast(~mode & 0o777)) else 0;
    const result = address.listen(io, .{});
    if (builtin.link_libc) _ = std.c.umask(previous_umask);
    var listening = try result;
    chmodPath(options.path, mode) catch |err| {
        listening.deinit(io);
        Io.Dir.deleteFileAbsolute(io, options.path) catch {};
        return err;
    };
    return listening;
}

/// Closes the listener and removes its socket file.
pub fn close(io: Io, server: *Io.net.Server, socket_path: []const u8) void {
    server.deinit(io);
    Io.Dir.deleteFileAbsolute(io, socket_path) catch {};
}

/// The connected peer's user, group and (Linux) process, or null when the
/// platform cannot tell.
pub fn peerCredentials(stream: Io.net.Stream) ?Credentials {
    if (!supports_peer_credentials or !builtin.link_libc) return null;
    const fd = stream.socket.handle;
    return switch (builtin.os.tag) {
        .linux => linuxPeer(fd),
        .macos => darwinPeer(fd),
        else => null,
    };
}

fn linuxPeer(fd: std.posix.fd_t) ?Credentials {
    const UCred = extern struct {
        pid: std.c.pid_t,
        uid: std.c.uid_t,
        gid: std.c.gid_t,
    };
    var credentials: UCred = undefined;
    var len: std.c.socklen_t = @sizeOf(UCred);
    if (std.c.getsockopt(fd, std.c.SOL.SOCKET, std.c.SO.PEERCRED, &credentials, &len) != 0) return null;
    return .{
        .uid = @intCast(credentials.uid),
        .gid = @intCast(credentials.gid),
        .pid = if (credentials.pid >= 0) @intCast(credentials.pid) else null,
    };
}

extern "c" fn getpeereid(fd: std.c.fd_t, euid: *std.c.uid_t, egid: *std.c.gid_t) c_int;

fn darwinPeer(fd: std.posix.fd_t) ?Credentials {
    var uid: std.c.uid_t = undefined;
    var gid: std.c.gid_t = undefined;
    if (getpeereid(fd, &uid, &gid) != 0) return null;
    return .{ .uid = @intCast(uid), .gid = @intCast(gid), .pid = null };
}

test "parseMode accepts three or four octal digits" {
    try std.testing.expectEqual(@as(u16, 0o600), try parseMode("0600"));
    try std.testing.expectEqual(@as(u16, 0o660), try parseMode("660"));
    try std.testing.expectError(error.InvalidSocketMode, parseMode("0999"));
    try std.testing.expectError(error.InvalidSocketMode, parseMode("06000"));
}

test "validatePath wants an absolute path that fits sockaddr_un" {
    try validatePath("/run/user/1000/x.sock");
    try std.testing.expectError(error.RelativeSocketPath, validatePath("x.sock"));
    try std.testing.expectError(error.EmptySocketPath, validatePath(""));
    const long = "/" ++ "a" ** 200;
    try std.testing.expectError(error.NameTooLong, validatePath(long));
}

test "listen creates the socket with the mode, refuses other files, cleans up" {
    if (!supported or !builtin.link_libc) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [Io.net.UnixAddress.max_len]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    var path_buf: [Io.net.UnixAddress.max_len]u8 = undefined;
    const socket_path = try std.fmt.bufPrint(&path_buf, "{s}/s.sock", .{dir_buf[0..dir_len]});

    var server = try listen(io, .{ .path = socket_path, .mode = "0600" });
    const stat = try Io.Dir.statFile(Io.Dir.cwd(), io, socket_path, .{ .follow_symlinks = false });
    try std.testing.expectEqual(Io.File.Kind.unix_domain_socket, stat.kind);
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
    // A live socket is not replaced.
    try std.testing.expectError(error.AddressInUse, listen(io, .{ .path = socket_path }));
    server.deinit(io);

    // A stale socket (no listener) is replaced.
    var again = try listen(io, .{ .path = socket_path });
    close(io, &again, socket_path);
    try std.testing.expectError(error.FileNotFound, Io.Dir.statFile(Io.Dir.cwd(), io, socket_path, .{}));

    // A regular file is never deleted.
    var file = try Io.Dir.cwd().createFile(io, socket_path, .{});
    file.close(io);
    try std.testing.expectError(error.StalePathIsNotSocket, listen(io, .{ .path = socket_path }));
    _ = try Io.Dir.statFile(Io.Dir.cwd(), io, socket_path, .{});
}
