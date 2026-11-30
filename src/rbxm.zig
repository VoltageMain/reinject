//! Roblox binary model ("rbxm") container reader.
//!
//! Header (little endian, 32 bytes):
//!   "<roblox!"            [8]
//!   0x89 FF 0D 0A 1A 0A   [6]
//!   u16 version
//!   u32 num_types
//!   u32 num_instances
//!   reserved              [8]
//!
//! Chunk record (little endian, 16 bytes) then `compressed_len` payload bytes:
//!   [4]u8 name
//!   u32   compressed_len   0 => payload is stored, length is `len`
//!   u32   len              size after decompression (== stored size if raw)
//!   u32   reserved         always 0
//!
//! Payload compression is zstd (RFC 8878 magic 28 B5 2F FD) or LZ4 block.

const std = @import("std");
const Allocator = std.mem.Allocator;

const lz4 = @import("codec.zig");

pub const Error = error{ InvalidBinary, UnexpectedEof, InvalidChunk, Truncated, OutOfMemory };

pub const magic_header = "<roblox!";
pub const magic_signature = [_]u8{ 0x89, 0xFF, 0x0D, 0x0A, 0x1A, 0x0A };
pub const header_len: usize = 8 + 6 + 2 + 4 + 4 + 8; // 32
pub const record_len: usize = 16;
pub const zstd_magic = [_]u8{ 0x28, 0xB5, 0x2F, 0xFD };

pub const PropType = enum(u8) {
    string = 0x01,
    bool = 0x02,
    int32 = 0x03,
    float32 = 0x04,
    float64 = 0x05,
    udim = 0x06,
    udim2 = 0x07,
    ray = 0x08,
    faces = 0x09,
    axes = 0x0A,
    brick_color = 0x0B,
    color3 = 0x0C,
    vector2 = 0x0D,
    vector3 = 0x0E,
    cframe = 0x10,
    @"enum" = 0x12,
    ref = 0x13,
    vector3int16 = 0x14,
    number_sequence = 0x15,
    color_sequence = 0x16,
    number_range = 0x17,
    rect = 0x18,
    physical_properties = 0x19,
    color3uint8 = 0x1A,
    int64 = 0x1B,
    shared_string = 0x1C,
    raw_string = 0x1D,
    optional_cframe = 0x1E,
    unique_id = 0x1F,
    font = 0x20,
    security_capabilities = 0x21,
    content = 0x22,
    _,
};

/// One decoded chunk: `name` plus its decompressed `data`.
pub const Chunk = struct {
    name: [4]u8,
    data: []u8,

    pub fn is(self: Chunk, comptime n: *const [4]u8) bool {
        return std.mem.eql(u8, &self.name, n);
    }
};

pub const File = struct {
    a: Allocator,
    version: u16,
    num_types: u32,
    num_instances: u32,
    chunks: []Chunk,

    pub fn deinit(self: *File) void {
        for (self.chunks) |c| self.a.free(c.data);
        self.a.free(self.chunks);
    }

    pub fn chunk(self: *const File, comptime name: *const [4]u8) ?Chunk {
        for (self.chunks) |c| {
            if (c.is(name)) return c;
        }
        return null;
    }
};

fn readU16(d: []const u8, o: usize) u16 {
    return std.mem.readInt(u16, d[o..][0..2], .little);
}

fn readU32(d: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, d[o..][0..4], .little);
}

pub fn hasHeader(d: []const u8) bool {
    if (d.len < header_len) return false;
    if (!std.mem.eql(u8, d[0..8], magic_header)) return false;
    return std.mem.eql(u8, d[8..14], &magic_signature);
}

/// Decode `raw` (a chunk payload) into `unc` bytes.
fn inflate(a: Allocator, raw: []const u8, unc: usize) ![]u8 {
    if (raw.len >= 4 and std.mem.eql(u8, raw[0..4], &zstd_magic)) {
        return zstdAlloc(a, raw, unc);
    }
    const out = try a.alloc(u8, unc);
    errdefer a.free(out);
    const produced = lz4.decompress(out, raw) catch {
        // Some writers once declared unc as the destination size but produced
        // a longer stream; fall back to whatever the block yields, capped.
        a.free(out);
        const big = try a.alloc(u8, raw.len * 255);
        defer a.free(big);
        const p = lz4.decompress(big, raw) catch return error.InvalidChunk;
        return a.dupe(u8, p);
    };
    if (produced.len < unc) {
        const out2 = try a.dupe(u8, produced);
        a.free(out);
        return out2;
    }
    return out;
}

fn zstdAlloc(a: Allocator, payload: []const u8, cap: usize) ![]u8 {
    // The frame window can never exceed the decompressed size, so `cap` is a
    // valid and tight-enough upper bound for the decoder's sliding window.
    const win_len: u32 = @intCast(@max(cap, 1024));
    var in: std.Io.Reader = .fixed(payload);
    var d: std.compress.zstd.Decompress = .init(&in, &.{}, .{ .window_len = win_len });
    const out = try a.alloc(u8, cap + win_len + (1 << 17));
    errdefer a.free(out);
    var dst: std.Io.Writer = .fixed(out);
    d.reader.streamExact64(&dst, cap) catch |e| switch (e) {
        error.ReadFailed => return d.err orelse error.Truncated,
        error.WriteFailed => return error.Truncated,
        error.EndOfStream => {},
    };
    const n = dst.buffered().len;
    return a.realloc(out, n) catch out[0..n];
}

pub fn parse(a: Allocator, bytes: []const u8) !File {
    if (!hasHeader(bytes)) return error.InvalidBinary;

    const version = readU16(bytes, 14);
    const num_types = readU32(bytes, 16);
    const num_instances = readU32(bytes, 20);

    var list: std.ArrayList(Chunk) = .empty;
    errdefer {
        for (list.items) |c| a.free(c.data);
        list.deinit(a);
    }

    var off: usize = header_len;
    while (off + record_len <= bytes.len) {
        const name = bytes[off..][0..4].*;
        const stored: u32 = readU32(bytes, off + 4);
        const len: u32 = readU32(bytes, off + 8);
        off += record_len;

        if (stored == 0) {
            if (off + len > bytes.len) return error.UnexpectedEof;
            const copy = try a.dupe(u8, bytes[off..][0..len]);
            try list.append(a, .{ .name = name, .data = copy });
            off += len;
        } else {
            if (off + stored > bytes.len) return error.UnexpectedEof;
            const data = try inflate(a, bytes[off..][0..stored], len);
            try list.append(a, .{ .name = name, .data = data });
            off += stored;
        }

        if (std.mem.eql(u8, &name, "END\x00")) break;
    }

    return .{
        .a = a,
        .version = version,
        .num_types = num_types,
        .num_instances = num_instances,
        .chunks = try list.toOwnedSlice(a),
    };
}
