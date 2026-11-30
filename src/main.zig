//! reinject: recover script sources from Roblox binary models.
//!
//!   reinject info    <model.rbxm>
//!   reinject extract <model.rbxm> <outDir>

const std = @import("std");
const rbxm = @import("rbxm.zig");
const model = @import("model.zig");
const luau = @import("luau/string_table.zig");

/// True if `src` is compiled Luau bytecode (the client's CoreScript
/// form) rather than plain Luau text.
fn isCompiled(src: []const u8) bool {
    return src.len >= luau.sig.len and std.mem.eql(u8, src[0..luau.sig.len], &luau.sig);
}

const usage =
    \\usage:
    \\  reinject info    <model.rbxm>
    \\  reinject extract <model.rbxm> <outDir>
;

const Io = std.Io;
const File = Io.File;

fn load(a: std.mem.Allocator, io: Io, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(512 << 20));
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var argv = init.minimal.args.iterate();
    _ = argv.next();
    const cmd = argv.next() orelse {
        std.debug.print("{s}\n", .{usage});
        return;
    };

    if (std.mem.eql(u8, cmd, "info")) {
        const path = argv.next() orelse return error.MissingPath;
        const data = try load(gpa, io, path);
        defer gpa.free(data);

        var doc = try rbxm.parse(gpa, data);
        defer doc.deinit();

        const out = File.stdout();
        var buf: [4096]u8 = undefined;
        const n = try std.fmt.bufPrint(&buf, "{s}\n  version {d}  types {d}  instances {d}  chunks {d}\n", .{
            path, doc.version, doc.num_types, doc.num_instances, doc.chunks.len,
        });
        try out.writeStreamingAll(io, n);
        for (doc.chunks) |c| {
            const line = try std.fmt.bufPrint(&buf, "  {s}  {d} bytes\n", .{ c.name, c.data.len });
            try out.writeStreamingAll(io, line);
        }
        return;
    }

    if (std.mem.eql(u8, cmd, "extract")) {
        const path = argv.next() orelse return error.MissingPath;
        const out_dir = argv.next() orelse return error.MissingOutput;
        const data = try load(gpa, io, path);
        defer gpa.free(data);

        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();

        var doc = try rbxm.parse(a, data);
        defer doc.deinit();

        var m = try model.build(a, doc);
        defer m.deinit();

        try std.Io.Dir.cwd().createDirPath(io, out_dir);
        try extractAll(gpa, io, m, out_dir);
        return;
    }

    std.debug.print("{s}\n", .{usage});
}

fn extractAll(a: std.mem.Allocator, io: Io, m: model.Model, out_dir: []const u8) !void {
    _ = a;
    var count: usize = 0;
    var compiled: usize = 0;
    for (m.instances.items, 0..) |inst, idx| {
        const src = inst.source orelse continue;

        // Refuse to repackage the client's compiled CoreScript bytecode: that is
        // the anti-cheat-protected RCE payload, not Luau we can read or ship.
        if (isCompiled(src)) {
            compiled += 1;
            continue;
        }

        var safe: [256]u8 = undefined;
        const safe_name = sanitize(inst.name, &safe);

        var name_buf: [512]u8 = undefined;
        const rel = try std.fmt.bufPrint(&name_buf, "{d}-{s}.luau", .{ idx, safe_name });
        var path_buf: [1024]u8 = undefined;
        const full = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ out_dir, rel });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = src });
        count += 1;
    }
    var buf: [160]u8 = undefined;
    const n = try std.fmt.bufPrint(&buf, "extracted {d} text scripts, skipped {d} compiled blobs\n", .{ count, compiled });
    try File.stdout().writeStreamingAll(io, n);
}

fn sanitize(name: []const u8, buf: *[256]u8) []const u8 {
    var n: usize = 0;
    for (name) |c| {
        if (n >= buf.len) break;
        buf[n] = if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.') c else '_';
        n += 1;
    }
    return buf[0..n];
}
