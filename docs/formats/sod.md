# SOD: Storm3D models

Parser: `src/formats/sod.zig`. Status: 458 of 459 shipped files parse to the
last byte; the remaining one (`Wviracod.SOD`, version 1.0) is unused by the game.

## Versions

| Magic | Version | Files | Notes |
|---|---|---:|---|
| `StarTrekDB` | 1.00 | 1 | Unsupported: no node type field, different mesh layout. |
| `StarTrekDB` | 1.20 | 11 | Old mesh layout (below); no animation sections. |
| `StarTrekDB` | 1.40, 1.50 | 11 | Texture-material table; no animation references. |
| `Storm3D_SW` | 1.60 | 60 | Texture-material table. |
| `Storm3D_SW` | 1.70 | 38 | Meshes name a render material and a texture; refs without time offset. |
| `Storm3D_SW` | 1.80 | 46 | Baseline Storm3D layout. |
| `Storm3D_SW` | 1.90, 1.91, 1.92 | 31 | Extra lighting-material byte; 1.91 adds alternate texture, 1.92 a u16 after it. |
| `Storm3D_SW` | 1.93 | 261 | Texture list with per-texture flags (bump maps). |

## Layout

All little-endian. `ident` = `u16 length` + bytes (not NUL-terminated).

```
char[10] magic                 "Storm3D_SW" | "StarTrekDB"
f32      version

if StarTrekDB or version <= 1.6:
  u16 count; count x texture material:
    ident name; ident texture; f32 unknown (usually 0); u8 mode[3] (usually 2,1,2)

u16 count; count x lighting material:
  ident name
  f32 ambient[3], diffuse[3], specular[3]
  f32 specular_power
  u8  lighting_model            0..3
  u8  flag                      Storm3D >= 1.9 only (0 on "team" materials)

u16 count; count x node:
  u16 type                      0 null/hardpoint, 1 mesh, 3 sprite, 12 emitter
  ident name
  ident parent                  empty for roots
  f32 transform[12]             row-major 3x3 then translation
  payload:
    type 0, 3: none
    type 12:   ident emitter    (name in the sprite tables)
    type 1:    mesh (below)

if version > 1.2:
  u16 count; count x animation channel:
    ident node; u16 key_count; f32 period; u16 kind
    kind 0: key_count x f32[12]  (transform keys)
    kind 5: key_count x f32      (scalar keys)

if Storm3D:
  u16 count; count x animation reference:
    u8 kind; ident node; ident animation
    f32 time_offset              version >= 1.8 only
```

### Mesh (version >= 1.4)

```
ident material                  >= 1.7: render material (opaque, default,
                                additive, wormhole, alphathreshold);
                                older: a texture-material name
if Storm3D >= 1.93:
  u32 flags                     4 normal, 6 with bump map, 0 rare
  u32 count; count x { ident texture; u32 texture_flags }   0x200 = bump map
elif Storm3D >= 1.7:
  ident texture
if Storm3D >= 1.91: ident alternate_texture   usually empty; "<texture>b" on 9 ships
if Storm3D >= 1.92: u16 (always 0)
u16 vertex_count; u16 texcoord_count; u16 group_count
f32[3] x vertex_count
f32[2] x texcoord_count
group_count x { u16 face_count; ident lighting_material;
                face_count x 3 x { u16 vertex; u16 texcoord } }
u8  cull                        1 = cull back faces (in software); else two-sided
u16 count; count x u16          extra vertex indices; non-empty in 2 files
```

### Mesh (version 1.2)

```
ident texture_material; ident lighting_material
u16 vertex_count; u16 polygon_count; u16 texcoord_count
f32[3] x vertex_count; f32[2] x texcoord_count
polygon_count x { u16 n; n x { u16 vertex; u16 texcoord } }
```
No cull byte. The parser fan-triangulates polygons.

## Conventions

- Storm3D is left-handed with clockwise front faces (Direct3D style). Mirroring Z
  gives a right-handed frame with counter-clockwise front faces, so the vertex
  order stays as stored (verified on `Default.SOD`, a closed cube).
- LOD groups are nodes named `LOD1`, `LOD2`, ... (1 = most detailed), or mesh
  nodes named `lod1`/`lod2` directly.
- Typical ship hierarchy: `Scene Root` > ship > `Geometry` (LODs),
  `hardpoints` (`hp01`...), `Damage` (`Shield`, `Engines`, `Life`, ...),
  `lights` (sprite nodes such as `redstrobe`).

## Corpus statistics

6,749 null nodes, 1,633 meshes, 3,178 sprites, 444 emitters; 1,298 transform
channels and 77 scalar channels. No face index is out of range anywhere.

Credit: version differences cross-checked against Open Armada's notes
(codeberg.org/bomret/open-armada).
