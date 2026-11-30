const std = @import("std");
const st = @import("string_table.zig");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var it = init.minimal.args.iterate();
    _ = it.next();
    const path = it.next() orelse return error.MissingPath;

    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 << 20));
    defer gpa.free(data);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var hdr = st.parse(arena.allocator(), data) catch |e| {
        std.debug.print("parse failed: {s}\n", .{@errorName(e)});
        return e;
    };

    std.debug.print("bytecode v{d} types {x} strings {d}\n", .{
        hdr.version, hdr.types_version, hdr.table.strings.len,
    });
    for (hdr.table.strings[0..@min(8, hdr.table.strings.len)], 0..) |s, i| {
        std.debug.print("  [{d}] {s}\n", .{ i, s });
    }
}
