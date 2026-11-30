//! LZ4 block decompressor (matches lz4.c LZ4_decompress_safe semantics).

const std = @import("std");

pub const Error = error{ Corrupt, Overflow, Truncated };

pub fn decompress(dst: []u8, src: []const u8) Error![]u8 {
    var op: usize = 0;
    var ip: usize = 0;

    while (true) {
        if (ip >= src.len) return error.Truncated;
        const token = src[ip];
        ip += 1;

        var lit_len: usize = token >> 4;
        if (lit_len == 15) {
            while (true) {
                if (ip >= src.len) return error.Truncated;
                const b = src[ip];
                ip += 1;
                lit_len += b;
                if (b != 255) break;
            }
        }

        if (ip + lit_len > src.len) return error.Truncated;
        if (op + lit_len > dst.len) return error.Overflow;
        @memcpy(dst[op .. op + lit_len], src[ip .. ip + lit_len]);
        op += lit_len;
        ip += lit_len;

        if (ip == src.len) break;

        if (ip + 2 > src.len) return error.Truncated;
        const offset: usize = @as(usize, src[ip]) | (@as(usize, src[ip + 1]) << 8);
        ip += 2;
        if (offset == 0 or offset > op) return error.Corrupt;

        var match_len: usize = token & 0x0F;
        if (match_len == 15) {
            while (true) {
                if (ip >= src.len) return error.Truncated;
                const b = src[ip];
                ip += 1;
                match_len += b;
                if (b != 255) break;
            }
        }
        match_len += 4;

        if (op + match_len > dst.len) return error.Overflow;
        var ref = op - offset;
        var n = match_len;
        while (n > 0) : (n -= 1) {
            dst[op] = dst[ref];
            op += 1;
            ref += 1;
        }
    }

    return dst[0..op];
}
