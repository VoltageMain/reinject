# Sober client reverse-engineering notes

State captured against Sober **1.8.0**, Roblox client **2.745.1142** on
2026-11-30 (client build id `89fb969df2888c74c70e2a8ee1938ef4a64d065e`,
same as `sober` / `libloader.so` / `libbadcpu.so` - all one stripped binary).

## Process tree

```
flatpak run org.vinegarhq.Sober
  bwrap --args 76 -- sober        # outer sandbox
    bwrap --args 76 -- sober
      sober  (/app/bin/sober)     # launcher, 1 thread
        Main (65 threads)    # the actual engine
```

The engine runs as comm `Main`, `exe -> /app/bin/sober`, from an anonymous
executable mapping:

```
559699f52000-...  r--p  00000000  /memfd:sober (deleted)   # headers + .rodata
...-...           r-xp  001e6000  /memfd:sober (deleted)   # .text (5.4 MiB)
...-...           rw-p  00720000  /memfd:sober (deleted)   # .data/.bss + JIT
```

`sober` unpacks itself into a `memfd:sober` and re-executes; the on-disk
file is the same ELF with a real section header for `.text` at offset
`0x1e5740`/vaddr `0x1e6740` (== the live `r-xp`), so static analysis of the
on-disk binary matches the live image once mapped at base `+0x1e6740`.

## Reading the live image

`/proc/<pid>/mem` is denied even though the reader shares the uid
(`/proc/<pid>/fd`, `/proc/<pid>/map_files` are denied too - sealed /
`PR_SET_DUMPABLE` cleared by the launcher). `process_vm_readv(2)` is **not**
blocked and returns the bytes:

```
tools/dump_client.py <pid> out.bin   # elides pairs of readv per mapping
tools/readmem.py <pid> 0xADDR N      # single readv window
```

Copying `sober`, `libloader.so`, `libbadcpu.so` out of the flatpak and
mapping at base `0x7f...a600000` reproduces the same offsets, so the on-disk
`libloader.so` can be disassembled for the runtime glue.

## LD_PRELOAD vs LD_AUDIT

`LD_PRELOAD` is scrubbed before `execve` of the engine. `LD_AUDIT` is not -
`libaudit_esp.so` is loaded into `Main` and its `la_version` / `la_objopen`
fire. The audit trampolines (`la_symbind64`) are usable for function
interposition; there is no exported symbol table (`nm` says "no symbols",
the loader stomps `DT_SYMTAB`/section headers), so any hook has to be
address-based, found by pattern or by walking `.dynamic`'s
`DT_*` tables at runtime.

The platform hand-off is direct: after `dlopen` of the engine payload the
loader calls the engine entry through an indirect slot (the `call *%rax`
in the loader's `_init` prologue). Every native function the Roblox VM can
call is reachable from there - this is the natural place to install an
`LD_AUDIT`-driven `la_symbind` or a trampoline on that indirect call.

## Executor-grade surface that already runs without native code

Everything below is Rojo / `.rbxm`-injectable - a place file or a
`DataModelPatch` payload - so before touching the native VM it can be
exercised from the engine itself:

- `[channel]` is the Lua/luau error stream (the shader cascade at boot
  proves the engine is compiling injected Luau).
- `RobloxChannel`, `DataModelPatchConfigurer`, `getCachedPatch` /
  `applyLocalAssetPatch` -> `UniversalApp.rbxm` is the supported patch hook
  (`DataModelPatch_Local` / OTA backups in `appData/OTAPatchBackups`).
- The recovered `UniversalApp` Sources are Luau **bytecode v9**
  (`52 7a 10 4a 5b 32 09 e0 09 03 ...`), string-interning table first
  (`src/luau/string_table.zig` decodes it).

## Options for the inject path (decide before writing native code)

1. **Native `LD_AUDIT` shim** - find the `lua_State`/`Proto` allocator and
   `luau_execute` inside the stripped `/memfd:sober` image (signature scan
   over `.text`), trampoline it. Requires patching Hyperion-instrumented
   Roblox on Android - exactly what the anti-cheat exists to stop.
2. **Lua-level / Rojo route** - ship the executor entry as a patched
   `UniversalApp`/`DataModelPatch` payload and let the engine's own Luau
   runtime evaluate it. No native VM hook, no memory patcher, no
   anti-cheat bypass; the recovered bytecode from (the `extract` command)
   is the vehicle.

The native path (1) is deliberately not built: it is the Hyperion/Byfron
anti-cheat bypass. It is against the Roblox terms and carries real account risk.

The format work above (container decode, `INST`/`PRNT`/`PROP` layout, Luau v9
string table) is the safe, useful part and stands on its own for
tooling that reads models *you* ship.
