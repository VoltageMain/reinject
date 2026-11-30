"""Reference reader for the Luau v9 string-interning table (Roblox build).

    sig[8]  u8 version  u8 types  var count  count * (var len, bytes)

Matches Src/luau/string_table.zig.
"""
import sys

SIG = bytes([0x52, 0x7A, 0x10, 0x4A, 0x5B, 0x32, 0x09, 0xE0])


def varint(b, p):
    r = 0
    s = 0
    while True:
        c = b[p]
        p += 1
        r |= (c & 0x7F) << s
        if (c & 0x80) == 0:
                return r, p
        s += 7


def parse(b):
    assert b[:8] == SIG, "bad signature"
    p = 8
    ver = b[p]
    p += 1
    types = b[p]
    p += 1
    n, p = varint(b, p)
    strings = []
    for _ in range(n):
        ln, p = varint(b, p)
        strings.append(b[p:p + ln])
        p += ln
    return ver, types, strings


if __name__ == "__main__":
    data = open(sys.argv[1], "rb").read()
    ver, types, ss = parse(data)
    print("v", ver, "types", types, "strings", len(ss))
    for i in range(min(10, len(ss))):
        print(i, ss[i][:60])
