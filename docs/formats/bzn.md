# BZN: maps and saves

Parser: `src/formats/bzn.zig`. Status: all 72 shipped maps (format versions
2102, 2166–2170, 2172, 2173, 2177) parse; object counts and path counts match
their declared values in every file.

## Text header

```
version [1] =\r\n2173\r\nBinaryMode [1] =\r\ntrue\r\n
```

All shipped maps are binary. Text-mode bodies (`name [n] = values`) are not
handled yet.

## Binary body

A flat stream of tagged values, no field names:

```
u32 tag; u32 size; u8 data[size]
```

| Tag | Meaning | Sizes seen |
|---:|---|---|
| 0 | raw bytes (string bodies, opaque 4-byte fields) | any |
| 1 | byte / bool | 1 |
| 2 | fixed char array, NUL-padded | 1–128 (32, 40, 64 common) |
| 3 | u16 | 2 |
| 4 | i32 | 4 |
| 5 | f32 | 4 |
| 8 | u32 (runtime handle) | 4 |
| 9 | vec3 array | 12 × n |
| 11 | 3×4 matrix | 48 |

Strings are usually an `i32` length followed by a tag-0 block.

## Structure

```
header values           fourcc "NONE", game type ("mp-regular"), GUID,
                        map name key, file name x2, i32, bounds min/max vec3,
                        tech tree name, ..., 8 player slots
                        ("player"/"empty", team, colours, start position),
                        "LoadBarGameObject" / "LoadBarGameObjectClass" counts,
                        environment (bounds, ambient colour, background
                        "mbgdk", "ststars.odf", tech tree, default race)
i32 object_count
object_count x:
  u16 n; chars[n] odf          "fdestroy", "dlight", "mafield2"
  i32 sequence                 high bit set
  vec3 position
  i32 team
  chars[40] label              unique: "dlight2219"; missions use these
  u32 handle                   saving process's pointer; ignore
  matrix transform
  class-specific values        not yet decoded (see below)
team / AI state                follows the last object; boundary unknown
chars[40] mission class        "EmptyMission" in every shipped map
u32; chars[64]; chars[64]
bytes map name                 localisation key or literal name
i32
i32 path_count
path_count x:
  bytes[4] (pointer); i32 n; chars[n] name; i32 k; vec3[k] points;
  bytes[4] kind; f32 (0.01); i32 (1)
```

The team records are the last values before the mission class. Team::Load
(0x496430) reads one per team, teams 0-8. In version 2173 each record is
13 values: f32, f32, four f32, f32, i32 (officers), f32, f32, f32, then
i32 colour and i32 minimap colour. The colours are indices into
TeamColor's names (0 "empty", 1 "white", ..., 18 "borg", 19 "federation",
...), which name entries of teamcolor.odf. In a2_fed01, team 8 (the
intro's props) is 0, "empty". Campaign missions (game type 2) tint models
by the colour of their ODF `race` instead (GameObject::GetTeamColor), so
team colours show only on objects without a race there.

Paths include camera positions, patrol routes, build points, cutscene
positions and the outlines of nebula regions.

## Next steps

Class-specific payloads are decoded per ODF `classLabel` (planet, nebula,
asteroid field, craft, ...) in phase 3, with the PDB's `Save`/`Load` methods
as reference. Objects are found by their fixed 8-value header, which is
unambiguous across the corpus.
