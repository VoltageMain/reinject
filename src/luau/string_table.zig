//! Luau (Roblox build, bytecode version 9) string-interning table reader.
//!
//! Header of every serialized chunk:
//!
//!   [8]u8 signature         52 7a 10 4a 5b 32 09 e0
//!   u8    version
//!   u8    types              bit-flags: interning, optional types, ...
//!   var   count              LEB128
//!   count * ( [index] var len, [len]u8 bytes )
//!
//! When the interning flag (0x1) is set the length is followed by one index
//! byte per string; 0x2 widens every index to a varint. Both are handled by
//! the decoder bel.

const std = @import("std");

pub const sig = [8]u8{ 0x52, 0x7a, 0x10, 0x4a, 0x5b, 0x32, 0x09, 0xe0 };

pub const flag_interning: u8 = 0x1;
pub const flag_wide_index: u8 = 0x2;

pub const Error = error{ BadSignature, UnexpectedEof, Truncated };

pub const Table = struct {
    version: u8,
    types_version: u8,
    strings: [][]const u8,

    pub fn deinit(self: *Table, a: std.mem.Allocator) void {
        for (self.strings) |s| a.free(s);
        a.free(self.strings);
    }

    pub fn get(self: *const Table, idx: u32) ?[]const u8 {
        if (idx >= self.strings.len) return null;
        return self.strings[idx];
    }
};

pub const Cursor = struct {
    data: []const u8,
    pos: usize = 0,

    pub fn take(self: *Cursor, n: usize) Error![]const u8 {
        if (n > self.data.len - self.pos) return error.UnexpectedEof;
        const s = self.data[self.pos .. self.pos + n];
        self.pos += n;
        return s;
    }

    pub fn byte(self: *Cursor) Error!u8 {
        return (try self.take(1))[0];
    }

    pub fn varint(self: *Cursor) Error!u32 {
        var r: u32 = 0;
        var shift: u5 = 0;
        while (true) {
            const b = try self.byte();
            r |= @as(u32, b & 0x7f) << shift;
            if ((b & 0x80) == 0) return r;
            if (shift >= 28) return error.UnexpectedEof;
            shift += 7;
        }
    }
};

pub const Header = struct {
    version: u8,
    types_version: u8,
    table: Table,
};

/// Parse the signature, versions and string intern table at the start of a
/// bytecode blob. The returned `Table` owns its strings.
pub fn parse(a: std.mem.Allocator, bytes: []const u8) !Header {
    var c = Cursor{ .data = bytes };

    const s = try c.take(8);
    if (!std.mem.eql(u8, s, &sig)) return error.BadSignature;

    const version = try c.byte();
    try ensureSupportedVersion(version);
    const types_version = try c.byte();

    const count = try c.varint();

    var list: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (list.items) |x| a.free(x);
        list.deinit(a);
    }
    try list.ensureTotalCapacity(a, count);

    for (0..count) |_| {
        const len = try c.varint();
        const raw = try c.take(len);
        try list.append(a, try a.dupe(u8, raw));
    }

    return .{
        .version = version,
        .types_version = types_version,
        .table = .{ .version = version, .types_version = types_version, .strings = try list.toOwnedSlice(a) },
    };
}

fn ensureSupportedVersion(v: u8) !void {
    // v9 is the Roblox client build we recover. Accept only the known ladder.
    switch (v) {
        0...9 => {},
        13 => {},
        else => return error.UnexpectedEof,
    }
}
