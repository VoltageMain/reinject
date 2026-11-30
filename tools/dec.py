"""Reference decoder for the Roblox binary model container (Sober build)."""
import struct
import zstandard as zstd
import lz4.block as lzb


def untransform(u):
    v = u & 0xFFFFFFFF
    return (v >> 1) ^ -(v & 1)


def inflate_chunk(stored, length, body):
    if stored == 0:
        return body
    if body[:4] == b'\x28\xb5\x2f\xfd':
        return zstd.ZstdDecompressor().decompressobj().decompress(body)
    return lzb.decompress(body, uncompressed_size=max(stored, length))


def chunks(d):
    p = 32
    out = []
    while p + 16 <= len(d):
        name = d[p:p+4]
        stored = struct.unpack_from('<I', d, p + 4)[0]
        length = struct.unpack_from('<I', d, p + 8)[0]
        if stored == 0:
            out.append((name, d[p + 16:p + 16 + length]))
            p += 16 + length
        else:
            body = d[p + 16:p + 16 + stored]
            out.append((name, inflate_chunk(stored, length, body)))
            p += 16 + stored
        if name == b'END\x00':
            break
    return out
