# opensa2 plan

The plan for an open-source reimplementation of Star Trek: Armada II in Zig
that runs the original game data natively on modern Windows, Linux and macOS.
Checkboxes track progress; findings that change the plan get written here.

## 0. Where things stand (December 2026)

- **Playable.** `opensa2` runs the original shell (main menu, options,
  single player, instant action setup, save/load, Admiral's Log) and the
  game: instant action against the original's computer players (AIP
  build plans, strategic map, fleets) and all 36 campaign missions, whose
  own scripts run in a built-in x86 interpreter on any host. Interface,
  hotkeys, sound, music, voice-overs and Bink cutscenes come from the
  install.
- **Done in depth:** economy and construction, tech tree, research,
  crew, officers, trading, colonisation, special weapons, nebulae,
  wormholes, warp, fog of war, the race HUDs (widescreen too), damage and
  shields (Craft::DamageAlloc), weapon firing, the craft death sequence,
  shipyard output, repair, unloading and wormhole queues.
- **Open, in order:** ship behaviour
  in combat (targeting, chasing, retreat); research upgrades' effects
  (team shield/weapon/speed modifiers); the remaining combat visuals
  (phaser flare, ordnance lights); multiplayer (not started); macOS and
  Linux visual checks.

The sections below record how we got here.

## 1. What the original game is made of

Established by inspecting a 1.2-patched install with `a2dump` and `map2json`:

- **Engine:** Storm3D on Direct3D 8, by Mad Doc Software, with Battlezone
  heritage (the `.bzn` map format, `BinaryMode` headers).
- **Debug symbols ship with the game.** `Armada2.pdb` (full types) and
  `armada2.map` (24,573 symbols, 15,933 functions, 788 object files, 1,135
  classes). The original engine's structure is effectively documented.
- **Data:** 6,864 files, 731 MB:

  | Format | Files | Difficulty |
  |---|---:|---|
  | ODF object definitions (text) | 1,102 | easy |
  | `*_CFG.h` engine tunables (C defines) | 10 | easy |
  | TGA / BMP / PAL images | 2,115 / 603 / 2 | easy |
  | WAV audio | 1,844 | easy (library) |
  | SPR, TT, AIP, Input.map, etc. (text) | ~450 | easy–medium |
  | SOD meshes, 11 format versions | 459 | hard |
  | BZN maps (all binary) | 72 | hard |
  | Bink video | 92 | library (FFmpeg) |
  | Mission scripts (Win32 DLLs) | 72 | see phase 5 |

- **Campaign missions are native code.** Each mission is a pair of 32-bit
  DLLs (`.dsl` + `.drl`) exporting `ScriptInit`, `ScriptExtendInterface`,
  rule functions and rule state (`hot_int`, `timer_int`, ...). They import
  only KERNEL32 and reach the engine solely through the global `g_pSI`
  (`ScriptInterface*`). `ScriptInterfaceImp` has 371 virtual methods with
  readable names (`Attack`, `Patrol`, `Cloak`, `CountStations`, ...).
- **Prior art:** [Open Armada](https://codeberg.org/bomret/open-armada)
  reimplements Armada I (Godot/C#). Armada I and II share ODF, SOD, BZN and
  RTS_CFG, so it is a useful cross-check for formats and behaviour.

## 2. Ground rules

1. **Ship no game assets.** Read everything from the player's own install.
   Nothing derived from game files is committed (`research/` is ignored).
2. **Write behaviour, not code.** Use the PDB/map/disassembly to learn what
   the engine does; implement it ourselves. No decompiler output in the repo.
3. **Data-compatible first, binary-compatible later or never.** Existing
   data and mods must load and play the same. Matching the exe's memory
   layout is a non-goal.
4. **Deterministic simulation from day one.** Fixed tick rate, seeded RNG,
   no hash-map iteration order in the sim, render separated from sim.
   Lockstep multiplayer (`NetOrder`) and replays (`ReplayFile`) need it.
5. **Every parser runs against the whole install.** `a2dump --parse` is the
   regression test: every file of a supported format must parse.
6. **Parsers are lenient where the game is.** The original tolerated sloppy
   data (missing includes, junk header bytes); we accept what it accepted and
   report the oddity as a warning instead of failing.

## 3. Technology

| Concern | Choice |
|---|---|
| Language | Zig 0.17.1 |
| Window, input, audio device | SDL3 (via a Zig build package) |
| Rendering | sokol_gfx or SDL_GPU (Metal / D3D11 / Vulkan / GL) |
| Audio mixing | SDL3 audio or miniaudio + own positional mixer |
| Video | FFmpeg libavcodec for Bink (optional build feature) |
| Math | own small `@Vector` lib; fixed-point candidates inside the sim |
| Mission scripts | native ScriptInterface + PE loader (phase 5) |
| Build | `build.zig`, cross-compiles to all three OSes; CI on each |

## 4. Repository layout

```
src/
  root.zig          engine library, module "armada"
  install.zig       locating the game install
  formats/          one file per data format (sniff, odf, cfg, sod, bzn, ...)
  re/               reverse-engineering helpers (map file, demangler)
  sim/              (phase 3) deterministic simulation
  render/           (phase 2) renderer
  ui/  script/  net/
  tools/            the programs: opensa2, mapview, sodview, missioninfo, ...
docs/
  PLAN.md           this file
  formats/          one note per format
  re/               reverse-engineering workflow
```

## 5. Phases

### Phase 0: tooling and research (done, except the manual Ghidra pass)

- [x] Repo, `build.zig`, CI on Windows/Linux/macOS
- [x] Install discovery (`--data`, `OPENSA2_DATA`, the executable's folder, default locations)
- [x] `a2dump`: inventory and format identification of the whole install
- [x] `map2json`: symbol index, module and class summary from `armada2.map`
- [ ] Ghidra project with `Armada2.pdb`; class layouts of `GameObject`,
      `Craft`, `Weapon`, `ScriptInterfaceImp` (manual, see docs/re)
- [x] Choose a license: GPL-3.0-or-later (LICENSE)

### Phase 1: formats (done)

Goal: every engine data file in the install parses into Zig structures, and
`a2dump --parse` proves it.

- [x] **ODF**: tokenizer, multi-line values, comments, `#include` across
      subfolders, case-insensitive keys, last-wins overrides, typed access.
      1,101/1,101 resolve.
- [x] **C-dialect configs**: one interpreter (`cfg.zig`) for `*_CFG.h`, the
      string table, `.aip` AI plans, `.frm` formations and the strategic AI
      config: declarations, expressions, structs, flat initialisers, includes.
- [x] **Images**: TGA (incl. RLE, colour-mapped), BMP, PAL/ACT to RGBA8;
      pixel-verified against Pillow.
- [x] **SOD**: both header families, versions 1.2–1.93: materials, node
      hierarchy, meshes (textures, bump maps, groups, culling), emitters,
      sprites, animation channels and references. 458/459 (the 1.0 file is
      unused). `sod2obj` exports models; geometry checked visually.
- [x] **BZN**: tagged-value tokenizer, header, object records (ODF, position,
      team, label, transform), mission class, named paths. 72/72.
      Class-specific payloads stay raw until phase 3.
- [x] **Text formats**: TT tech trees, SPR sprite tables, brace-block files
      (`Input.map`, `label.map`, `events.dat`), GUI `.cfg` (ODF syntax).
- [x] **a2dump --parse**: every parser over every file; exit 1 on failure.
- [x] Format notes in `docs/formats/`.
- [ ] Cross-file validation: tech-tree and BZN ODF names exist, SOD texture
      names resolve to TGAs, sprite-node sprites exist, events' sounds exist.
- [ ] BZN class-specific payloads (with Ghidra; moves into phase 3 if needed).
- [ ] Text-mode BZN bodies (no shipped file uses them; needed for mods/saves).

Exit criterion: zero parse failures across the install. **Met.**

### Phase 2: viewers (done)

- [x] Renderer foundation (`src/render/`): sokol_gfx with hand-written
      HLSL/GLSL/MSL shaders (no shader-compiler binary needed), texture cache
      with CPU mipmaps, pipelines for opaque / alpha-test / additive and
      culled / two-sided, debug lines, orbit camera.
- [x] Asset layer (`src/assets/`): texture lookup in `Textures/RGB`
      (case-insensitive, numbered planet variants), SOD -> model with baked
      node transforms, LOD selection, smooth normals, batches per texture and
      lighting material, hardpoints. Handedness: mirror Z, keep winding.
- [x] `sodview`: browse all 458 models; LOD cycling, hardpoints, grid.
- [x] `mapview`: BZN objects placed with their ODF's model (`baseName`, else
      the ODF name; `dont_load_SOD`, `scaleSOD`), markers for the rest, paths.
      All 34,695 map objects resolve.
- [x] Visual check on Windows (D3D11).
- [ ] Visual check on macOS (Metal) and Linux (GL).
- [x] Sprites: sprite library from all `.spr` files (reference sizes,
      blend materials, sprite nodes; numbered node names like
      `redstrobe_1_2` fall back to `redstrobe`), static camera-facing
      billboards. Model lights in both viewers (3,157 of 3,165 nodes
      resolve); asteroid fields in `mapview` (placement approximated).
      Damage sprites (under a model's `Damage` node) are hidden by default;
      `sodview` shows them with D. Verified on Windows.
- [x] Sprite animations: `draw` (strobe blinking) and `colour` cycling,
      step or linear, looping. Flipbook `offset`/`width` fields not yet.
- [x] Map background and starfield in `mapview`: the header names a
      background (own SOD such as `mbg02.sod`, or a six-texture set such as
      `mbgdk` drawn on the MbgBaku box) and a starfield ODF whose
      `bstar.N`/`mstar.N` weights pick star sprites; counts and sizes from
      ART_CFG.h. Drawn first, rotation-only view, no depth.
- [x] Particle emitters: `@emitter` definitions (spray, cloud) on SOD
      emitter nodes, stateless particles computed in the vertex shader
      (static buffers). 444 emitter nodes, all resolve; 394 are damage
      effects (hidden by default). Start size and emission axis (+Z) are
      assumptions.
- [x] Animated model parts: SOD transform channels (161 models) evaluated
      per frame; keys evenly spaced over the period, first = last = rest
      pose (verified). Animated meshes keep node-local vertices plus a
      transform chain. Loops always (the game triggers some on events).
- [x] Damage and texture variants: the game has no damage textures. Damage
      is shown only by the effects under a model's `Damage` node (sodview:
      D). Texture `_1`/`_2` files are lower-resolution copies (256 -> 128
      -> 64) for distance; `_b` files are Borg-assimilated skins (sodview: X).
- [x] Team colours: lighting materials named `team...` (177 models) take
      the player colour from `odf/other/teamcolor.odf` instead of their
      placeholder diffuse. sodview: T cycles colours. mapview uses a fixed
      team -> colour order until the map's player-slot colours are decoded.
- [x] Damage meshes (e.g. Borg assimilation chunks under `Damage`) hidden
      unless damage is shown. LOD default = the LOD group with the most
      geometry (models number LODs either 1-based or 0-based).
- [x] Event-driven animations: each object plays its model's channels
      off / looping / once / backward from an event (docs/re/effects.md):
      the class's `animation`, construction ships' doors, shipyards'
      `buildAnimation` and `repairAnimation`, mining stations while a
      freighter unloads. Not yet: weapon-fire animations, explosion models,
      wormhole generators.
- [x] Player slots from the BZN header (slot n = team n, slot 0 neutral):
      team colour = slot colour if set (never in shipped maps), else the
      slot race's colour from teamcolor.odf (campaign maps), else a default
      order (multiplayer maps choose races at setup).
- [x] Texture flipbooks on meshes: SOD animation references (all kind 4,
      79 in total) name sprite `offset` animations with `@auto=column/row/
      square`; the vertex shader shifts texture coordinates per frame.
- [ ] Scalar channels (kind 5, 77, almost all on meshes, values 0.95-1.03):
      probably a slow scale pulse; unconfirmed, not evaluated.
- [ ] Distance texture LOD (`_1`/`_2` files): not needed while we generate
      mipmaps; revisit only if the originals look different at distance.
- [ ] Known data gaps: 18 texture names referenced by models are not in the
      install (e.g. `fprem`, `soft`, `mgate`); drawn white.

Exit criterion: every ship and every shipped map renders recognisably.

### Phase 3: simulation core

- [~] Entity system built from the ODF class hierarchy (Craft, Shipyard,
      Freighter, Weapon, Ordnance, ...). Started: `src/sim/types.zig` reads
      kind (from `ship = 1` / `classLabel`), unit name, race, ship class,
      costs, build time, `maxHealth`, shield rate, special energy,
      subsystem hit points, weapon count and movement; mapview shows them
      for a selected object, simrun counts objects per kind. Open: whether
      `maxHealth` is shields or hull (ODF comments say shields).
- [~] Movement, avoidance, pathfinding (`Path_Planner`, `QuadGrid`, A*),
      formations. Started (`src/sim/nav.zig`): obstacles from planets and
      asteroids (model radius from the SOD), asteroid fields
      (`fieldRadius`), black holes (`EventRadius`); A* on a 100-unit grid
      with path smoothing; ships push apart and out of obstacles; warp
      (`warpSpeed`) on moves over 1100 units, dropping out within 800 and
      inside no-warp zones (planets x5 radius, black hole `GravityRadius`,
      nebula `effectRadius`: an assumption). Open: stations as obstacles,
      formations, the original's smooth physics, nebula effects.
- [~] Combat: weapons, ordnance, shields, subsystems, crew, boarding.
      Now (December 2026), from the original's code (docs/re/weapons.md):
      one ordnance per firing from the best hardpoint, shot delay with
      5% jitter, one-sided damage variance, hit chances by target class
      and speed; Craft::DamageAlloc's shield absorption
      (`shieldProtection`), crew loss, hit locations with facing,
      system destruction; the 3-state system display; the death
      sequence (sparks, drift, fireball, chunks). Open: combat movement
      and targeting behaviour, research modifiers.
      First pass (kept for the record): weapon mounts (`weaponN` -> launcher/cannon ODF -> `ordName`
      ordnance) with range, shot delay, fire arc, hit chance and moving/
      stopped modifiers, damage +- variance. Auto-targeting of the nearest
      hostile in range, attack orders (chase into range), instant beams and
      homing torpedoes, destruction. One health pool; one shot per mount per
      volley (hardpoints are emission points: an assumption). Special
      weapons (special energy cost) are not loaded yet.
      Damage model: shields (`maxHealth`, `shieldRate` after `shieldDelay`)
      absorb first; then hits go to hull / subsystems / crew by the
      `*HitPercent` chances; knocked-out subsystems disable engines,
      weapons, shield recharge or life support until repaired
      (`*RepairTime`); crew losses from `damageThreshold`,
      `shieldCrewModifier`, `hullCrewModifier`. Hull = `maxHealth` is an
      assumption.
      Special weapons (`special = 1`): special energy (`maxSpecialEnergy`,
      `specialEnergyRate`), cost and cooldown; implemented kinds: damaging
      ordnance, tractor/holding beams, shield disruptor, self destruct,
      regeneration, speed boost, cloaking and cloak detection (always on,
      within the ship's scan range). About 50 other effect classes (saucer separation,
      assimilation, wormholes, ...) are listed but not implemented yet.
      Nebula effects (`disable*`, `damageValue`, metaphasic recharge,
      `hideContents`) apply to ships inside `effectRadius`.
- [~] Resources (dilithium, latinum, metal, biomatter, officers), tech tree,
      build queues, special weapons. Started: team resources (starting
      values from RTS_CFG.h), build queues at builders (`buildItemN`, cost
      paid up front, refund on cancel, `buildTime`), freighters mining
      dilithium moons (`miningRate`, `maxDilithium`) and unloading at mining
      stations (`dilithiumTransferRate`), construction ships flying to a
      site and building stations over `buildTime`. Also: tech tree requirements (`techtree/<map>.tt`, else tech1.tt),
      crew growth from stations (`maxCrewGain` at the race's
      `crewAccumulationRate`, capacity STARTING_CREW_CAPACITY +
      `maximumCrew`), officers returned when units die and added by
      `officerGain`, latinum mined from latinum nebulae and unloaded at
      starbases (`latinumTransferRate`). Metal: orbital processing facilities (`p_mining`) extract a
      nearby planet's `amtMetal` at `miningRate` x (1 + `miningMultiplier`),
      then a trickle (`trickleMiningRateFraction`): formula assumed; Borg
      freighters (`maxMetal`) can also mine planets for metal. Species 8472:
      collectors take biomatter straight from planets and dilithium/latinum
      from moons and nebulae; the transmuter converts cargo to biomatter
      (`<cargo>ConversionRate`). Open: mission starting resources from the
      map.
- [x] Headless runner; sim state hash per tick (`src/sim/world.zig`,
      `src/tools/simrun`): 10 Hz fixed tick, seeded RNG, FNV-1a state hash,
      BZN spawning, move orders using `trekPhysicsFile` stats
      (impulseSpeed, forwardAccel, turnOmega). Movement is a first
      approximation of the original "smooth" physics.
- [x] mapview runs the simulation live: select ships (click, shift-click,
      1 = all team 1), right-click to move in a grid formation, Space
      pauses; rendering interpolates between ticks.
- [x] Skirmish setup (`src/sim/skirmish.zig`): players with race and
      pre-match side, `Camera_N` start points, race starting units
      (`standardUnitsN` etc. in the race ODF), starting resources;
      `mapview --players federation:1,klingon:2 mp04pie`, same for simrun.
      Teams without a used slot are inactive; same side = allied.
- [x] Bit-identical floats across OSes: the sim uses its own sin/cos
      (`src/sim/fmath.zig`, only exactly-rounded IEEE operations) instead
      of the platform maths library; a golden-hash test (battle with
      pathfinding, warp, nebula, shields, random hits) must give the same
      value on Linux, Windows and macOS in CI, in Debug and Release.

Exit criterion: a headless skirmish produces bit-identical hashes across
runs and operating systems.

### Phase 4: playable skirmish ← current

- [~] RTS camera, selection, orders, command bar, HUD, minimap.
      Started (`src/render/hud.zig`, mapview): the race's interface panels
      from misc/gui_<race>.cfg + Sprites/gui_<race>.spr on a 1600x1200
      virtual screen (resource bar with values, minimap with team dots and
      click-to-move camera, info panel with the selected unit, build and
      special weapon buttons, button panel), box selection, health bars over
      selected units. Text uses sokol's debug font (the game's FontFinal
      sprite fonts are not used yet).
- [~] Audio: effects, positional sound, music, voice-over; Bink cutscenes.
      Started (`src/render/audio.zig`): PCM WAV clips from sounds/ mixed in
      software and pushed to sokol-audio; weapon `fireSound`, explosion
      `explSound` (gain by distance from the camera focus, pan by screen
      position), unit voices from events.dat (`eventSelect`/`eventMove`/
      `eventAttack`, race-filtered), race music (`multiPlayerMusic` /
      `singlePlayerMusic`). Bink cutscenes not yet.
- [~] Skirmish AI from `.aip` and the `AI/` folder. Started: a simple
      deterministic opponent in the sim (`src/sim/ai.zig`; players 2.. in
      a skirmish): construction ship, mining station by the nearest moon,
      3 freighters per station, shipyard, orbital facility when metal runs
      low, warships it can afford and build, attack waves of 4 growing to
      15. The original's AIPs and neural nets are not used yet.
      `simrun --ai-all` lets every player be a computer player.
- [ ] Shell menus at any resolution (the original is fixed at 800×600).
      Started: `src/main.zig` (opensa2) shows the static main menu (background,
      hover/press highlights for the four panel buttons, brightened stand-ins
      for the animated Bink buttons), drawn by `src/render/ui.zig` on a
      letterboxed 800×600 virtual screen.
      Instant Action opens a skirmish setup screen (map from bzn/mp*.bzn,
      player count, race and side per player) that runs the game inside
      opensa2 like a mission: the in-game menu, saving and loading
      (instant action saves keep the map and players in their header),
      Restart, and back to the setup screen afterwards. The setup screen
      is the game's (src/frontend/setup.zig): player slots with
      computer difficulty, race, team and colour, the map select and
      Advanced windows. In effect: map, players, races, teams,
      colours, start placement, starting resources (normal, lots,
      unlimited), warp, shroud and fog, game speed. Still to do: AI
      difficulty and handicaps, the weapon/build/cost multipliers, and
      the other Advanced settings.

- [~] Combat, technically and graphically: firing, damage resolution,
      shields, systems, crew, ordnance looks, hit sparks, explosions and
      debris follow the original now. Open: ships' combat behaviour
      (targeting, chasing, retreat), research upgrade modifiers, phaser
      flare and ordnance lights.
- [~] Docking and queues (QueueManager): shipyard output (craft made at
      the build hardpoint, sliding out) and the repair line (Hermite
      curve into line, repaired at its head, out through the output
      queue), the unloading line at mining stations and starbases, and
      the curves through wormholes done.

Exit criterion: a full skirmish against the AI, start to finish.

### Phase 5: campaign scripting

Started: `src/formats/pe.zig` reads the mission DLLs (PE32 headers,
sections, exports, imports) and `src/tools/missioninfo` summarises them: 72
DLLs (36 missions x script `S.dsl` + rules `R.drl`), each exporting
`ScriptInit`, `ScriptExtendInterface` and `g_pSI`, plus per-mission rule
functions and `hot_int`/`timer_int`/`dirty_int` variables; the rules DLL
imports the script DLL's symbols; the only system import is KERNEL32
(statically linked MSVC runtime). mapview shows a mission's objectives
(objectives/<map>_*.txt) with O or the objectives button. Mission
starting resources are scripted (`SetDilithium`, `SetMetal`, ... in 17
of the DLLs), not stored in the map. Keep-or-rewrite analysis and the
decision (keep the DLLs as they are, hosted natively in a 32-bit x86
Windows build; other platforms later) are in docs/re/mission-scripts.md.

Loader (`src/script/`): `loader.zig` maps a PE32 DLL like Windows does
(sections, HIGHLOW base relocations, imports through a resolver; plain
data processing, tested on any host); `host.zig` loads a mission's pair
in the 32-bit x86 Windows build (executable memory at the preferred base
or relocated, KERNEL32 from the system, the rules DLL bound to the
script DLL's exports, DllMain run). `missioninfo --check` maps all 36
pairs on any host (all map cleanly, rules DLLs relocated);
`missioninfo --load <mission>` loads and initialises one in the 32-bit
Windows build. Handshake (`src/script/interface.zig`): the
`ScriptInterfaceImp` vtable layout (371 slots, argument bytes from each
method's `ret n`, float returns from the mangled name) is read from the
user's Armada2.exe + armada2.map; every slot gets a thunk into Zig.
The script DLL gets `ScriptExtendInterface(g_pSI, 0x33)` before the
rules DLL loads (its global constructors use `g_pSI`), then
`ScriptInit()`. Methods are stubs for now (`ScriptCreate_*` /
`ScriptGet_*` hand out zeroed blocks), logged on first call.

Open question (deferred): does a station's `maxCrewGain` mean crew
produced over its lifetime (current model; Federation AI runs out of
crew after ~15 minutes) or something else?

- [~] Native `ScriptInterface` in Zig, modelled on `ScriptInterfaceImp`'s
      371 methods, plus the rule runtime (`hot_int`, `timer_int`, ...):
      the rule engine and the calls the missions use are in; remaining
      gaps show in play.
- [x] Mission DLLs on every host: our own x86 interpreter (`src/script/
      x86.zig`, `emu.zig`) runs them with a `g_pSI` backed by the Zig
      engine; all 36 missions load, run and can be saved.
- [ ] Long term: native rewrites of missions (Zig or Lua) for portability
      and modding.

### Phase 6: multiplayer and polish

- [ ] UDP lockstep networking with relay / NAT traversal (GameSpy is gone).
- [ ] Replays, save/load, mod folder support.
- [ ] Widescreen and high-DPI UI, controller support.
- [ ] Original network protocol compatibility: optional, low priority.

## 6. Risks

- **SOD/BZN versions.** Eleven SOD versions and an undocumented binary BZN
  format. Mitigation: the PDB gives the original reader's structure and field
  names; Open Armada covers the Armada I variants.
- **Determinism across compilers and CPUs.** Float differences break
  lockstep. Mitigation: hash the sim state from phase 3 on; use fixed-point
  or strict float ops in the sim if hashes diverge.
- **Mission DLLs on non-x86.** Addressed by native rewrites or emulation;
  x86 hosts work first.
- **Legal.** Mitigated by rules 1 and 2 and by never distributing assets.
