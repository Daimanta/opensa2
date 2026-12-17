# File formats

Every engine data format in a retail/GOG 1.2 install (6,864 files, 731 MB),
with parser status from `a2dump --parse`. Details per format are in the
linked notes.

| Format | Files | Parser | Result | Notes |
|---|---:|---|---|---|
| ODF object definitions | 1,101 | `odf.zig` | all parse and resolve; 3 data typos | [odf.md](odf.md) |
| CFG headers (`*_CFG.h`, strings) | 4 roots + includes | `cfg.zig` | all parse; 1 missing optional include | [cfg.md](cfg.md) |
| AI plans, formations (`.aip`, `.frm`) | 94 | `cfg.zig` | all parse | [cfg.md](cfg.md) |
| TGA | 2,115 | `tga.zig` | all decode, pixel-verified | [images.md](images.md) |
| BMP | 603 | `bmp.zig` | all decode, pixel-verified | [images.md](images.md) |
| PAL / ACT palettes | 2 | `palette.zig` | all decode | [images.md](images.md) |
| SOD models (11 versions) | 459 | `sod.zig` | 458 parse exactly; 1 unused v1.0 file | [sod.md](sod.md) |
| BZN maps (9 versions) | 72 | `bzn.zig` | all parse; objects, mission, paths | [bzn.md](bzn.md) |
| TT tech trees | 38 | `tt.zig` | all parse | [text-formats.md](text-formats.md) |
| SPR sprite tables | 32 | `spr.zig` | all parse | [text-formats.md](text-formats.md) |
| `Input.map`, `label.map`, `events.dat` | 3 | `blocks.zig` | all parse; 6 unterminated strings in events.dat | [text-formats.md](text-formats.md) |
| GUI layout `misc/gui_*.cfg` | 8 | `odf.zig` | all parse | [text-formats.md](text-formats.md) |
| WAV | 1,844 | (phase 4) | standard RIFF | |
| Bink video | 92 | (phase 4, FFmpeg) | | |
| Mission scripts (PE DLLs) | 72 | (phase 5) | | see below |

Not engine data: the exe/DLLs, `Armada2.pdb`, `armada2.map` (used by
`map2json`), help HTML, readmes, `gamespy.cfg`, icons.

## Mission scripts

Each campaign mission is a pair of 32-bit DLLs: `a2_<race><nn>S.dsl` and
`a2_<race><nn>R.drl`. They export `ScriptInit` and `ScriptExtendInterface`,
rule functions (`StartMission`, `WinMissionScript`, ...) and rule state
(`hot_int`, `hot_float`, `timer_int`, `dirty_int`), and import only
`KERNEL32.dll`. All engine access goes through the exported global
`g_pSI` (`ScriptInterface*`).
