# Mission scripts: keep the DLLs or rewrite them?

Analysis of the 72 mission DLLs in `missions/` (36 missions x script
`<map>S.dsl` + rules `<map>R.drl`), December 2026. Tools: `missioninfo`
(PE exports/imports) and a byte-pattern scan for virtual calls, with the
`ScriptInterfaceImp` vtable taken from `Armada2.exe` at the address the
shipped `armada2.map` gives for `??_7ScriptInterfaceImp@@6B@` and its
entries named through the same map.

## Findings

- **Starting resources are scripted.** 17 of the DLLs call
  `SetDilithium`, `SetMetal`, `SetLatinum`, `SetCrew`, `SetTeamCrew`,
  `SetBiomatter` or `AddOfficers` (e.g. a2_fed01S sets dilithium, metal
  and crew; the Species 8472 tutorial sets biomatter); missions that do
  not keep the defaults. Nothing of this is in the map header.
- **Interface surface.** `ScriptInterfaceImp` has 371 virtual methods.
  The scan finds about 230-250 vtable slots called from mission code
  (an upper bound: the pattern also matches other virtual calls), with
  roughly 41,000 call sites. The busiest are the rule-variable helpers
  (`ScriptCreate_*`/`ScriptDestroy_*` for `hot_int`, `timer_int`,
  `dirty_int`, `hot_float`; `ScriptGet_*` for shared values), unit
  counting (`CountUnits`), handles, orders (`Goto`, `Patrol`,
  `AI_Attack`), cineractives, audio messages and objectives display. Many
  are simple getters/setters over state the engine has anyway.
- **System imports:** only KERNEL32 (76 functions, the statically linked
  MSVC6 runtime: heap, strings, locale, files). Besides that the rules
  DLL imports the script DLL's exported functions and variables.
- **Code size.** `.text` is 190-346 KB per DLL, 17.3 MB in total. Taking
  the smallest DLL (190 KB) as the shared runtime/library baseline, the
  mission-specific code is about **3.5 MB of x86 machine code**.

## Options

1. **Rewrite every mission natively.** Requires first understanding
   3.5 MB of compiled mission code (there is no source), then
   re-expressing 36 missions' rules, triggers, cineractives and dialogue
   timing, with no way to check faithfulness other than playing the
   original side by side. It still needs the engine features the
   interface exposes. Large, slow and the least faithful.
2. **Keep the DLLs, run them natively on 32-bit x86.** Load the PE,
   provide the KERNEL32 shims and a `g_pSI` object with the MSVC6
   `thiscall` vtable layout. Works only where 32-bit x86 code can run in
   the process: a 32-bit Windows build, or a 32-bit helper process
   talking to the game (tens of thousands of call sites make a process
   boundary chatty). Not on ARM (Apple Silicon has no 32-bit x86 at all).
3. **Keep the DLLs, run them in an embedded x86 interpreter.** Same
   loader, shims and interface as option 2, but the 32-bit code
   (integer + x87 floating point, as MSVC6 emits) runs in an
   interpreter inside the 64-bit game. Works on every platform, and it
   is deterministic: x87 arithmetic emulated in software gives the same
   bits everywhere, which lockstep multiplayer and replays need (native
   x87/SSE behaviour of the host does not matter). Mission scripts run
   rule checks a few times a second, so interpreter speed is not an
   issue.

## Recommendation

**Keep the DLLs, option 3.** The engine work (the ~230-250 interface
methods, the rule-variable types, cineractives, objectives, audio
messages) is needed in every option; what differs is how the mission
logic runs. Running the original code is exact by construction and
covers all 36 missions at once, while a rewrite multiplies the work by
36 and loses fidelity. The interpreter is a contained, testable piece
(decode, ~200 integer instructions plus x87, flags), and the loader and
KERNEL32 shims are small (76 functions, mostly heap and string
routines).

Suggested order: interpreter core with tests -> PE loader + relocations
+ KERNEL32 shims -> `ScriptInit`/`ScriptExtendInterface` handshake and
the `hot_int`/`timer_int` runtime -> the interface methods in order of
use, starting with the tutorials (smallest scripts) and a2_fed01.

## Decision (December 2026)

First option 2 (native, 32-bit Windows build only). Replaced by option 3
the same month, so missions can be run and debugged on any machine:

- `src/script/x86.zig`: the interpreter: the integer instruction set in
  flat 32-bit mode (with 16-bit operands), REP string instructions, the
  x87 unit in f64 (80-bit loads and stores converted), FS for the thread
  block. Addresses from `trap_base` (0xFFFF0000) up are traps.
- `src/script/emu.zig`: the machine: one 128 MB guest block (thread
  block, stack, the two images, then a first-fit heap), stand-ins for
  the 77 KERNEL32 functions the DLLs' C runtime imports, host<->guest
  calls.
- `src/script/space.zig`: guest addresses <-> host pointers. Objects the
  DLLs see (the interface object and vtables, rule variables, rules,
  scripts, the vector ring, strings handed back) live in guest memory;
  the host keeps ordinary pointers into it.
- `interface.build` makes every vtable entry a trap that runs the same
  handler the native thunks did (thiscall: `this` in ECX, the method
  pops its argument bytes; float results go to ST0).

All 36 missions load, initialise and run on Linux (`missioninfo --load
<mission>`), with no interpreter faults in their first 20 s.

## Rule engine

The rules DLL does not run on its own. During its start-up it registers rules with the world character's rule engine (`character::GetIIIE` returns it, `IIIE::create_rule` takes a condition function, an action function and a name). It then tells each rule variable which rules read it (`add_dependent_rule`). The game drives everything once per frame (`CCA_character_update(dt)` in Armada2.exe):

1. Running timers count down by `dt`. A timer dropping below 0.001 s is set to 1 and stops.
2. Every dirty variable puts its dependent rules on the engine's affected list and is cleaned. A variable whose value changes becomes dirty again. `dirty_int` (e.g. `ALWAYS_EVALUATE`) is always dirty, so rules on it are checked every frame. A timer is cleaned in steps: 1 becomes 2, then 2 becomes 0, then the dirty flag clears. Conditions therefore see a non-zero value for one frame after it expires.
3. The condition of each affected rule is evaluated. A rule whose result changed joins the satisfied list (non-zero result) or leaves it (zero).
4. The world character fires every satisfied rule (mode 1), in the order they became satisfied, on every frame until their condition becomes false. A character in mode 0 fires one satisfied rule at random instead.

Variable defaults: `hot_int` -1, `hot_float` -1.0, `timer_int` 0 (stopped), `dirty_int` -1 (always dirty). `ScriptGet_*` returns the game's own global variables (`WORLD`, `ALWAYS_EVALUATE`, `strength_team_N`, `moons_team_N`, `tried_warp_team_N`, `isCineractiveDone`/`Cancel`). The sim will have to keep these up to date.

The host implements all of this in `src/script/rules.zig`. The DLLs get pointers (in guest memory) to objects that keep the game's layout where it is visible to them: vtable at 0, dirty flag at 4, value at 0x20, timer seconds at 0x24; for rules, the condition at 0x10 and the name at 0x1c. Their vtables are traps into the host. Scripts (`character::new_script`, `script::add_step`) are step sequences. After all the rules, every script runs its next step function (`int step(script *)`; the return value is ignored), oldest script first, one step per frame. A script with a non-zero hold count at 0x80 waits; the steps run so far are counted at 0x7c. Interface methods that take a `script *` (`AudioMessage`, `FadeIn`/`FadeOut`, `CineractiveStart`, `WaitForEnterKey`, `PlayCinematicMovie`, `PlayMusic`) presumably hold the script until they finish. A script past its last step is deleted.

All of the game's lists insert new entries at the front and are walked from the front. So the newest entry comes first: the newest satisfied rule fires first, and dependent rules are collected newest first. The host keeps that order.

## Game globals

The game keeps these up to date. The host does the same (`State.upkeep`):

- `strength_team_N` (hot_float): the AI's statistics (`AI::Compute_Basic_AI_Statistics`). Every 200 AI updates, this is the sum of the class `maxHealth` over the team's units.
- `moons_team_N` (hot_int): the frame after, the number of moons in the game's moon list that the team holds. The host counts the distinct moons the team's freighters mine.
- `tried_warp_team_N` (hot_int, an array from 0x735c78 with a 0x24 stride): set to 1 when a ship of the team receives a warp-goto command (0x2b/0x2c, `CraftProcess::Handle_New_Command`). Our ships choose warp themselves, so the host sets it once one of the team's ships warps.
- `isCineractiveDone`: every `CineractiveShot` resets it to 0, and `Cineractive::Update` sets it to 1 once all four camera interpolators of the shot have finished. Until the camera is animated, the host counts a shot as finished after 3 s.
- `isCineractiveCancel`: set when the players cancel the cutscene.
- `ALWAYS_EVALUATE`: a dirty_int whose value stays -1; conditions use it as an always-true gate.

The AI constructor resets all of these to 0.

## Fades

`FadeOut`/`FadeIn(script *, duration, delay, colour, no_wait)` drive the
game's one `ScreenFade` (`g_screenFade`):

- `FadeOut` starts clear (alpha 0) and darkens; `FadeIn` starts dark
  (alpha 1) and clears. A new fade replaces the current one.
- Nothing moves during `delay` seconds (`AlwaysGameSimulate` counts it
  down, pausing with the game); then alpha changes by
  frame time / `duration` per frame.
- A finished fade-out stays dark until a `FadeIn` or `FadeRemove`; a
  finished fade-in removes the fade.
- `colour` non-zero fades to white (`ST3D_Colour_White`), else black.
- The last argument is "no wait": when it is false the script is held
  until the fade finishes (`neg/sbb/not/and` passes the script only
  then; the fade keeps one waiting script, a new fade replaces it).
  `AudioMessage(script, wav, no_wait)` and `CineractiveStart(script,
  no_wait)` follow the same rule (the message, or the cineractive until
  it ends, holds the script).
- **Only cutscenes show and run a fade.** `ScreenFade` adds itself to the
  display list of view 2 alone (0x507506); `RenderAll` and `SimulateAll`
  go through the list of the current view (`View_Record`, 0x76b610), which
  `Cineractive`'s constructor sets to 2 (0x64b6ef) and its destructor sets
  back. So the level shows after fed02's intro, which ends on a fade-out,
  and fed05's `TimeToFade` timer, which runs on after the player skips the
  intro, does not turn the game black.
- opensa2 also drops a fade that is left when the cineractive ends; the
  original keeps it, standing still, for the next cutscene.
- `FadeRemove` clears it at once; loading a saved game does too.

`CineractiveEnd` itself (the game's code) does not touch the fade; see
the playtest note above.

a2_fed02 intro (matches the original's timing): the narration starts
without holding its script; the next step's `FadeOut(3 s, delay 13 s)`
holds it until black (about 18 s); the next starts a second shot with a
5 s `FadeIn`; the next `FadeOut(3 s, delay 20 s)` holds until about 41 s,
when the cineractive ends and the mission starts with the objectives.

## Visibility

`IsVisibleToTeam(h, team)` reads a per-team bit on the object (the
craft's visibility mask at +8, for objects with flag 0x4 at +0x14). An
ally's sight does not count: a2_fed02's `ScriptInit` allies the player
with the trading station's team, and its rule
`CanThePlayerSeeTheTradingStation` (which plays a radio message) must
not fire until the player's own units see the station (playtest: no
message at the start in the original). The sim keeps `seen_own` (own
sensors) beside `seen` (shared with allies, for what is drawn).

## Engine switches used by fed01 and fed03

What each call does in Armada2.exe (ScriptInterfaceImp), and what we do:

| Call | Game | Here |
|---|---|---|
| GridVisible(bool) | empty function | nothing |
| FerengiCanSteal(bool) | AIFerengi::CanSteal | nothing (no computer Ferengi yet) |
| AddToAdLog / RemoveFromAdLog(h) | g_debriefing_data's ship log | nothing (no debriefing yet) |
| DisableSave / EnableSave | byte read by SaveGameEnabled | `presentation.save_enabled` |
| SetClippingDistance(f) | global read only by the Cineractive constructor (cutscene far clip) | nothing |
| MuteSounds(f) | AudioManager +0xc, a volume scale for sound effects (fed01: 0, 0.2, 0.5, 1) | `presentation.sound_scale`, scales untagged sounds |
| Starfield_Load_Background_Geometry(name) | loads background geometry (fed06: `mbgborg.sod`, green, after the intro) | the viewer rebuilds the sky |
| PlayCinematicMovie(script, file, ?, no_wait) | movie player; holds the script unless no_wait | no movie playback: counts as ended |
| SetCanBeDecommissioned(h, b) | Craft +0x225 (default on), read by Craft::GetIsEnabled and CraftProcess::CheckCanHandleNewCommand | `can_decommission`: no order, no button |
| ButItCanBeDerelicted(h, b) | Craft +0x224; Craft::DamageAlloc and CheckDerelict skip ships with CraftCannotDie (+0x182) unless it is set | `derelictable`: a ship that cannot die keeps crew and systems unless it is set |
| SetForceOntoMap(h, b) | GameObject +0x180; UpdatePosition and SetOrigin clamp the object into the map bounds less 100 units (0.1 more at the far edges); y is clamped without margin. GameObject::Init sets it for objects made inside the map; wormholes, traders and salvage clear it | `force_onto_map`, set at spawn from the BZN bounds |

## The other campaign missions' calls

AiCommand numbers come from AiCommandToName's table; the ones sent by
missions: 3 STOP, 6 ATTACK, 7 SPECIAL_ATTACK, 20 DECOMMISSION,
22 SEARCH_AND_DESTROY, 23 GUARD, 24 SCOUT, 27/28/29 RED/YELLOW/GREEN_ALERT,
38 COLONIZE, 46–48 special-weapon autonomy, 49–51 move autonomy.

| Call | Game | Here |
|---|---|---|
| SetGreenAlert / SetRedAlert(h) | Craft::SetAlertStatus(2 / 0) | `setAlert` |
| SetCommandWhatWhoVO / …ParamVO(h, cmd, who, [param,] vo) | SetCommand, only when both h and who are crafts (tutorial3 passes no who: nothing happens) | `aiCommand` |
| SetCommandMoveAutonomyLow(h) | SetCommand(49) | move autonomy low |
| CommandAllShips(cmd, team, odf, mobile only, ?) | SetCommand on every craft matching team (-1 any) and ODF (null any) | `aiCommand` on each |
| Special_Attack(h, target, weapon) | SetCommand(7) with that weapon, if the ship carries it | `useSpecial` |
| Damage{Engines,LifeSupport,Weapons,ShieldGenerator,Sensors}(h, n) | an STDamage of type 0–4 (same order as our `Subsystem`) through Craft::Damage | `damageSystem` |
| DestroyCritical(h) | STDamage type 6, 100000: the craft is destroyed | `destroy` unless it cannot die |
| SetMaxShields(h, n) | sets maximum and current shields | `max_shields`, `shields` |
| SetSpecialEnergy(h, n) | current special energy | `special_energy` |
| ResetImpulseSpeed(h) | back to the class's impulse speed | `speed_cap = 0` |
| SetName(h, s) | Craft::SetCraftName | `name` |
| HideObject(h, b) | GameObject +0x26 | `hidden`: not drawn |
| SetAngularVelocity(h, v) | GameObject +0xb8 | `spin` (y only) |
| CraftCanRepair(h, b) | Craft +0x19c, gates the system self-repair in Craft::PostSimulate | `can_self_repair` |
| CraftCanRecrew(h, b) | the crew object's can-recrew flag; off also stops recrewing | `can_recrew` |
| AllowWarp(n) → old | g_allowWarp, checked by cCraftControl::TryWarp | `allow_warp` |
| GetAllyStationAttacks(owner, by) | Team::RecordStationAttackOrderByTeam (from CraftProcess::Handle_New_Command) counts attack orders by an allied team on owner's stations, at most one per 0.05 | `station_attacks` |
| IsCargoShipReadyToLoad / …FullAndReadyToSend(h) | cargo ship trading, empty / full | from `trade_leg`, `trade_amount` |
| ClearShroud | zeroes the Shroud grid (unexplored again) | viewer resets the explored map |
| AddTransporterEffect(h) | the "ftransport" effect on h | listed for the viewer (not drawn yet) |
| SetCameraZoom(f) | CameraManager virtual | recorded (not applied yet) |
| DisableChat(b) | g_scriptDisableChat | recorded |
| IsMoviePlaying / StopMovie | CinematicView | false / nothing |
| ResetStrategyCycle, EnableWormholeTravel(team, b), SetTeamDistressCallRange(team, f) | computer-player settings | nothing (our AI has none of these) |

## Colonize

Colonize(ship, planet) is SetCommand(COLONIZE). The ship's class has
`colony_ship = 1` and `colonists`, and carries a colony-pod weapon
(classLabel "colony"); planets have `isColonizable` and `maxPopulation`.
Planet::IsColonizable(team, flag) needs the class flag, a planet owned by
nobody or by the team (unless the flag is set), and no colonizer yet.
ColonyShipProcess flies to the planet and lands (mStartLandingSequence);
the planet's colonizer is set and the debriefing notes it.

Here: `orderColonize` flies the ship within 300 units of the planet's
surface, then the ship is used up and the planet counts as colonized by
its team with the ship's colonists (up to maxPopulation). The landing
animation, crew transfer details, cleansing weapons and population growth
are not traced yet. In the campaign: kling03 and kling04 colonize at the
start; borg03's Romulan ship is sent to a class D planet that cannot be
colonized (nothing happens, as in the game); borg08's colony ships belong
to the opening cutscene.

## Cineractive shots and waiting scripts

CineractiveShot(path, speed, handle) (global CineractiveShot, 0x64b230):
the location track follows the path, the target track looks at the
object, and `speed` becomes globalLocationSpeed. Cineractive::Update
advances each track by speed × dt; a track's position is a float whose
whole part is the path point index (Cineractive::mAdvance, with optional
per-segment speed factors). So `speed` is path segments a second: a path
of n points takes (n − 1) / speed seconds, whatever its length.

isCineractiveDone is 1 once all four tracks (location, target and their
offsets) are done. CineractiveStart(script, no_wait = 0) keeps the script
in the Cineractive; Update lets it go as soon as isCineractiveDone or
isCineractiveCancel is set, not at CineractiveEnd (which only removes the
camera). Tutorial 1 relies on this: its first step starts a cineractive it
never ends and waits for the 2.5-segment flyover (0.2 segments/s) to
finish. fed02's intro timeline is unchanged by it.

## Titles and subtitles (ShowTitle 0x454ff0, ShowSubtitle 0x4550c0)

Both localize the key and add it to the overlay text
(OverlayText::AddMessage), at (x, y) on the 1600×1200 2D screen.

- **Position.** x < 0 means centred: x = cfgSCREEN_WIDTH × 0.5 with
  justify 0x12.
- **ShowTitle.** g_pTitleFont (FontFinal4 15 at 800 wide) in
  FEDERATION_LIGHT_BLUE (0, 0.5, 1).
- **ShowSubtitle.** White, with no font given, so the default font.
- **Fading in.** The last argument of ShowTitle and ShowSubtitle is
  AddMessage's fade flag. With it, the message's brightness (+0xa0)
  starts at 0. OverlayText::AlwaysGameSimulate (0x5060a0) raises it by
  1/s up to 1, also while paused.
- **Drawing.** The colour is multiplied by that brightness
  (SingleOverlayText::GetInformation 0x506800).
- **Removing.** RemoveTitle and RemoveSubtitle take (id, fade).
  - With fade, FadeMessage clears the rising flag (+0xa4). The
    brightness then drops by 1/s, and the message goes at 0.
  - Without fade, RemoveMessage drops it at once.
  - fed01 passes 1 everywhere, so every title fades in and out over a
    second.

## Camera offset (CineractiveCameraOffset 0x64a160)

- **Arguments.** (x, y, z, relative) stores the offset for the shot's
  eye.
- **Relative.** With the flag, Cineractive::mUpdate (0x64c020) turns the
  offset into the eye anchor's frame before adding it:
  BuildDirectionalMatrix(from the anchor's direction), so x goes along
  its right, y up and z along its front. Storm3D is left-handed: right =
  up × front.
- **fed01 shot 4.** CineractiveShot(1, 1) follows ship 1 with offset
  (85, −15, 85, relative). That puts the camera ahead of the ship and to
  its right, looking back, so the fleet crosses the screen left to
  right. Applying the offset in world axes put the camera on the other
  side and mirrored the motion.
- **Lifetime.** Each CineractiveShot (e.g. 0x64b230) resets the offset
  track and clears the relative flags (Cineractive +0x7/+0x8) before its
  first update. An offset therefore lasts only for the shot it was set
  after; fed01 sets one just after shot 4. Keeping it into shots 6–9
  turned it along those arc paths and made the camera lurch at each
  cut.
- **CineractiveTargetOffset (0x64a240).** It does the same for the
  look-at point, with flag +0x8. opensa2 does not use it yet.

## Scripted movement (Goto 0x4534c0, SetImpulseSpeed 0x4571b0)

- **Goto(h, path, flag, …).** It gives the ship AI command 4 (0x2b when
  the flag is set) with the whole AiPath (GameObject::SetCommand), so the
  ship travels along the path's points in order. opensa2's `orderRoute`
  sends it through every point, without pathfinding.
- **SetImpulseSpeed(h, speed).** It sets the speed through the ship's
  movement controller (vtable +0xc). Cutscenes use it to go faster or
  slower than the ship's maximum: fed01 has the Enterprise at 150 against
  its maximum of 80. ResetImpulseSpeed undoes it.
- **Checking.** `missioninfo --do "<s>:where <unit>"` prints a unit's
  position and speed during a headless run.

## The objectives box at mission start

The mission scripts never call ObjectivesDisplay_Set_Visibility. The box
is open anyway when the mission starts:

- g_objectivesDisplay is constructed with DisplayInterface's hidden flag
  (+0x16) false, and nothing hides it at load.
- While a cineractive runs, the cinematic view covers the game's
  displays, so the box first appears when the opening cutscene ends or
  is skipped. A mission without one shows it at once.
- g_gameProcessObjectivesPause starts false (0x4846f8) and is set only
  by the toggle key, the okay key and the objectives button
  (HiddenGameSimulate / FocusSimulate 0x50d230/0x50d280,
  ButtonPanel::ShowObjectives via SetIsHidden 0x50da10). So the box shown
  at the start does not pause the game.
- opensa2: src/tools/mapview/main.zig openStartObjectives opens it once the
  script has run a tick and no cineractive is playing.

## Cinematic movies (PlayCinematicMovie)

ScriptInterfaceImp::PlayCinematicMovie (0x454eb0; script, bink, ?, no_wait)
calls CinematicView::StartVideo (0x4e61f0) on g_cinematicView with the
script unless no_wait. StartVideo logs "No bink named" and does nothing if
the file is missing; otherwise, unless a video already plays (+0x24), it
shows the view, pauses game audio (AudioManager::PauseAudio), adds one to
the script's reference count for its current step (so the step waits) and
starts the bink on the Bink thread. CinematicView::Render blits the frame
on black into the cinematic display area (the portrait panel's
cinematicDisplayArea). When the bink ends, or on StopVideo (0x4e62e0,
script StopMovie), audio resumes, the step's reference is dropped and the
view hides again (per a user-profile option). IsMoviePlaying (0x454ef0)
reports whether one plays.

a2_fed01's FirstBorgContactRule uses it for a2_fed01_meet_the_borg.bik.

opensa2: the host times the movie from its header (frames / frame rate;
Assets.movieSeconds) and holds the script; mapview plays it with its sound
in the portrait panel and pauses other sounds meanwhile.

## Movement and camera switches

- `Starfield_Load_New_Background_Geometry(background, starfield)`
  (0x4581e0): loads the background like `Starfield_Load_Background_Geometry`,
  copies the second name to STARFIELD_ODF_NAME and reruns
  Starfield_Initialize (new background stars).
- `Patrol(h, path)` (0x4535d0): `SetPathType(path, 2)` then
  `Goto(h, path)`. `SetPathType` (0x4524f0) writes AiPath +0x8, which
  AiPath::Load (0x44f690) fills from the map (the field after a path's
  points; the constructor's default is 5). With type 2,
  CraftProcess::Move_To_Formation sends the ship back to the first point
  after the last, so it loops. opensa2: World.orderRouteLoop (Duty.route),
  resuming at the nearest point after a fight; `Goto` on a path of type 2
  loops too.
- `Scout(h)` (0x452550): AI command 0x18 (CraftProcess::Scout);
  opensa2: World.orderScout. `SearchAndDestroy` (0x452590) is 0x16.
- `ObstacleAvoidance` (0x454c80) sets g_avoid_objects, which nothing else
  reads. `CollisionPrevention` (0x454c90) sets g_preventionOn, read by
  Craft::Prevent_Collisions (ships steering clear of each other; opensa2:
  World.collision_prevention turns off ships pushing each other apart).
  `PathPlanning` (0x454ca0) sets USE_PATH_PLANNING, read by
  Path_Planner::Plan_A_Path (off: straight moves; World.path_planning).
- `CineractiveConstantSpeed(on)` (0x64a8f0): sets Cineractive +0x4 and
  calls SetPointSpeedModifiers (0x64c2f0). With the eye on a path of two
  or more points it fills one modifier per segment: 1 for the first, then
  the first segment's length over that segment's; otherwise it turns the
  flag off. Cineractive::mAdvance (0x64c4a0) multiplies the camera's
  progress (segments a second) by the current segment's modifier, so the
  camera moves at one speed along the path. Only this call computes the
  modifiers; later shots reuse them (index clamped); CineractiveStart
  makes a new Cineractive with the flag off.

## Visibility in script queries

IsVisibleToTeam (0x453660) and CountVisibleUnits (0x453ab0) both test the
team's bit in GameObject +0x8: what the team's own units see, not what
allies share. a2_fed01's FirstBorgContactRule counts Borg units team 1
sees; the script builds a Borg mining station near the allied team 8 when
the intro ends, so counting allies' sight fired the rule (and its movie) at
mission start instead of at the player's first real contact.

## Special forces, fleets, the Admiral's Log, cutscene clipping

Which campaign missions call these (first ten minutes, headless):
RecruitSpecialForces borg01, fed02, fed05, kling01; fleet TryToWarp /
SetStayInFormationWhileMoving fed05, kling01, SetFormation kling01;
RemoveFromAdLog borg01, borg02, borg08, fed01, fed06, kling01, kling02,
kling08; SetClippingDistance borg03, fed03, fed09, kling03, kling04;
ResetStrategyCycle / SetTeamDistressCallRange borg01, fed05;
EnableWormholeTravel borg05, kling06, kling10.

- SetSpecialForcesFlag (0x452320): craft +0x1bc = flag; setting it also
  clears +0x230 (the computer player's hold on the unit). Returns the
  handle (0 if not a craft).
- RecruitSpecialForces (odf, team, int &) 0x452370 / (team, int &)
  0x452460: walks Craft::craftList for the first craft of that team (and
  class) with +0x194 <= 0 that is not special forces yet, makes it
  special forces as above and returns its handle (NO_ENTITY and false if
  none). opensa2: finished units; special forces are left out of our
  AI's counting and orders.
- AIFleet::TryToWarp (+0xbc) and SetStayInFormationWhileMoving (+0xbd);
  SendFleet (0x4423a0) broadcasts AI command 0x2b (go at warp) instead
  of 4, with the stay-in-formation flag, to FormationManager.
  MoveFleet::SetFormation stores the formation (+0x18) used by
  FormFormation. opensa2: warp orders, and a square formation group when
  the fleet stays in formation.
- AddToAdLog (0x458280) = DebriefingData::CreateShip for a live craft;
  RemoveFromAdLog (0x458260) = RemoveShipFromAdLog (0x5f1a20), which
  deletes every CraftData record of the handle: its builds, losses and
  kills drop out of the log. opensa2: `debrief.Log.remove`.
- SetClippingDistance (0x457890) sets CINERACTIVE_FAR_CLIPPING_PLANE;
  opensa2 uses it as the far plane while a cutscene runs.
- ResetStrategyCycle (AI::ResetStrategyCycle), EnableWormholeTravel (AI
  team +0xa) and SetTeamDistressCallRange (AI team +0x10) configure the
  original's computer players; ours have no equivalent yet.

## Objectives box visibility

ScriptInterfaceImp::ObjectivesDisplay_Set_Visibility (0x457c80) calls
ObjectivesDisplay::SetIsHidden on every call, so the box opens again
even if the player closed it. SetObjectiveComplete (0x50e080) only
marks the line ("[X]", grey) and does not show the box. fed01's script
code has five visibility calls and four objective-complete calls (one
visibility call at the start, then one with each objective), which is
how the box reappears after "we have completed a mission objective".
opensa2 counts the calls (`Presentation.objectives_calls`) and opens or
closes the box on each new one; save version 14.

## Craft that start damaged

A map saves each object's hull (GameObject::Load 0x4d2ce0): the fraction
(+0x158), the current value (recomputed) and the maximum (+0x160). opensa2
reads both for ships and stations (`mapHull` in world.zig). fed07
needs it: its Allegheny starts at 1/7 and counts as repaired from 75%
(`GetCurrentHealthOfAlleghenyRule`). fed04's Enterprise starts at 2/3.

The map's maximum replaces the ODF's, often with a lower value (350 against
720 for the Allegheny); only the map editor resets it (GameObject::
RestoreClassAll). `GetMaxHealth` (0x456dcd), repairs and the AI's strength
sums use it (`Entity.maxHull`). Units built or created later have the ODF's.

Shields start full at that same maximum (Craft::Load 0x4c2834), after
Team::AddUnit gave the class's. A shield upgrade (Team::UpdateCraftShields
0x498310) or a new team (AddUnit) sets the class's shields again
(`World.classShields`); the hull's maximum stays.

## Losing an object (IsExploding)

`IsExploding(handle)` (ScriptInterfaceImp 0x454bb0) is true once an object
blows up (+0x113, set by Craft::Explode), which is also when `IsAlive`
turns false. fed06 fails on it when the transwarp portal is destroyed; its
self-destruct, about 75 s after the Borg take the portal back, ends in the
same rule. Also used by borg05, fed07, fed10 and kling10. In opensa2 it is
true from the destruction for `dying_max_ticks` (5 s).

## Losing a unit the mission needs (IsCompromised)

Missions test their key units with `IsCompromised(handle, team)`
(ScriptInterfaceImp 0x454c20): true unless `IsAlive` (exists and not
dying, +0x113), not `IsDerelict` (+0x1bf) and `GetRealTeam` is `team`.
So a hero ship left without crew, or captured, counts as lost and the
mission fails (e.g. a2_fed01's Enterprise rule). A craft becomes
derelict in Craft::CheckDerelict (0x4c7790) as soon as its crew is below
1 (and its maximum crew above 0): the crew is set to 0. opensa2 had
counted only a crew of exactly 0, while the info panel shows the crew
rounded down, so a ship with a fraction of one crew member showed 0
and was not lost.

## A colonised planet's team (GetRealTeam)

Colonising sets the planet's team in the original, and missions test a
colony with `GetRealTeam(planet) == team` (a2_fed01's Regula II rule).
opensa2 keeps the colonists' team in Entity.colonized_by, so
GetRealTeam and IsCompromised answer with World.ownerTeam: the
colonists' team for a colonised planet.

## Calls found by scanning the mission scripts

The interface slots each mission's code calls (call [reg+disp] in the
S.dsl / R.drl disassembly, matched against the ScriptInterfaceImp
vtable) were checked against those opensa2 handles. Added for that:

- DisableTeam (0x452290): AI::DisableTeam, the team's computer player
  stops.
- RemoveAllObjects (0x4557a0): every object except the lights (class
  `dlight`).
- RemoveAllCraft(bool, team) (0x455800): every craft of the team (-1:
  any); starbases (`is_starbase`, class +0x20d) only when the flag is
  set; planets are neutralised (Planet::NeutralizePlanet) instead.
- SetWormholeDeleteOnTransport(wormhole, bool) (0x454e30): Wormhole
  +0x1bc (m_deleteOnTransport); Wormhole::TransportCraft (0x4a7160) then
  removes craft instead of moving them. Save version 52.
- GetImpulseSpeed (0x457170): a craft's top impulse speed.
- GetNearestShipyard(object, team, bool) (0x453030):
  Shipyard::GetClosestShipyard; ours: the nearest finished shipyard of
  the team (the bool is not worked out).
- AttackMainEnemyBase(craft, bool) (0x4533a0): SetCommand to the AI
  team's main enemy base (Strategic_Map::Get_Main_Enemy_Base_Location);
  ours moves it there.
- LoadCargoShip(freighter, resource) (0x455e20): CargoShip::FillErUp.
- SetCommandWhatWhoWhereVO (0x452930): GameObject::SetCommand with a
  class and a place; ours builds that class there, else moves there.
- GetAttackLocation(attacker, target) (0x453180): no attacker: a global
  vector (ours 0); no target: the attacker's position plus its radius
  on x; else our World.attackLocation.
