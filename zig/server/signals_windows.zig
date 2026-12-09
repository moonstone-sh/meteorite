const std = @import("std");
const windows = std.os.windows;
var shutdown = std.atomic.Value(bool).init(false);
extern "kernel32" fn SetConsoleCtrlHandler(handler: ?*const fn (u32) callconv(.winapi) c_int, add: c_int) callconv(.winapi) c_int;
extern "kernel32" fn ExitProcess(code: u32) callconv(.winapi) noreturn;
fn handler(signal: u32) callconv(.winapi) c_int {
    if (signal > 6) return 0;
    if (shutdown.swap(true, .acq_rel)) ExitProcess(130);
    return 1;
}
pub fn installHandlers() void {
    if (SetConsoleCtrlHandler(handler, 1) == 0) std.debug.print("meteorite: cannot install Windows console handler\n", .{});
}
pub fn isShutdownRequested() bool {
    return shutdown.load(.acquire);
}
pub fn requestShutdown() void {
    shutdown.store(true, .release);
}
// Zig 0.16 creates AFD sockets directly. Poll that same handle rather than
// passing it through Winsock or canceling Zig's in-flight accept operation.
// The finite NT poll timeout bounds idle-console shutdown latency to 100 ms.
const PollHandle = extern struct { handle: windows.HANDLE, events: u32, status: windows.NTSTATUS };
/// Up to two listeners: TCP and the named pipe's relay socket
/// (zig/backends/windows_pipe.zig).
const max_listeners = 2;
const Poll = extern struct { timeout: i64, count: u32, exclusive: u32, handles: [max_listeners]PollHandle };
const accept_event: u32 = 0x80;

/// Index in `sockets` of a listener with a connection to accept, or null on
/// shutdown (or when the poll fails).
pub fn waitForAnyAcceptable(sockets: []const std.Io.net.Socket.Handle) ?usize {
    std.debug.assert(sockets.len >= 1 and sockets.len <= max_listeners);
    var event: windows.HANDLE = undefined;
    if (windows.ntdll.NtCreateEvent(&event, @bitCast(@as(u32, 0x1f0003)), null, .Synchronization, .FALSE) != .SUCCESS) {
        std.debug.print("meteorite: cannot create Windows accept poll event\n", .{});
        return null;
    }
    defer windows.CloseHandle(event);
    while (!isShutdownRequested()) {
        var poll: Poll = .{ .timeout = -1_000_000, .count = @intCast(sockets.len), .exclusive = 0, .handles = undefined };
        for (sockets, 0..) |socket, i| poll.handles[i] = .{ .handle = socket, .events = accept_event, .status = .SUCCESS };
        var status: windows.IO_STATUS_BLOCK = undefined;
        // The poll is issued on the first socket; it covers every handle listed.
        const result = windows.ntdll.NtDeviceIoControlFile(sockets[0], event, null, null, &status, windows.IOCTL.AFD.POLL, &poll, @sizeOf(Poll), &poll, @sizeOf(Poll));
        if (result == .PENDING) {
            if (windows.ntdll.NtWaitForSingleObject(event, .FALSE, null) != .SUCCESS) return null;
        } else if (result != .SUCCESS and result != .TIMEOUT) {
            std.debug.print("meteorite: Windows accept poll failed: {t}\n", .{result});
            return null;
        }
        if (isShutdownRequested()) return null;
        if (result == .TIMEOUT or status.u.Status == .TIMEOUT) continue;
        if (status.u.Status != .SUCCESS) {
            std.debug.print("meteorite: Windows accept poll completion failed: {t}\n", .{status.u.Status});
            return null;
        }
        // AFD returns only the handles that are ready, compacted.
        for (poll.handles[0..@min(poll.count, max_listeners)]) |ready| {
            if (ready.events & accept_event == 0) continue;
            for (sockets, 0..) |socket, i| if (socket == ready.handle) return i;
        }
    }
    return null;
}

pub fn waitForAcceptable(socket: std.Io.net.Socket.Handle) bool {
    return waitForAnyAcceptable(&.{socket}) != null;
}
