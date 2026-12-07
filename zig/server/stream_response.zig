//! Streamed responses: bodies written as they are produced, with bounded
//! memory. A stream has a fixed length (content-length, e.g. a file) or is
//! chunked (length unknown). Writes block until the socket accepts the bytes,
//! which is the backpressure; a write to a peer that went away fails with
//! `error.ClientDisconnected`, so producers stop. See docs/streaming.md.
const std = @import("std");
const Io = std.Io;

/// Buffer used to copy files; the only per-stream memory besides the socket.
pub const file_buffer_bytes = 64 * 1024;

pub const SendFileOptions = struct {
    /// Guessed from the extension when empty.
    content_type: []const u8 = "",
    /// Adds `content-disposition: attachment; filename="..."`.
    download_name: []const u8 = "",
};

const types = [_]struct { []const u8, []const u8 }{
    .{ ".html", "text/html; charset=utf-8" },
    .{ ".htm", "text/html; charset=utf-8" },
    .{ ".css", "text/css; charset=utf-8" },
    .{ ".js", "text/javascript; charset=utf-8" },
    .{ ".mjs", "text/javascript; charset=utf-8" },
    .{ ".json", "application/json" },
    .{ ".txt", "text/plain; charset=utf-8" },
    .{ ".md", "text/markdown; charset=utf-8" },
    .{ ".csv", "text/csv; charset=utf-8" },
    .{ ".xml", "application/xml" },
    .{ ".svg", "image/svg+xml" },
    .{ ".png", "image/png" },
    .{ ".jpg", "image/jpeg" },
    .{ ".jpeg", "image/jpeg" },
    .{ ".gif", "image/gif" },
    .{ ".webp", "image/webp" },
    .{ ".ico", "image/x-icon" },
    .{ ".wasm", "application/wasm" },
    .{ ".pdf", "application/pdf" },
    .{ ".zip", "application/zip" },
    .{ ".gz", "application/gzip" },
    .{ ".tar", "application/x-tar" },
    .{ ".mp4", "video/mp4" },
    .{ ".webm", "video/webm" },
    .{ ".mp3", "audio/mpeg" },
    .{ ".ogg", "audio/ogg" },
    .{ ".woff2", "font/woff2" },
};

pub fn contentTypeFor(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    for (types) |entry| {
        if (std.ascii.eqlIgnoreCase(ext, entry[0])) return entry[1];
    }
    return "application/octet-stream";
}

/// `attachment; filename="..."` plus an RFC 5987 `filename*` for non-ASCII
/// names. Quotes, backslashes and control characters are refused.
pub fn contentDisposition(buffer: []u8, name: []const u8) ![]const u8 {
    var ascii = true;
    for (name) |byte| {
        if (byte < 0x20 or byte == 0x7f or byte == '"' or byte == '\\' or byte == '/') return error.InvalidDownloadName;
        if (byte >= 0x80) ascii = false;
    }
    if (name.len == 0) return error.InvalidDownloadName;
    var w = Io.Writer.fixed(buffer);
    if (ascii) {
        try w.print("attachment; filename=\"{s}\"", .{name});
    } else {
        try w.writeAll("attachment; filename=\"download\"; filename*=UTF-8''");
        for (name) |byte| {
            if (std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, "-._~", byte) != null) {
                try w.writeByte(byte);
            } else {
                try w.print("%{X:0>2}", .{byte});
            }
        }
    }
    return w.buffered();
}

/// True for errors a write returns when the peer is gone.
pub fn isDisconnect(err: anyerror) bool {
    return switch (err) {
        error.WriteFailed, error.BrokenPipe, error.ConnectionResetByPeer, error.ConnectionAborted, error.SocketNotConnected, error.NotOpenForWriting => true,
        else => false,
    };
}

const testing = std.testing;

test "content types and dispositions" {
    try testing.expectEqualStrings("application/zip", contentTypeFor("world.ZIP"));
    try testing.expectEqualStrings("application/octet-stream", contentTypeFor("region.mca"));
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("attachment; filename=\"pack 1.mrpack\"", try contentDisposition(&buf, "pack 1.mrpack"));
    try testing.expectEqualStrings("attachment; filename=\"download\"; filename*=UTF-8''mundo%C3%B1.zip", try contentDisposition(&buf, "mundoñ.zip"));
    try testing.expectError(error.InvalidDownloadName, contentDisposition(&buf, "a\"b"));
    try testing.expectError(error.InvalidDownloadName, contentDisposition(&buf, "a\r\nX: y"));
    try testing.expectError(error.InvalidDownloadName, contentDisposition(&buf, "../etc"));
}
