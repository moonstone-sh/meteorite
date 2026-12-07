const std = @import("std");
const stream_response = @import("stream_response.zig");
const stream_watch = @import("stream_watch.zig");

pub fn Response(comptime backend: anytype, comptime protocol: anytype, comptime build_info: anytype) type {
    return struct {
        pub fn resultCodeForStatus(status: u16) protocol.ResultCode {
            return switch (status) {
                200...299 => .ok,
                404 => .not_found,
                405 => .method_not_allowed,
                413 => .payload_too_large,
                422 => .validation_error,
                429 => .busy,
                else => if (status >= 500) .internal_error else .ok,
            };
        }

        pub fn text(ctx: anytype, status: u16, response_body: []const u8) !void {
            if (response_body.len > ctx.route.memory.max_response_bytes) {
                try stageBytes(ctx, 500, "text/plain; charset=utf-8", "response too large", &.{});
                return;
            }
            try stageBytes(ctx, status, "text/plain; charset=utf-8", response_body, &.{});
        }

        pub fn textWithHeaders(ctx: anytype, status: u16, response_body: []const u8, headers: []const backend.Header) !void {
            try bytesWithHeaders(ctx, status, "text/plain; charset=utf-8", response_body, headers);
        }

        pub fn bytes(ctx: anytype, status: u16, content_type: []const u8, response_body: []const u8) !void {
            if (response_body.len > ctx.route.memory.max_response_bytes) {
                try stageBytes(ctx, 500, "text/plain; charset=utf-8", "response too large", &.{});
                return;
            }
            try stageBytes(ctx, status, content_type, response_body, &.{});
        }

        pub fn bytesWithHeaders(ctx: anytype, status: u16, content_type: []const u8, response_body: []const u8, headers: []const backend.Header) !void {
            if (headers.len > 0 and !build_info.capability_http_headers) return error.HttpHeadersUnavailable;
            if (response_body.len > ctx.route.memory.max_response_bytes) {
                try stageBytes(ctx, 500, "text/plain; charset=utf-8", "response too large", &.{});
                return;
            }
            try protocol.validateResponseHeaders(headers);
            try stageBytes(ctx, status, content_type, response_body, headers);
        }

        pub fn responseHeader(ctx: anytype, name: []const u8, value: []const u8) !void {
            if (!build_info.capability_http_headers) return error.HttpHeadersUnavailable;
            try protocol.validateResponseHeader(name, value);
            if (ctx.response_header_count >= ctx.response_headers.len) return error.TooManyResponseHeaders;
            ctx.response_headers[ctx.response_header_count] = .{ .name = try ctx.allocator.dupe(u8, name), .value = try ctx.allocator.dupe(u8, value) };
            ctx.response_header_count += 1;
        }

        pub fn stageBytes(ctx: anytype, status: u16, content_type: []const u8, response_body: []const u8, headers: []const backend.Header) !void {
            if (response_body.len > ctx.route.memory.max_response_bytes) return error.ResponseTooLarge;
            ctx.response_status = status;
            ctx.response_content_type = try ctx.allocator.dupe(u8, content_type);
            ctx.response_body = try ctx.allocator.dupe(u8, response_body);
            ctx.response_header_count = 0;
            for (headers) |header_item| try responseHeader(ctx, header_item.name, header_item.value);
            ctx.responded = true;
            ctx.response_staged = true;
        }

        // --- Minimal streaming response primitive ---------------------
        // Buffered (stageBytes/commitResponse above) remains the default
        // and unaffected. This is a parallel, opt-in path: once
        // beginStream() is called, headers are sent immediately (no
        // content-length; chunked instead) and are no longer mutable --
        // matches the "headers commit on first write" contract that
        // buffered responses already have implicitly via commitResponse.
        pub fn beginStream(ctx: anytype, status: u16, content_type: []const u8) !void {
            return beginStreamWith(ctx, status, content_type, null, &.{});
        }

        /// Sends the head of a streamed response. With `content_length` the body
        /// must be exactly that long (`writeChunk` writes it as is); without, it
        /// is chunked. HEAD requests get the head only.
        pub fn beginStreamWith(ctx: anytype, status: u16, content_type: []const u8, content_length: ?u64, headers: []const backend.Header) !void {
            if (ctx.response_committed or ctx.response_staged) return error.ResponseAlreadyStaged;
            if (headers.len > 0 and !build_info.capability_http_headers) return error.HttpHeadersUnavailable;
            try protocol.validateResponseHeaders(headers);
            if (std.mem.indexOfAny(u8, content_type, "\r\n") != null) return error.InvalidHeaderValue;
            backend.beginStreamWith(ctx.request, status, content_type, content_length, headers) catch |err| return streamFailed(ctx, err);
            ctx.response_status = status;
            ctx.responded = true;
            ctx.response_committed = true; // headers are now on the wire; no further mutation
            ctx.stream_head_only = backend.method(ctx.request) == .HEAD;
            ctx.stream_remaining = if (ctx.stream_head_only) 0 else content_length;
            ctx.stream_open = true;
        }

        /// Watches a stream write on sockets (see stream_watch.zig).
        fn watchWrite(ctx: anytype, entry: *stream_watch.Entry) void {
            if (comptime @hasField(@TypeOf(ctx.request.*), "stream")) {
                stream_watch.begin(ctx.io, entry, ctx.request.stream.socket.handle);
            }
        }

        fn unwatchWrite(ctx: anytype, entry: *stream_watch.Entry) void {
            if (comptime @hasField(@TypeOf(ctx.request.*), "stream")) stream_watch.end(ctx.io, entry);
        }

        pub fn writeChunk(ctx: anytype, chunk: []const u8) !void {
            if (!ctx.stream_open) return error.StreamNotStarted;
            if (ctx.stream_head_only or chunk.len == 0) return;
            var watch: stream_watch.Entry = undefined;
            watchWrite(ctx, &watch);
            defer unwatchWrite(ctx, &watch);
            if (ctx.stream_remaining) |remaining| {
                if (chunk.len > remaining) return error.StreamLengthExceeded;
                backend.writeBody(ctx.request, chunk) catch |err| return streamFailed(ctx, err);
                ctx.stream_remaining = remaining - chunk.len;
            } else {
                backend.writeChunk(ctx.request, chunk) catch |err| return streamFailed(ctx, err);
            }
        }

        pub fn endStream(ctx: anytype) !void {
            if (!ctx.stream_open) return error.StreamNotStarted;
            ctx.stream_open = false;
            var watch: stream_watch.Entry = undefined;
            watchWrite(ctx, &watch);
            defer unwatchWrite(ctx, &watch);
            if (ctx.stream_head_only) {
                // Head of a fixed or chunked stream already sent; no body follows.
                ctx.request.close_after_response = true;
                return;
            }
            if (ctx.stream_remaining) |remaining| {
                if (remaining != 0) {
                    // The client was promised more bytes: the only honest end is a close.
                    ctx.request.close_after_response = true;
                    return error.StreamLengthMismatch;
                }
                backend.endFixed(ctx.request) catch |err| return streamFailed(ctx, err);
            } else {
                backend.endStream(ctx.request) catch |err| return streamFailed(ctx, err);
            }
        }

        /// Closes the connection after a failed stream write; a vanished peer
        /// reads as `error.ClientDisconnected` so producers can stop quietly.
        fn streamFailed(ctx: anytype, err: anyerror) anyerror {
            ctx.request.close_after_response = true;
            ctx.stream_open = false;
            return if (stream_response.isDisconnect(err)) error.ClientDisconnected else err;
        }

        /// Streams a file with a fixed 64 KiB buffer and its length as
        /// content-length, whatever its size. The path is opened as given
        /// (relative paths from the working directory); choosing which files a
        /// route may serve is the handler's job.
        pub fn sendFile(ctx: anytype, path: []const u8, options: stream_response.SendFileOptions, extra_headers: []const backend.Header) !void {
            if (ctx.response_committed or ctx.response_staged) return error.ResponseAlreadyStaged;
            const io = ctx.io;
            const file = try std.Io.Dir.cwd().openFile(io, path, .{});
            defer file.close(io);
            const info = try file.stat(io);
            if (info.kind != .file) return error.NotAFile;

            var headers: [17]backend.Header = undefined;
            var count: usize = 0;
            for (extra_headers) |header_item| {
                if (count >= headers.len - 1) return error.TooManyResponseHeaders;
                headers[count] = header_item;
                count += 1;
            }
            var disposition_buffer: [512]u8 = undefined;
            if (options.download_name.len > 0) {
                headers[count] = .{ .name = "content-disposition", .value = try stream_response.contentDisposition(&disposition_buffer, options.download_name) };
                count += 1;
            }
            const content_type = if (options.content_type.len > 0) options.content_type else stream_response.contentTypeFor(path);
            try beginStreamWith(ctx, 200, content_type, info.size, headers[0..count]);
            if (!ctx.stream_head_only) {
                var buffer: [stream_response.file_buffer_bytes]u8 = undefined;
                while (ctx.stream_remaining.? > 0) {
                    const n = try file.readStreaming(io, &.{&buffer});
                    if (n == 0) break; // shrank while streaming: endStream reports the mismatch
                    try writeChunk(ctx, buffer[0..@min(n, ctx.stream_remaining.?)]);
                }
            }
            try endStream(ctx);
        }

        pub fn commitResponse(ctx: anytype) !void {
            if (!ctx.response_staged) return;
            if (ctx.response_committed) {
                // A streamed response is already on the wire; a response staged
                // afterwards (e.g. a default 204) would corrupt the connection.
                ctx.response_staged = false;
                return;
            }
            const response = meteoriteResponse(ctx);
            try backend.respondBytesWithHeaders(ctx.request, response.status orelse ctx.response_status, response.content_type, response.body, response.headers);
            ctx.response_staged = false;
            ctx.response_committed = true;
        }

        pub fn meteoriteResponse(ctx: anytype) protocol.MeteoriteResponse {
            return .{
                .result = resultCodeForStatus(ctx.response_status),
                .status = ctx.response_status,
                .content_type = ctx.response_content_type,
                .metadata = &.{},
                .headers = ctx.response_headers[0..ctx.response_header_count],
                .body = ctx.response_body,
                .close_policy = if (ctx.request.close_after_response) .close_after_response else .keep_open,
            };
        }

        pub fn json(ctx: anytype, status: u16, response_body: []const u8) !void {
            try bytes(ctx, status, "application/json", response_body);
        }

        pub fn jsonWithHeaders(ctx: anytype, status: u16, response_body: []const u8, headers: []const backend.Header) !void {
            try bytesWithHeaders(ctx, status, "application/json", response_body, headers);
        }

        pub fn empty(ctx: anytype, status: u16) !void {
            try bytes(ctx, status, "text/plain; charset=utf-8", "");
        }

        pub fn emptyWithHeaders(ctx: anytype, status: u16, headers: []const backend.Header) !void {
            try bytesWithHeaders(ctx, status, "text/plain; charset=utf-8", "", headers);
        }

        pub fn redirect(ctx: anytype, status: u16, location: []const u8) !void {
            if (!build_info.capability_redirects) return error.RedirectsUnavailable;
            if (!protocol.isRedirectStatus(status)) return error.InvalidRedirectStatus;
            try protocol.validateRedirectLocation(location);
            try emptyWithHeaders(ctx, status, &.{.{ .name = "Location", .value = location }});
        }

        pub fn setCookie(buffer: []u8, name: []const u8, value: []const u8, options: protocol.CookieOptions) !backend.Header {
            if (!build_info.capability_cookies) return error.CookiesUnavailable;
            return .{ .name = "Set-Cookie", .value = try protocol.buildSetCookie(buffer, name, value, options) };
        }
    };
}
