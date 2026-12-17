# ODF: object definitions

Parser: `src/formats/odf.zig`. Status: all 1,101 files parse and resolve
(includes expanded); 3 files have data typos the game tolerates.

- `key = value(s)`, keys case-insensitive; values are quoted strings or bare
  tokens (numbers like `13.0`, `.5`, `1.0f`), separated by spaces, commas or `;`.
- Values continue on following lines until the next `key =` (hardpoint lists,
  weighted build lists).
- Comments: `//`, `/* */`, and any line starting with `#` other than `#include`.
- `[GameObjectClass]` section headers appear in 16 files and are ignored.
- `#include "name.odf"` is textual; files are found by base name across all
  `odf/` subfolders (no name occurs twice). Later keys override earlier ones.
- Known typos: a comment with a single `/` (FluidicNebula.odf), a stray quote
  (`"SpecialAttack"t"`, special.odf), an unterminated string (wholowav.odf).
  Unterminated strings run to end of line.
