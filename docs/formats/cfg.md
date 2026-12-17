# C-dialect configuration: CFG headers, AI plans, formations

Parser/evaluator: `src/formats/cfg.zig`. Used for `*_CFG.h`,
`Dynamic_Localized_Strings.h`, `AI/AIPs/*.aip`, `AI/formations/*.frm` and
`AI/strategic_AI_config.txt` (98 files, no failures).

The engine interprets these at runtime (`IParser`, `Expression` in the map).
Supported: `#include`, `#define NAME expr`, `type name[dims] = expr;` with
`int/float/double/char/bool` and struct types, `struct` definitions,
initialiser lists (stored flat, regrouped by `Config.rows`), arithmetic with
references to earlier names, multi-line strings, adjacent string
concatenation, character literals (`'S'`). Backslashes are literal (no escape
sequences in strings): `".\missions"`.

Known gap in the shipped data: `one_light.h` includes `Light_Definitions.h`,
which does not ship (DirectLights hardware support, unused).
