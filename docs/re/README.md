# Reverse-engineering workflow

## What we have

The 1.1+ patched game ships two debugging aids next to `Armada2.exe`:

- `armada2.map`: MSVC linker map. Every public and static symbol, its
  address, and the `.obj` it came from (788 object files, 1,135 classes,
  15,933 functions).
- `Armada2.pdb`: full debug symbols, including types and class layouts.

## Rules

1. **Never commit game files or anything derived from them.** Symbol dumps,
   inventories, extracted assets and Ghidra projects go in `research/`, which
   is git-ignored.
2. **Write behaviour, not code.** Use the original to learn *what* the engine
   does (formulas, constants, order of operations), then write our own
   implementation. Don't transcribe decompiler output into the repo.
3. **Record findings in prose** under `docs/formats/` and `docs/engine/`,
   citing the original function name and address so others can check.

## Getting started

```sh
zig build
zig-out/bin/map2json --data <install> -o research/armada2.symbols.json \
                     --summary research/armada2.modules.md
zig-out/bin/map2json --data <install> --class ScriptInterfaceImp
```

`armada2.modules.md` lists object files by size and classes by member
count. It is the best map of the original engine's subsystems.

## Ghidra

1. Create a project in `research/ghidra/` and import `Armada2.exe`.
2. Before analysis: *File → Load PDB File...* and pick `Armada2.pdb` (on
   Linux/macOS, use the PDB loader that ships with recent Ghidra).
3. Run auto-analysis. Class names, method names and most struct layouts
   come from the PDB.
4. Priority classes: `ScriptInterfaceImp`, `GameObject`, `Craft`,
   `CraftProcess`, `Weapon`, `Ordnance`, `Team`, `Strategic_Map`,
   `ST3D_GraphicsEngine`, and `NetOrder*` (lockstep protocol).
5. Mission DLLs can be imported into the same project. Their imports are
   empty apart from KERNEL32; every engine call is a virtual call through
   `g_pSI`, so the `ScriptInterfaceImp` vtable layout decodes them.
