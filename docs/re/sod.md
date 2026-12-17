# SOD models

## Texture coordinate orientation

SOD texture coordinates are used as stored, with v counting from the top of
the picture (rows uploaded top first; Storm3D's TGA reader honours the
origin bit the same way: ReadHeaderTGA 0x63ff90, ReadPixelDataTGA_Internal
0x642920).

- **Check.** Sampling the loader's own output across all twelve cube edges
  gives mean colour differences of 0.2–2.4 for Mbg02 (atlas, bottom-up TGA)
  and 0.6–2.3 for MbgBaku (six top-down TGAs).
- **A pitfall.** sod2obj writes OBJ `vt` as 1 − v (the OBJ convention).
  Analysing those files as raw SOD values once suggested the opposite, and
  a "flip v" change briefly broke the skies.

## Background boxes without a SOD (CreateBackgroundDatabase 0x591240)

Starfield_Load_Background_Geometry (0x590c30) takes a name with `.sod` as a
SOD, with its textures clamped (ClampTexturesRecursive). Any other name
(e.g. fed01's `mbgaqu`) gets a box built in code.

- **Faces.** Six faces (CreateBackgroundFace 0x590f10), mesh `bgm%i`,
  texture `"%s%i"`: `<name>0`…`<name>5`. Address mode 3 (clamp), material
  "opaque".
- **Face order** (jump table 0x591220): +z, +x, −z, −x, +y, −y. Each face
  is a ±100 square.
- **Corners.** Top-left, top-right, bottom-right, bottom-left, with
  texture coordinates (0,0), (1,0), (1,1), (0,1), drawn as triangles
  0-1-2 and 0-2-3.
- **Orientation.** v counts from the top, as for SOD meshes. Mean edge
  differences:

  | Sky | v from the top | v from the bottom |
  |---|---|---|
  | mbgaqu | 0.5 | 4.4 |
  | mbgdk | 0.3 | 1.2 |
  | mbgred | 0.6 | 1.3 |

mapview used to retexture the MbgBaku SOD box for such names. That box uses
only the middle 75% of each picture, which gave fed01 its vertical seam.
It now uses `armada.model.backgroundBox`.

## Blending and colour of old-format meshes

Files before Storm3D 1.7 name a texture material instead of a render
material. Its three mode bytes are nearly always 2,1,2; glowing effects
(the mining beam's "Wtractor", plasma, gates, shield effects) have 2,2,2,
and opensa2 draws a mode-2 middle byte additive (`model.meshBlend`).

Lighting model 0 (unlit) materials are glows and beams with a colour in
their diffuse ("glow_orange", "warp_fed", the mining beam's blue
"add_orebeam"): opensa2 colours unlit parts by that diffuse (or the team
colour for "team..." materials) instead of white.

