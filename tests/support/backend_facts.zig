//! Prints zig/build_api.zig's backend facts as one line per backend for
//! tests/backends.lua: `name transport protocol capability=bool ...`.
const std = @import("std");
const build_api = @import("build_api");

pub fn main(init: std.process.Init) !void {
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &writer.interface;
    inline for (@typeInfo(@TypeOf(build_api.backend_facts)).@"struct".fields) |backend| {
        const facts = build_api.backendFacts(backend.name).?;
        try out.print("{s} {s} {s}", .{ backend.name, facts.transport, facts.protocol });
        inline for (@typeInfo(build_api.BackendFacts).@"struct".fields) |field| {
            if (field.type == bool) try out.print(" {s}={}", .{ field.name, @field(facts, field.name) });
        }
        try out.writeAll("\n");
    }
    try out.flush();
}
