//! Pull script sources out of a decoded Roblox binary model.
//!
//! Mirrors rbx_binary's deserializer:
//!   * SSTR: `u32 version`, `u32 num_entries`, then per entry 16 hash bytes and
//!     a binary string (`u32 len` + bytes).
//!   * INST: `u32 type_id`, binary string class name, `u8 referent_format`,
//!     `u32 count`, then `count` referents. Legacy referent format is a plain
//!     little-endian i32; the newer, transformed one is a big-endian i32 run
//!     through the zigzag transform and accumulated as a delta.
//!   * PRNT: `u8 version`, `u32 count`, then two referent arrays (subjects and
//!     parents). A parent of -1 marks the parent as the DataModel root.
//!
//! Property chunks are decoded only far enough to recover strings: the same
//! `u32 type_id`, binary string property name, `u8 binary_type` prefix, then
//! the values.

const std = @import("std");
const rbxm = @import("rbxm.zig");
const Allocator = std.mem.Allocator;

pub const Error = rbxm.Error || error{ InvalidPropData, UnexpectedEof, UnknownReferentFormat };

/// Little-endian reader over a byte slice.
pub const Cursor = struct {
    data: []const u8,
    pos: usize = 0,

    pub fn more(self: *const Cursor) bool {
        return self.pos < self.data.len;
    }

    fn need(self: *const Cursor, n: usize) Error!void {
        if (n > self.data.len - self.pos) return error.UnexpectedEof;
    }

    pub fn byte(self: *Cursor) Error!u8 {
        try self.need(1);
        const b = self.data[self.pos];
        self.pos += 1;
        return b;
    }

    pub fn leU32(self: *Cursor) Error!u32 {
        try self.need(4);
        const v = std.mem.readInt(u32, self.data[self.pos..][0..4], .little);
        self.pos += 4;
        return v;
    }

    pub fn leI32(self: *Cursor) Error!i32 {
        return @bitCast(try self.leU32());
    }

    pub fn beU32(self: *Cursor) Error!u32 {
        try self.need(4);
        const v = std.mem.readInt(u32, self.data[self.pos..][0..4], .big);
        self.pos += 4;
        return v;
    }

    /// Reads counted bytes; the returned slice aliases `data`.
    pub fn slice(self: *Cursor, n: usize) Error![]const u8 {
        try self.need(n);
        const s = self.data[self.pos..][0..n];
        self.pos += n;
        return s;
    }

    /// Binary string: `u32` byte count then bytes.
    pub fn str(self: *Cursor) Error![]const u8 {
        const n = try self.leU32();
        return self.slice(n);
    }
};

fn untransform32(value: u32) i32 {
    const v: i32 = @bitCast(value);
    return (v >> 1) ^ -(v & 1);
}

pub fn readSstr(a: Allocator, body: []const u8) ![][]const u8 {
    var c = Cursor{ .data = body };
    const version = try c.leU32();
    if (version != 0) return error.InvalidPropData;
    const count = try c.leU32();

    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(a);
    try list.ensureTotalCapacity(a, count);
    for (0..count) |_| {
        _ = try c.slice(16);
        try list.append(a, try a.dupe(u8, try c.str()));
    }
    return list.toOwnedSlice(a);
}

pub const TypeInfo = struct {
    id: u32,
    name: []const u8,
    referents: []i32,
};

pub fn readInst(a: Allocator, body: []const u8) !TypeInfo {
    var c = Cursor{ .data = body };
    const id = try c.leU32();
    const name = try c.str();
    const format = try c.byte();
    const count = try c.leU32();

    const referents = try a.alloc(i32, count);
    errdefer a.free(referents);

    switch (format) {
        0 => {
            for (referents) |*r| r.* = try c.leI32();
        },
        1 => {
            var last: i32 = 0;
            for (referents) |*r| {
                const delta = untransform32(try c.beU32());
                last +%= delta;
                r.* = last;
            }
        },
        else => return error.UnknownReferentFormat,
    }

    return .{ .id = id, .name = try a.dupe(u8, name), .referents = referents };
}

pub const ParentLink = struct { id: i32, parent: i32 };

pub const ParentChunk = struct {
    version: u8,
    subjects: []i32,
    parents: []i32,
};

pub fn readPrnt(a: Allocator, body: []const u8) !ParentChunk {
    var c = Cursor{ .data = body };
    const version = try c.byte();
    if (version != 0) return error.InvalidPropData;
    const count = try c.leU32();

    const subjects = try a.alloc(i32, count);
    errdefer a.free(subjects);
    const parents = try a.alloc(i32, count);
    errdefer a.free(parents);

    var last: i32 = 0;
    for (subjects) |*s| {
        last +%= untransform32(try c.beU32());
        s.* = last;
    }
    last = 0;
    for (parents) |*p| {
        last +%= untransform32(try c.beU32());
        p.* = last;
    }

    return .{ .version = version, .subjects = subjects, .parents = parents };
}

/// A `PROP` chunk that carries one string per instance of its class.
pub const Strings = struct {
    type_id: u32,
    prop_name: []const u8,
    count: usize,
    offsets: []usize,
    blob: []const u8,

    pub fn get(self: Strings, i: usize) []const u8 {
        const start = self.offsets[i];
        const end = if (i + 1 < self.count) self.offsets[i + 1] else self.blob.len;
        return self.blob[start..end];
    }

    pub fn deinit(self: *Strings, a: Allocator) void {
        a.free(self.offsets);
        a.free(self.blob);
    }
};

/// Decode a `String`/`RawString`-typed PROP chunk. Both use `u32 type_id`,
/// binary string name, `u8 binary_type`, `u32 count`, then length-prefixed
/// values.
pub fn readStrings(a: Allocator, body: []const u8, count: usize) !Strings {
    var c = Cursor{ .data = body };
    const type_id = try c.leU32();
    const name = try c.str();
    _ = try c.byte();

    const offsets = try a.alloc(usize, count);
    errdefer a.free(offsets);

    var blob: std.ArrayList(u8) = .empty;
    errdefer blob.deinit(a);

    for (0..count) |i| {
        offsets[i] = blob.items.len;
        const s = try c.str();
        try blob.appendSlice(a, s);
    }

    return .{
        .type_id = type_id,
        .prop_name = try a.dupe(u8, name),
        .count = count,
        .offsets = offsets,
        .blob = try blob.toOwnedSlice(a),
    };
}
