# Developing opensa2

Build modes: plain `zig build` is an unoptimised Debug build, several
times slower (fine for a debugger, choppy to play). **ReleaseSafe** is
optimised and keeps Zig's runtime checks (bounds, overflow, null and
error unwraps), so bugs stop with a stack trace: the one to play and
test with. **ReleaseFast** drops those checks, for builds handed to
other players.

## Testing builds

`-Ddebug` (with any build mode, e.g. `zig build -Doptimize=ReleaseSafe
-Ddebug`) adds developer helpers for testing by hand; normal builds leave
them out. In a mission, open the chat box (Enter) and type:

| Command | Effect |
| --- | --- |
| `/peace` | your units and the others no longer fire at each other unordered (toggle) |
| `/god` | your units take no damage (toggle) |
| `/fast` | builds and station construction go 20 times faster (toggle) |
| `/techall` | the tech tree allows everything (toggle) |
| `/reveal` | no fog of war (toggle) |
| `/res` | tops every resource up to at least 10000 |
| `/spawn <odf> [team]` | puts an object at the mouse (team 2 by default) |
| `/colonize` | colonises the selected planets for you |
| `/hurt [percent]` | takes shields and that much hull (50) off the selection |
| `/perf` | reports frames per second, the worst frame and simulation step times once a second (toggle) |

Any other `/` text lists the commands. The switches stay on across
loading. In the game (opensa2), Ctrl+Shift+F5 saves the running mission
to `save/quick.sav` and Ctrl+Shift+F9 loads it again.

The game's hotkeys come from the install's `Input.map`, as in the
original: orders (A attack, S stop, E scout, R repair, ...), building
(F1, F2, ... on a selected builder), special weapons, alert levels and
autonomy (keypad), the palette menus (B build, C orders, N AI, F
formations, V trade), Ctrl+A select all, Alt+O objectives, Ctrl+V reset
view and Caps Lock for the tactical camera. The select-next keys ([ ] , .
/ and \\ to cycle the camera over the selection), the camera keys
(Ctrl+Up/Down zoom, Ctrl+Left/Right turn in the tactical view, Home to
your start) and Alt+G for the grid modes work as in the original too.

The viewer keys and overlays that the game does not have are also
debug-only, on Ctrl+Shift so they stay clear of the game's hotkeys: H
help, D debug text, P paths, K markers, M models, S sprites, B
background, A animation; and the move target's cross, the red error
line and our text for refused build orders.

## Pointing at your install

Every tool finds the game the same way:

1. `--data <path>` on the command line,
2. the `OPENSA2_DATA` environment variable,
3. the folder the executable is in, so you can drop `opensa2.exe` into
   your game's folder and run it from there,
4. common install locations (Windows only, e.g.
   `C:\Program Files (x86)\Activision\Star Trek Armada II`).
5. the game only: the folder chosen in its folder picker before
   (`install.txt` in opensa2's own folder); with none, Windows asks.

## Tools

### a2dump: inventory the install

```sh
zig build a2dump -- --data "C:\Program Files (x86)\Activision\Star Trek Armada II"
zig-out/bin/a2dump --json > research/inventory.json
zig-out/bin/a2dump --list sod        # every file of one format
```

Walks every file, identifies its format from its magic number or extension,
and reports counts, sizes, SOD mesh versions, and the roadmap phase in which
each format gets a parser.

### sodview and mapview: look at the game's data

```sh
zig build sodview -- Fdestroy          # or zig-out/bin/sodview [--data <install>] [model]
zig build mapview -- mp02eye           # or zig-out/bin/mapview [--data <install>] [map]
```

`sodview` browses every model with textures, LODs and hardpoints
(Left/Right: next/previous, L: cycle LOD, H: hardpoints). `mapview` places a
map's objects with their models and draws its paths (Left/Right: next map,
M/P/K: models/paths/markers). Both: drag to rotate, right-drag to pan, wheel
to zoom; help is F1 in sodview and Ctrl+Shift+H in mapview (debug builds).

### map2json: index the original engine

The 1.1+ patch ships `armada2.map`, the linker map of `Armada2.exe`: every
function and global with its address and source object file.

```sh
zig-out/bin/map2json --data <install> \
    -o research/armada2.symbols.json \
    --summary research/armada2.modules.md
zig-out/bin/map2json --data <install> --class ScriptInterfaceImp
```

`research/` is git-ignored on purpose. See [docs/re/README.md](docs/re/README.md)
for the reverse-engineering workflow and rules.

## Layout

```
src/main.zig       the game's entry point, opensa2 (zig build opensa2): the
                   command line only; nothing imports it
src/app/           the game: startup, the window's callbacks, the main menu,
                   videos, screen flow, missions, saves, input
src/frontend/      its screens: setup, options, single player, save/load, ...
src/play/          a map, mission or game running in a window (module "play",
                   src/play/root.zig): the game runs its missions in it,
                   mapview runs it on its own
src/               engine library (module "armada", src/root.zig)
  install.zig      locating the game install
  files.zig        reading the install's files whatever their case
  formats/         file format detection and parsers
  sim/             the game simulation (World in world.zig, its methods
                   by topic: combat.zig, mining.zig, ...)
  re/              reverse-engineering helpers: map file parser, demangler
src/tools/         the other programs (mapview, sodview, missioninfo, a2dump, ...)
docs/              roadmap, format notes, RE workflow
```
