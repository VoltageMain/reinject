# reinject

This is a research prototype. It does not hook a running Roblox process yet. It
focuses on the hardest, most format-specific part: understanding the binary
models Sober's client unpacks and recovering the Luau that ships inside them.

## What works

`reinject` decodes the compressed Roblox binary model (`.rbxm`) container used
by Sober and extracts every script source it contains, writing one `.luau` file
per `ModuleScript`/`LocalScript`/`Script`.

Verified against the models bundled with the installed Sober build
(`1.8.0`, client `2.745.1142`):

| model | classes | instances | scripts | time |
|---|---|---|---|---|
| `Ring.rbxm` | 1 | 1 | 0 | 0.02 s |
| `CrossExpVoiceDataModelPatch.rbxm` | 2 | 1657 | 1587 | 0.45 s |
| `UniversalApp.rbxm` | 3 | 5349 | 4703 | 13.3 s |
| `InExperience.rbxm` | 4 | 36964 | 34225 | 14.7 s |

The recovered payloads are the client's compiled Luau (string and flag
constants are coherent: function/flag names appear in order). They are the
"internal" scripts the executor experiment is about.

## Format

Header (little endian, 32 bytes):

```
"<roblox!"            8
89 FF 0D 0A 1A 0A      6
u16 version
u32 num_types
u32 num_instances
reserved              8   (must be zero)
```

Chunks follow, each a 16-byte record then its payload:

```
[4]u8 name            META SSTR INST PROP PRNT HASH SIGN END0
u32   compressed_len  0 => payload stored verbatim (length = len)
u32   len             payload length after decompression
u32   reserved        (must be zero)
u8    payload[...]
```

`compressed_len != 0` payloads are a zstd frame (magic `28 B5 2F FD`) or uplifted
LZ4. `SSTR` is the shared-string pool. `INST` declares a class and the referents
of its instances; the referent array is either a plain little-endian i32 or big-endian zigzag + delta (formats 0 and 1). `PRNT` links
instances to parents. `PROP` assigns a property to every instance of a class.

String properties (`Name`, `Source`) are stored as `u32 length` + bytes, one per
instance, with no count in the chunk: the count is the class's instance count.
`Source` uses binary type `0x1d`; a model that ships no `Source` has the class's
code stripped (as in `Ring`, which is a mesh).

## Usage

```
zig build -Doptimize=ReleaseSafe

reinject info    model.rbxm
reinject extract model.rbxm outdir/
```

Sources land in `outdir/<instance index>-<name>.luau`.

The models live inside Sober's data directory:

```
~/.var/app/org.vinegarhq.Sober/data/sober/appData/OTAPatchBackups/
~/.var/app/org.vinegarhq.Sober/data/sober/packages/x86_64/com.roblox.client/base.apk  (assets/ExtraContent/models)
```

`tools/dec.py` is a Python reference of the container codec, used to validate
the Zig reader.


## Luau bytecode (v9)

The extracted `Source` payloads are the client's compiled Luau, bytecode
version 9 (signature `52 7a 10 4a 5b 32 09 e0`), with a string-interning table:

```
sig[8]  u8 version(=9)  u8 types(=3)
var count
count * ( var len, bytes )
```

`src/luau/string_table.zig` reads that table; `tools/luau_strings.py` is the
reference and is cross-checked against it (identical counts on every fixture,
e.g. `bundled` 107224, `Language` 309, `EngineInterface` 36).

## Status

Done: container reader (all four encoding variants behind `rbxm.parse`),
instance tree builder, per-script extraction, and the Luau v9 string-interning
table on every recovered script.

Next milestone: the inject path into the live Sober process. Sober already
loads an `LD_AUDIT` library into the client (`/app/bin/libloader.so`,
`/app/bin/libbadcpu.so`), while `LD_PRELOAD` is patched, so an audit shim is the
entry point: hook `la_version`/`la_objopen`, locate the client's Luau runtime it
loads, and register an `executor` table. That runtime hook is not part of this
prototype yet.
