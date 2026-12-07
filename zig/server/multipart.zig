//! multipart/form-data, streamed (RFC 7578). Backend-neutral: it reads the
//! request body from an `Io.Reader` that ends at the body's end.
//!
//! Fields are kept in memory up to `max_field_bytes`; file parts go straight
//! to temp files (0600, random names) up to `max_file_bytes`, so memory stays
//! bounded whatever the upload size. On any error every temp file created so
//! far is deleted. Filenames are metadata only, never used as paths.
//! See docs/multipart.md.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const Limits = struct {
    max_parts: u32,
    max_field_bytes: usize,
    max_file_bytes: u64,
    /// Total for the headers of one part.
    max_part_header_bytes: usize = 8 * 1024,
};

pub const Field = struct { name: []const u8, value: []const u8 };

pub const File = struct {
    /// The form field name.
    field: []const u8,
    /// The client's file name, sanitized (no directories or control characters).
    filename: []const u8,
    content_type: []const u8,
    size: u64,
    /// Temp file; deleted by `Form.deinit` unless moved away first.
    path: []const u8,
    /// Set once the handler moved the file (`Form.save`).
    saved: bool = false,
};

pub const Error = error{
    NotMultipart,
    BadBoundary,
    Malformed,
    NestedMultipart,
    TooManyParts,
    FieldTooLarge,
    FileTooLarge,
    PartHeadersTooLarge,
    /// The body ended before the closing boundary (client aborted).
    Truncated,
    TempFileFailed,
    OutOfMemory,
};

/// The response status for a parse error.
pub fn statusFor(err: anyerror) u16 {
    return switch (err) {
        error.NotMultipart => 415,
        error.TooManyParts, error.FieldTooLarge, error.FileTooLarge, error.PartHeadersTooLarge => 413,
        error.TempFileFailed, error.OutOfMemory => 500,
        else => 400,
    };
}

pub fn messageFor(err: anyerror) []const u8 {
    return switch (err) {
        error.NotMultipart => "expected multipart/form-data",
        error.BadBoundary => "invalid multipart boundary",
        error.NestedMultipart => "nested multipart parts are not accepted",
        error.TooManyParts => "too many multipart parts",
        error.FieldTooLarge => "multipart field too large",
        error.FileTooLarge => "multipart file too large",
        error.PartHeadersTooLarge => "multipart part headers too large",
        error.Truncated => "multipart body ended early",
        error.TempFileFailed => "could not store the upload",
        error.OutOfMemory => "out of memory",
        else => "malformed multipart body",
    };
}

/// The boundary of a `multipart/form-data` content type.
pub fn boundaryFrom(content_type: []const u8) Error![]const u8 {
    var params = std.mem.splitScalar(u8, content_type, ';');
    const media = std.mem.trim(u8, params.first(), " \t");
    if (!std.ascii.eqlIgnoreCase(media, "multipart/form-data")) return error.NotMultipart;
    while (params.next()) |param| {
        const p = std.mem.trim(u8, param, " \t");
        const eq = std.mem.indexOfScalar(u8, p, '=') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, p[0..eq], " \t"), "boundary")) continue;
        var value = std.mem.trim(u8, p[eq + 1 ..], " \t");
        if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') value = value[1 .. value.len - 1];
        // RFC 2046: 1..70 characters, no trailing space.
        if (value.len == 0 or value.len > 70 or value[value.len - 1] == ' ') return error.BadBoundary;
        for (value) |byte| if (byte < 0x20 or byte > 0x7e) return error.BadBoundary;
        return value;
    }
    return error.BadBoundary;
}

/// The parsed form. Owns its memory and the temp files of unsaved files.
pub const Form = struct {
    arena: std.heap.ArenaAllocator,
    io: Io,
    fields: []Field = &.{},
    files: []File = &.{},

    /// First value of a field.
    pub fn field(self: *const Form, name: []const u8) ?[]const u8 {
        for (self.fields) |f| if (std.mem.eql(u8, f.name, name)) return f.value;
        return null;
    }

    /// Moves an uploaded file to `dest` (rename, or copy then delete across
    /// file systems). The temp file is then no longer cleaned up.
    pub fn save(self: *Form, index: usize, dest: []const u8) !void {
        if (index >= self.files.len) return error.NoSuchFile;
        const file = &self.files[index];
        if (file.saved) return error.AlreadySaved;
        const cwd = Io.Dir.cwd();
        cwd.rename(file.path, cwd, dest, self.io) catch |err| switch (err) {
            error.CrossDevice => {
                try cwd.copyFile(file.path, cwd, dest, self.io, .{});
                cwd.deleteFile(self.io, file.path) catch {};
            },
            else => return err,
        };
        file.saved = true;
    }

    /// Deletes the temp files that were not saved, then frees everything.
    pub fn deinit(self: *Form) void {
        for (self.files) |file| {
            if (!file.saved) Io.Dir.cwd().deleteFile(self.io, file.path) catch {};
        }
        self.arena.deinit();
    }
};

const PartHeaders = struct {
    name: []const u8 = "",
    has_name: bool = false,
    filename: ?[]const u8 = null,
    content_type: []const u8 = "",
};

/// Parses a whole multipart body from `reader` (which must end where the body
/// ends). Temp files go in `temp_dir`. On error nothing is left on disk.
pub fn parse(gpa: std.mem.Allocator, io: Io, reader: *Io.Reader, boundary: []const u8, limits: Limits, temp_dir: []const u8) Error!Form {
    var form: Form = .{ .arena = .init(gpa), .io = io };
    errdefer form.deinit();
    const arena = form.arena.allocator();

    var fields: std.ArrayList(Field) = .empty;
    // `form.files` is updated as soon as a temp file exists, so errdefer
    // (form.deinit) deletes it.
    var files: std.ArrayList(File) = .empty;

    if (reader.buffer.len < boundary.len + 8) return error.OutOfMemory; // caller bug: buffer too small
    const delimiter = try std.mem.concat(arena, u8, &.{ "\r\n--", boundary });

    // Preamble, then the first boundary line. A body normally starts with it.
    try skipPreamble(reader, delimiter[2..], limits.max_part_header_bytes);

    var parts: u32 = 0;
    while (true) {
        parts += 1;
        if (parts > limits.max_parts) return error.TooManyParts;
        const headers = try readPartHeaders(arena, reader, limits.max_part_header_bytes);
        if (!headers.has_name) return error.Malformed;

        var last: bool = undefined;
        if (headers.filename) |raw_name| {
            const filename = try sanitizeFilename(arena, raw_name);
            const path = try tempPath(arena, io, temp_dir);
            const handle = Io.Dir.cwd().createFile(io, path, .{ .exclusive = true, .permissions = privatePermissions() }) catch return error.TempFileFailed;
            files.append(arena, .{
                .field = headers.name,
                .filename = filename,
                .content_type = if (headers.content_type.len > 0) headers.content_type else "application/octet-stream",
                .size = 0,
                .path = path,
            }) catch |err| {
                handle.close(io);
                Io.Dir.cwd().deleteFile(io, path) catch {};
                return err;
            };
            form.files = files.items; // visible to errdefer from here on
            const entry = &files.items[files.items.len - 1];
            var sink: FileSink = .{ .io = io, .file = handle, .limit = limits.max_file_bytes };
            defer handle.close(io);
            last = try copyPartBody(reader, delimiter, &sink);
            entry.size = sink.written;
            // A browser sends an empty part with filename="" when no file was picked.
            if (raw_name.len == 0 and sink.written == 0) {
                Io.Dir.cwd().deleteFile(io, path) catch {};
                _ = files.pop();
                form.files = files.items;
            }
        } else {
            var sink: FieldSink = .{ .arena = arena, .limit = limits.max_field_bytes };
            last = try copyPartBody(reader, delimiter, &sink);
            try fields.append(arena, .{ .name = headers.name, .value = sink.bytes.items });
        }
        if (last) break;
    }
    // Epilogue (rare) is ignored; the reader ends with the body.
    _ = reader.discardRemaining() catch {};
    form.fields = fields.items;
    form.files = files.items;
    return form;
}

fn privatePermissions() Io.File.Permissions {
    if (comptime builtin.os.tag == .windows) return .default_file;
    return .fromMode(0o600);
}

fn tempPath(arena: std.mem.Allocator, io: Io, dir: []const u8) Error![]const u8 {
    var random: [12]u8 = undefined;
    io.random(&random);
    const hex = std.fmt.bytesToHex(random, .lower);
    const name = std.fmt.allocPrint(arena, "meteorite-upload-{s}", .{&hex}) catch return error.OutOfMemory;
    return std.fs.path.join(arena, &.{ dir, name }) catch return error.OutOfMemory;
}

const FieldSink = struct {
    arena: std.mem.Allocator,
    limit: usize,
    bytes: std.ArrayList(u8) = .empty,

    fn write(self: *FieldSink, data: []const u8) Error!void {
        if (self.bytes.items.len + data.len > self.limit) return error.FieldTooLarge;
        try self.bytes.appendSlice(self.arena, data);
    }
};

const FileSink = struct {
    io: Io,
    file: Io.File,
    limit: u64,
    written: u64 = 0,

    fn write(self: *FileSink, data: []const u8) Error!void {
        if (self.written + data.len > self.limit) return error.FileTooLarge;
        self.file.writeStreamingAll(self.io, data) catch return error.TempFileFailed;
        self.written += data.len;
    }
};

fn readFailed(err: anyerror) Error {
    return switch (err) {
        error.EndOfStream => error.Truncated,
        // A read that fails mid-body is a client that went away.
        else => error.Truncated,
    };
}

/// Skips to just after the first `--boundary` line.
fn skipPreamble(reader: *Io.Reader, dash_boundary: []const u8, limit: usize) Error!void {
    var skipped: usize = 0;
    while (true) {
        const line = reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.StreamTooLong => return error.Malformed,
            else => return readFailed(err),
        };
        skipped += line.len;
        if (skipped > limit) return error.Malformed;
        const trimmed = std.mem.trimEnd(u8, line, "\r\n \t");
        if (std.mem.eql(u8, trimmed, dash_boundary)) return;
        if (trimmed.len == dash_boundary.len + 2 and std.mem.startsWith(u8, trimmed, dash_boundary) and std.mem.endsWith(u8, trimmed, "--"))
            return error.Malformed; // closing boundary with no parts
    }
}

fn readPartHeaders(arena: std.mem.Allocator, reader: *Io.Reader, limit: usize) Error!PartHeaders {
    var headers: PartHeaders = .{};
    var total: usize = 0;
    while (true) {
        const raw = reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.StreamTooLong => return error.PartHeadersTooLarge,
            else => return readFailed(err),
        };
        total += raw.len;
        if (total > limit) return error.PartHeadersTooLarge;
        const line = std.mem.trimEnd(u8, raw, "\r\n");
        if (line.len == 0) return headers;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.Malformed;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-disposition")) {
            try parseDisposition(arena, value, &headers);
        } else if (std.ascii.eqlIgnoreCase(name, "content-type")) {
            if (std.ascii.startsWithIgnoreCase(value, "multipart/")) return error.NestedMultipart;
            for (value) |byte| if (byte < 0x20 or byte == 0x7f) return error.Malformed;
            headers.content_type = try arena.dupe(u8, value);
        }
    }
}

fn parseDisposition(arena: std.mem.Allocator, value: []const u8, headers: *PartHeaders) Error!void {
    var rest = value;
    const kind_end = std.mem.indexOfScalar(u8, rest, ';') orelse rest.len;
    if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, rest[0..kind_end], " \t"), "form-data")) return error.Malformed;
    rest = rest[kind_end..];
    var extended_filename: ?[]const u8 = null;
    while (rest.len > 0) {
        if (rest[0] == ';' or rest[0] == ' ' or rest[0] == '\t') {
            rest = rest[1..];
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, rest, '=') orelse return error.Malformed;
        const key = std.mem.trim(u8, rest[0..eq], " \t");
        rest = rest[eq + 1 ..];
        var param: std.ArrayList(u8) = .empty;
        if (rest.len > 0 and rest[0] == '"') {
            // Quoted. Browsers (HTML spec) send `"`, CR and LF as %22, %0D,
            // %0A and leave backslashes alone (Windows paths), so only `\"`
            // is taken as an escape.
            var i: usize = 1;
            while (true) : (i += 1) {
                if (i >= rest.len) return error.Malformed;
                if (rest[i] == '\\' and i + 1 < rest.len and rest[i + 1] == '"') {
                    i += 1;
                    try param.append(arena, '"');
                } else if (rest[i] == '"') break else if (rest[i] == '%' and i + 2 < rest.len and browserEscape(rest[i + 1 .. i + 3]) != null) {
                    try param.append(arena, browserEscape(rest[i + 1 .. i + 3]).?);
                    i += 2;
                } else try param.append(arena, rest[i]);
            }
            rest = rest[i + 1 ..];
        } else {
            const end = std.mem.indexOfScalar(u8, rest, ';') orelse rest.len;
            try param.appendSlice(arena, std.mem.trim(u8, rest[0..end], " \t"));
            rest = rest[end..];
        }
        if (std.ascii.eqlIgnoreCase(key, "name")) {
            headers.name = param.items;
            headers.has_name = true;
        } else if (std.ascii.eqlIgnoreCase(key, "filename")) {
            headers.filename = param.items;
        } else if (std.ascii.eqlIgnoreCase(key, "filename*")) {
            extended_filename = decodeExtValue(arena, param.items) catch null;
        }
    }
    if (extended_filename) |name| headers.filename = name;
}

fn browserEscape(hex: []const u8) ?u8 {
    if (std.ascii.eqlIgnoreCase(hex, "22")) return '"';
    if (std.ascii.eqlIgnoreCase(hex, "0A")) return '\n';
    if (std.ascii.eqlIgnoreCase(hex, "0D")) return '\r';
    return null;
}

/// RFC 5987 `UTF-8''percent%20encoded`.
fn decodeExtValue(arena: std.mem.Allocator, value: []const u8) ![]const u8 {
    const quote = std.mem.indexOf(u8, value, "''") orelse return error.Malformed;
    if (!std.ascii.eqlIgnoreCase(value[0..quote], "utf-8")) return error.Malformed;
    const encoded = value[quote + 2 ..];
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < encoded.len) : (i += 1) {
        if (encoded[i] == '%' and i + 2 < encoded.len) {
            const byte = std.fmt.parseInt(u8, encoded[i + 1 .. i + 3], 16) catch return error.Malformed;
            try out.append(arena, byte);
            i += 2;
        } else try out.append(arena, encoded[i]);
    }
    return out.items;
}

/// The last path component, without control characters, at most 255 bytes
/// (cut on a UTF-8 boundary); "upload" when nothing is left.
pub fn sanitizeFilename(arena: std.mem.Allocator, raw: []const u8) Error![]const u8 {
    var name = raw;
    if (std.mem.lastIndexOfAny(u8, name, "/\\")) |slash| name = name[slash + 1 ..];
    var out: std.ArrayList(u8) = .empty;
    for (name) |byte| {
        if (byte < 0x20 or byte == 0x7f) continue;
        try out.append(arena, byte);
    }
    var clean = std.mem.trim(u8, out.items, " .");
    if (clean.len > 255) {
        var cut: usize = 255;
        while (cut > 0 and (clean[cut] & 0xC0) == 0x80) cut -= 1;
        clean = clean[0..cut];
    }
    if (clean.len == 0) return "upload";
    return clean;
}

/// Copies one part's body to `sink` up to the next delimiter. Returns true
/// when that delimiter closes the body (`--`).
fn copyPartBody(reader: *Io.Reader, delimiter: []const u8, sink: anytype) Error!bool {
    while (true) {
        const available = reader.buffered();
        if (std.mem.indexOf(u8, available, delimiter)) |at| {
            try sink.write(available[0..at]);
            reader.toss(at + delimiter.len);
            const after = reader.peek(2) catch |err| return readFailed(err);
            if (std.mem.eql(u8, after, "--")) {
                reader.toss(2);
                return true;
            }
            // Transport padding (spaces/tabs) may precede the CRLF.
            while (true) {
                const b = reader.peek(1) catch |err| return readFailed(err);
                if (b[0] != ' ' and b[0] != '\t') break;
                reader.toss(1);
            }
            const crlf = reader.peek(2) catch |err| return readFailed(err);
            if (!std.mem.eql(u8, crlf, "\r\n")) return error.Malformed;
            reader.toss(2);
            return false;
        }
        // No delimiter yet: everything except a possible delimiter prefix at
        // the end is part data.
        if (available.len >= delimiter.len) {
            const safe = available.len - (delimiter.len - 1);
            try sink.write(available[0..safe]);
            reader.toss(safe);
        }
        reader.fillMore() catch |err| return readFailed(err);
    }
}

// ------------------------------------------------------------ tests

const testing = std.testing;

const test_dir = ".zig-cache/multipart-test";

fn testDir() []const u8 {
    return test_dir;
}

fn parseString(body: []const u8, buffer_len: usize, limits: Limits) Error!Form {
    Io.Dir.cwd().createDirPath(testing.io, testDir()) catch {};
    const buffer = testing.allocator.alloc(u8, buffer_len) catch return error.OutOfMemory;
    defer testing.allocator.free(buffer);
    // A reader that hands out at most `buffer_len` bytes at a time.
    var source: Io.Reader = .fixed(body);
    var limited = source.limited(.unlimited, buffer);
    return parse(testing.allocator, testing.io, &limited.interface, "XyZ", limits, testDir());
}

const generous: Limits = .{ .max_parts = 8, .max_field_bytes = 1024, .max_file_bytes = 1 << 20 };

const browser_body =
    "--XyZ\r\n" ++
    "Content-Disposition: form-data; name=\"title\"\r\n\r\n" ++
    "My pack\r\n" ++
    "--XyZ\r\n" ++
    "Content-Disposition: form-data; name=\"note\"\r\n\r\n" ++
    "line one\r\nline two --XyZ not a boundary\r\n" ++
    "--XyZ\r\n" ++
    "Content-Disposition: form-data; name=\"pack\"; filename=\"C:\\\\Users\\\\me\\\\my pack.mrpack\"\r\n" ++
    "Content-Type: application/zip\r\n\r\n" ++
    "PK\x03\x04binary\r\n\x00data\r\n-" ++
    "\r\n--XyZ\r\n" ++
    "Content-Disposition: form-data; name=\"empty\"; filename=\"\"\r\n" ++
    "Content-Type: application/octet-stream\r\n\r\n" ++
    "\r\n--XyZ--\r\n";

fn readAll(path: []const u8) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(1 << 20));
}

test "boundary from content type" {
    try testing.expectEqualStrings("XyZ", try boundaryFrom("multipart/form-data; boundary=XyZ"));
    try testing.expectEqualStrings("a b", try boundaryFrom("Multipart/Form-Data;charset=utf-8; boundary=\"a b\""));
    try testing.expectError(error.NotMultipart, boundaryFrom("application/json"));
    try testing.expectError(error.BadBoundary, boundaryFrom("multipart/form-data"));
    try testing.expectError(error.BadBoundary, boundaryFrom("multipart/form-data; boundary=" ++ "x" ** 71));
}

test "browser-style form with fields and files, any read size" {
    for ([_]usize{ 128, 211, 4096 }) |buffer_len| {
        var form = try parseString(browser_body, buffer_len, generous);
        defer form.deinit();
        try testing.expectEqual(@as(usize, 2), form.fields.len);
        try testing.expectEqualStrings("My pack", form.field("title").?);
        try testing.expectEqualStrings("line one\r\nline two --XyZ not a boundary", form.field("note").?);
        try testing.expectEqual(@as(usize, 1), form.files.len); // the empty file input is dropped
        const file = form.files[0];
        try testing.expectEqualStrings("pack", file.field);
        try testing.expectEqualStrings("my pack.mrpack", file.filename);
        try testing.expectEqualStrings("application/zip", file.content_type);
        const contents = try readAll(file.path);
        defer testing.allocator.free(contents);
        try testing.expectEqualStrings("PK\x03\x04binary\r\n\x00data\r\n-", contents);
        try testing.expectEqual(@as(u64, contents.len), file.size);
    }
}

test "limits give 413 and leave no temp files" {
    const cases = .{
        .{ Limits{ .max_parts = 2, .max_field_bytes = 1024, .max_file_bytes = 1 << 20 }, error.TooManyParts },
        .{ Limits{ .max_parts = 8, .max_field_bytes = 8, .max_file_bytes = 1 << 20 }, error.FieldTooLarge },
        .{ Limits{ .max_parts = 8, .max_field_bytes = 1024, .max_file_bytes = 10 }, error.FileTooLarge },
    };
    inline for (cases) |case| {
        try testing.expectError(case[1], parseString(browser_body, 128, case[0]));
        try testing.expectEqual(@as(u16, 413), statusFor(case[1]));
    }
    try expectNoTempFiles();
}

test "truncated and malformed bodies give 400 and leave no temp files" {
    // Cut inside the file part: an aborted upload.
    const cut = std.mem.indexOf(u8, browser_body, "binary").?;
    try testing.expectError(error.Truncated, parseString(browser_body[0..cut], 128, generous));
    try testing.expectError(error.Malformed, parseString("--XyZ\r\nContent-Disposition: form-data\r\n\r\nx\r\n--XyZ--", 128, generous));
    try testing.expectError(error.Malformed, parseString("--XyZ\r\nContent-Disposition: attachment; name=\"a\"\r\n\r\nx\r\n--XyZ--", 128, generous));
    try testing.expectError(error.NestedMultipart, parseString("--XyZ\r\nContent-Disposition: form-data; name=\"a\"\r\nContent-Type: multipart/mixed; boundary=b\r\n\r\nx\r\n--XyZ--", 128, generous));
    try testing.expectError(error.Malformed, parseString("--XyZ--\r\n", 128, generous));
    try testing.expectEqual(@as(u16, 400), statusFor(error.Truncated));
    try expectNoTempFiles();
}

test "filenames: RFC 5987, paths and control characters stripped" {
    const body =
        "--XyZ\r\n" ++
        "Content-Disposition: form-data; name=\"f\"; filename=\"fallback.txt\"; filename*=UTF-8''mundo%C3%B1.txt\r\n\r\n" ++
        "x\r\n--XyZ--\r\n";
    var form = try parseString(body, 128, generous);
    defer form.deinit();
    try testing.expectEqualStrings("mundoñ.txt", form.files[0].filename);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("passwd", try sanitizeFilename(arena.allocator(), "../../etc/passwd"));
    try testing.expectEqualStrings("evil.txt", try sanitizeFilename(arena.allocator(), "evil\r\n.txt"));
    try testing.expectEqualStrings("upload", try sanitizeFilename(arena.allocator(), "../.."));
    var headers: PartHeaders = .{};
    try parseDisposition(arena.allocator(), "form-data; name=\"f\"; filename=\"C:\\Users\\me\\a%22b.txt\"", &headers);
    try testing.expectEqualStrings("C:\\Users\\me\\a\"b.txt", headers.filename.?);
    try testing.expectEqualStrings("a\"b.txt", try sanitizeFilename(arena.allocator(), headers.filename.?));
}

test "save moves the file out of cleanup" {
    var form = try parseString(browser_body, 4096, generous);
    const dest = test_dir ++ "/saved.mrpack";
    Io.Dir.cwd().deleteFile(testing.io, dest) catch {};
    try form.save(0, dest);
    const temp = try testing.allocator.dupe(u8, form.files[0].path); // freed with the form
    defer testing.allocator.free(temp);
    form.deinit();
    const contents = try readAll(dest);
    defer testing.allocator.free(contents);
    try testing.expect(contents.len > 0);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(testing.io, temp, .{}));
    try Io.Dir.cwd().deleteFile(testing.io, dest);
    try expectNoTempFiles();
}

fn expectNoTempFiles() !void {
    var dir = try Io.Dir.cwd().openDir(testing.io, testDir(), .{ .iterate = true });
    defer dir.close(testing.io);
    var it = dir.iterate();
    while (try it.next(testing.io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, "meteorite-upload-")) {
            std.debug.print("leftover temp file: {s}\n", .{entry.name});
            return error.TestUnexpectedResult;
        }
    }
}
