# Unit commands

How the sim (`src/sim/world.zig`, `src/sim/formation.zig`) implements the
orders on the command palette, and where each rule comes from. "Game"
means a value read from the original's files or code; "guess" means it
still has to be confirmed.

The palette's commands are defined in `odf/commands/*.odf`
(`commandName`, `menu`, `preferredPosition`, `source`/`dest` abilities);
`allcommands.odf` lists them and their hotkeys. The per-ship behaviour is
in the game's `CraftProcess` (Guard, Follow, Scout, Hunt, Decommission,
StandDown, ...).

## A colonised planet's palette

The root row is PopupPaletteImp::mUpdateButtonsAndPosition (0x4fc670); the
abilities are ODF keys (names at 0x70477c). A planet is its colonists'
(`World.ownerTeam`) and has, from planet.odf and station.odf, `facility`,
`has_crew`, `transporter` and `research`, with `alert = 0`. So it shows
Recrew, Transport and the build menu (its shield). It has no orders menu
(skipped for planets), no AI menu (needs `alert`), no rally point (needs
`builder_ship`) and no decommission (`sourceNot = "planet"`).

## Settings

| Setting | Values | Rule | Source |
|---|---|---|---|
| Alert (`GREEN/YELLOW/RED_ALERT`) | green, yellow, red | green: fires only at an ordered target; yellow: fires back when hit in the last 15 s, and goes after who hits it or a friend; red: also goes after them as far as the movement autonomy allows | stored per ship by the game (`CraftProcess`, read by `Craft::GetAlertStatus`); traced in CraftProcess, see weapons.md "Choosing a target" |
| Movement autonomy (`MOVE_LOW/MED/HIGH`) | low, medium, high | on red alert: low stays put; medium chases within 400 of its post; high anywhere it can see (`rangeScan`) | 400: game (`CraftProcess::sk_MEDIUM_AUTONOMY_TETHER_DISTANCE`) |
| Special weapon autonomy (`SPECIAL_WEAPON_AUTONOMY_*`) | none, medium, high | high: offensive specials at the current target whenever ready, regeneration below half hull; medium: only at a commanded target or below half hull; self-destruct, cloak, speed boost and cloak detection never on their own | guess |

Defaults (CraftProcess's constructor 0x42e5c0): red alert, medium movement
and **no** special weapon autonomy; computer players' craft have both
autonomies high (Init 0x42f7ee; opensa2: the special weapons only). A
Producer gives new craft its own three settings (FinishBuild 0x4b9139).

A ship's **post** is where it stands when idle; after chasing on its own
it returns there. A goal counts as reached within 30
(`sk_CLOSE_ENOUGH_TO_GOAL`, game).

## Orders

| Order | Rule | Source |
|---|---|---|
| Guard (`GUARD`, target ship or station) | stays within 250 of the target and fights hostiles within weapon range + 250 of it | 250: guess |
| Patrol (`PATROL`, target point) | flies between where it was and the point, fighting on the way | game behaviour; details guess |
| Scout (`SCOUT`) | flies to random points within the area the map's objects span | `CraftProcess::Scout` uses `ChooseRandomLocationOnMap` (game) |
| Search and destroy (`SEARCH_AND_DESTROY`) | as scout, attacking anything hostile it sees and giving chase | `CraftProcess::Hunt` (game) |
| Decommission (`DECOMMISSION`) | ships fly to the nearest own shipyard or starbase (within 350 counts as docked), stations stay put; after 30% of the build time the object is removed without an explosion, its crew returns to the team and half its dilithium and metal is refunded | 30%: game (`RTS_CFG.h` `DECONSTRUCT_PERCENT_TIME`); recycling at a yard: game (`Shipyard::GetBestRecycleFacility`, `Craft::BeginRecycle`); the refund default (only the Borg recycler sets `dilithium/metalRecyclingFraction`) and 350: guess |
| Transport (`TRANSPORT`, target with crew) | see Crew below | game |
| Recrew (`RECREW`, stations) | takes crew from the team at the station's `recrewRate` (default 10 a second) until full or the team runs out | game (`RecrewInterface::Simulate`, `CraftClass` default) |
| Rally point (`SET_RALLY_POINT`, builders) | newly built ships go there | game behaviour |

A move order clears standing orders; an attack order clears all but guard
and patrol.

## Repair

- **Repair** (`REPAIR`, ships with `can_repair`): the ship goes to the
  nearest own or allied repair facility (shipyards and starbases unless
  `repairFacility = 0`), docks within 50 beyond both radii and is repaired
  until whole. One ship at a time per facility; the others wait
  (`RepairQueueManager`).
- **Dry dock** (`Craft::DryDockRepairShip`, factor 1 at a facility): 100
  hull, 50 per subsystem and 20 crew (from the team) a second.
- **Repair ships** (`repairRate`: Klingon 0.15, repair base 0.25, Romulan
  0.4) mend allies at that fraction of the dry-dock rates. Idle, they look
  every 4 s (`LookForRepairTargets`) for allies in sensor range that need
  repair; **Repair other** (`repairOther.odf`) picks one, and so does a
  right-click on a friend (RepairShip::GetAction 0x4b9320: the disabled
  action 0x4027, cursor c_norepair, when it needs no repair).
  They repair from their beam's range (gRepairBeam, 200 between the hulls)
  while closing in to 50 (RepairShipProcess::mRepairing 0x43f710), restore
  no crew (RepairShip::Simulate 0x4b9430 passes crew rate 0) and fire the
  beam (`wRepairOther`, repairOther.wav) every 1.5 s for 1.25 s.
- Computer players' repair trips (CraftProcess::mAIShouldRepair
  0x438060): only AI-controlled crafts, not transporting or busy
  producing, and only if the team has a repair facility (Shipyard::
  HasShipyard), then AiCommand 0x11. Either the shield fraction
  (Craft::GetShields, shields / max) is below the race's
  `retreatStrength` (Race +0x280, exe default 0.25), or the crew
  fraction is below a race ratio while the team has at least 100 crew.
  In a fight (AIPossibleRetreat 0x437fe0, at the start of Attack) the
  shields count only while hit in the last second (UnderAttack(1.0)) and
  the ratio is `crewRetreatRatio` (+0x284, default 0.15); idle
  (AIPossibleIdleRepair 0x438010, from Stop; not in multiplayer) the
  ratio is `crewRedStatus` (+0x28c, default 0.25). Hull damage alone
  never sends a ship. With its shield generator down, the shield check
  is skipped in opensa2 (the original uses Craft +0x200 then).
- The race's `repairStrength` (Race +0x278, default 1) multiplies every
  system's repair time (Craft::mComputeModifiedRepairTime 0x4c8cf0, with
  the crew status factor `repairYellow` / `repairRed`, divided by the
  hyper modifier). Not done yet: docking sounds.

## Map hazards

- **Black holes** (`blackhole_obj`, `GravityRadius`, `EventRadius`;
  `BlackHole::CheckGravityArea`): ships within the gravity radius are
  pulled towards the centre, harder the closer they are (inverse square;
  20 units a second at the edge is a guess for the game's strength), and
  destroyed at the event radius. Fixed objects are not moved. Warp is not
  possible inside the gravity radius (pathing).
- **Wormholes** (`wormhole_obj`; `Wormhole::Simulate`, `StuffCraft`,
  `TransportCraft`, `mOpen`/`mClose`): in a map each wormhole names its
  partner by the partner's saved handle (the first u32 of its class data
  in the BZN); scripts link them with `LinkWormholes`.
  `StuffIntoWormhole(wormhole, ship)` (0x454d70, `StuffCraft` 0x4a6d90)
  puts a ship straight inside: it is moved off the map (-10000, -10000),
  both mouths open, and it comes out of that same mouth, straight ahead
  (`mSimulateOpenWormhole` 0x4a7440: one ship at a time, in order, while
  nothing goes through either mouth). fed06's reinforcements arrive so.
  A wormhole can belong to a station (its second saved value, +0x1b4, by
  object number): once that is gone, it and its partner shrink away and
  are deleted (`Simulate` 0x4a6f20). fed06's eastern portal goes this way
  when the intro removes `objectTranswarpPortalAlpha`. A ship ordered onto a linked wormhole flies to its
  mouth and waits; the mouth opens over `AnimationTime` (2 s), the ship
  comes out beyond the partner's radius, and the mouth closes again after
  `AnimationTime` with no ship waiting (the closing delay is a guess). The
  cinematic panel shows both ends. The way in and out (entry point,
  curves, the stretch near the centre) is in construction.md. Team-locked wormholes: Wormhole +0x19c (the scripts' SetWormholeTeam, -1 anyone; Wormhole::CanCraftGoThrough 0x4a7750 also refuses dead and derelict crafts) are done. Not yet: `DisableTimer` (WormholeClass +0x228, default 10; no reader found in Wormhole), the open/close sounds. Ships never go through a wormhole on
  their own (playtest; the computer player may), so nothing routes through
  them. Entering may not wait for the mouth to open in the game (to be
  checked).

- **Ion storms** are not map objects but a special weapon (Klingon
  `gionstm`, range 700, `targetLocation`): its torpedo (`ionstorm_tp`,
  speed 200) leaves an `ionstorm_obj` (`mionstm`) where it lands.
  `IonStorm::EffectAction` gives every craft inside `effectRadius` (200)
  `damageValue` (70) x the frame time as ordinary damage, friend or foe;
  `IonStorm::Simulate` counts `lifeTimer` (20 s) down and then hides it.
  Here the storm forms after the torpedo's flight time to the aimed point
  (a target ship stands for its position) and is drawn additively in its
  glow colour; the growing/shrinking steps (`ScalingCount`,
  `ScalingStepSize`) are approximated, and its light is not emitted yet.

## Crew

The team's crew grows at the race's `crewAccumulationRate` per finished
starbase, for as long as it stands (Starbase::Simulate 0x4bdb10), up to
its capacity: STARTING_CREW_CAPACITY plus the `maxCrewGain` of each
starbase it owns (StarbaseClass default 3000) and each planet it holds
(PlanetClass default 10000), added and removed in their SetTeam and
ClearTeam through Team::AddCrewCapacity. A station's `maximumCrew` is only
its own complement;
building costs `crewCost`; damage and missing life support kill crew; a
ship without crew is disabled. Per race (`other/<race>.odf`):

| Key | Rule |
|---|---|
| `crewYellowStatus`, `crewRedStatus` | crew fractions for yellow and red crew status (Federation 0.4, 0.2) |
| `repairYellow/Red`, `weaponYellow/Red` | repair time and weapon delay multipliers at those statuses |
| `boardingStrength` | boarding party strength (Borg 1.75, Klingon 1.5, Federation 1, Cardassian and Romulan 0.75, Ferengi 0.25, Species 8472 0: cannot board or be boarded; default 1) |
| `crewRetreatRatio` | computer players' ships below this crew fraction head for the nearest own starbase or shipyard and stop chasing until they have twice it (default 0.15) |

**Transporters** (`Craft::CanStartTransportingTo`,
`Craft::TransporterSimulate`, `BoardingParty`, `RTS_CFG.h`):

- Starting needs more than 9 crew aboard, a target with crew, range of 500
  (`TRANSPORTER_RANGE`; built-in 300) beyond both ships' radii, and for
  an enemy its shields below 0.01; for a friend, room for more crew.
- Every `TRANSPORTER_DELAY` (1 s) the transporter checks again: target
  gone, out of range or already busy stops it (the order logic then moves
  closer); an enemy whose shields are back up stops it; a friend that is
  full stops it.
- It then sends a party of `TRANSPORTER_MAX` (5) crew, removed from the
  ship as the party leaves (`BoardingParty` constructor, `RemoveCrew`).
  The party lands after `TRANSPORTER_ACTION_DELAY` (1 s) on an enemy, at
  once on a friend; the transporter sound plays on both ships.
- While a party flies to an enemy the sender's shields are 0 and its
  shield generator is off (a `Disable` effect, type 3). The game gates
  this on a class flag whose ODF key is not identified; the sim always
  applies it.
- It stops when another party would take the ship below its race's red
  crew status: (crew - 5) / full crew < `crewRedStatus`.
- Landing: a party on a friend joins its crew (up to full). On an enemy it
  counts as size x attacker strength / (defender strength x 1.5)
  defenders, strength being the race's `boardingStrength` times the
  ship's `boardingPartyStrength` (assault ships 5). If that is all the
  defenders, the ship changes sides and the survivors (converted back)
  crew it; otherwise that many defenders die. Parties landing on a ship
  already taken join its crew.

- When a party acts on an enemy, its team sees the ship for 5 s
  (`BoardingParty::Act` creates `TimedGiveVision(target, team, 5)`).
- Target-side checks in `CanStartTransportingTo`: the target must not be
  a Manheim clone (`ManheimEffect::CloneShip` sets the flag; also checked
  by `CanAttack`) and must not be recycling at a shipyard (the craft's
  recycling yard, set by `BeginRecycle`, cleared by `EndRecycle`); it
  needs at least 1 crew. Two race flags also gate it (read through the
  object's race, +0xfc): the target's race must have `canBeCommandeered`
  (Race +0x490), and to beam to another team the sender's race needs
  `canCommandeer` (+0x48f). Both default to 1; Species 8472 has both 0.
  The sim applies both. The sim applies
  the recycling check; clones do not exist yet.
- The info panel shows the crew number in the crew status colour.

**The Transport order in the original.** Craft::GetAction gives the
transport cursor only when CanStartTransportingTo (0x4c7bb0) passes, and
that includes the range. So the original takes the order only within
transporter range, and CraftProcess::Do_Timestep does nothing else for
TRANSPORT (0xd/0xe): no moving and no attack behaviour. Combat assessment
still runs, so on yellow or red alert the ship fires at enemies in reach.
The other checks:
- the sender has more than 9 crew;
- the target can hold crew (max crew 1 or more);
- an enemy's shields are below 0.01 (crew 0 is fine, and how derelicts
  are taken);
- a friend has room for more crew;
- the race flags allow it, and the target is not being recycled.

opensa2 takes the order from any distance and flies the ship in.
- **Movement.** While transporting (and on the other orders that move
  the ship themselves: repair, mend, decommission, colonise, wormhole,
  landing), the red-alert pursuit no longer steers it. Before, it held
  ships at weapon range, outside transporter reach.
- **Cursor.** The transport cursor is c_notransport when no selected
  ship could beam to the target (World.canBeamTo: CanStartTransportingTo
  without the range).

**Capture** (AiCommand 9, TRANSPORT_ATTACK; `CraftProcess::TransportAttack`
0x437e50, called at the top of `Attack`):
- The craft attacks its target as usual. Whenever `CanStartTransportingTo`
  passes (more than 9 crew, the target's shields down, in transporter
  range), it starts transporting to the target instead. While it
  transports, `Attack` returns early: no firing and no manoeuvring. The
  parties go and land as described above.
- A target that is (or has become) an ally ends it: the craft goes back
  to its previous command. In opensa2 the attack simply ends.
- `Handle_New_Command` (0x430efc) turns an attack order (AiCommand 6)
  into a capture for crafts with class ability 0x100000 (assault ships)
  when they are computer controlled or their **special weapon autonomy**
  (+0x1c; the alert is +0x18) is medium or high. So the computer players'
  assault ships always board; the player's only with that setting on.
- This holds for attacks the craft orders itself too: `Stop` sends an
  idle craft on red alert with a target, or one going to help, an attack
  order. Without an ordered target `TransportAttack` boards the current
  one, on medium autonomy only with more than half its crew (0x437edc).
- **Other attackers.** While a transport to an enemy runs, the target
  carries the bit of the boarders' team (not its allies') in Craft +0x100
  (StartTransport 0x4c7adf, TransporterPreSimulate 0x4c7d32; StopTransport
  clears it). `Fire_At_Regular` (0x43af75) does not fire at such a target,
  ordered or not. `Assess` (0x42e281) leaves it out of the best targets
  and `Valid_Target` (0x43a389) refuses it except for a capture (command
  9, 0x437bb6), so ships on their own take another. Special weapons used
  on their own skip it (0x438809) unless they have
  `ignoreValidAsTarget = 1`: holding beams, commandos, tech assimilation.
- `AITransporter` (0x438260) could let a computer player's other crafts
  board an enemy below a quarter of its crew, but its switch (AI_Team
  +0xc) is 0 from the constructor on and nothing sets it. Its other half
  (+0xb, on) crews friends below `crewRedStatus`; not done in opensa2.

## Formations

`AI/formations/*.frm` (Column, AssaultWall) hold a `formationSpec` table:
`rank, x, y, z, P0..P6` per slot: the order ships fill slots in, the
offset in units of `FORMATION_SPACING` (100, `RTS_CFG.h`) with x right,
y up, z forward, and the ship classes (`shipType` letters, `?` for any)
the slot prefers, best first. The game also has X, cross and sheet
formations built into its code (`XFormation`, `CrossFormation`,
`SheetFormation`); the shapes here are made up in the same spirit.

Slots are filled in rank order, each by the free ship whose class comes
first in the slot's preferences. A group move then follows the game's
`FormationManager` (form up, then go):

1. Form up: every ship goes to its slot around the leader (the first
   slot) where the leader is; after 15 s the group goes anyway.
2. Travel: the leader heads for the target at the slowest member's speed
   (`FORMATION_LEADER_SLOWDOWN`); the others keep their slots relative to
   it, allowed 1.2x that speed to catch up.
3. Arrival: the others take their slots around the target; the group
   ends. Any new order to a member takes it out; the group ends without
   its leader.

At warp there is no keeping formation: ships go straight to their slots.
The 15 s, 60 (in-slot distance) and 1.2x are guesses.

## Attack patterns

`SET_ATTACK_MODE` (formations menu: `fclover`, `fcircle`, `farrow` with
`param` 11, 10, 1) picks how a ship moves while its target is in range.
The game's `CraftProcess::Dogfight` switches over seven modes to its
routines (`Stand_Still_And_Shoot`, `Circle_Static_Target`,
`Clover_Leaf_Attack_Pattern`, `Flyby_Static_Target`, ...); how the button
parameters map onto those modes is not traced yet, so the buttons are
matched by name:

| Mode | Movement | Source |
|---|---|---|
| direct (default) | closes to 0.8x weapon range, stops and fires | sim's earlier behaviour |
| circle | orbits at 0.6x weapon range (at least 200) in 45-degree steps | 200 and pi/4: constants in the game's circle routine |
| cloverleaf | out to 1.1x weapon range, a quarter turn on each time, back past the target within 50 in between | 1.1 and 50: constants in the game's cloverleaf routine |
| flyby | runs through to 0.8x weapon range beyond the target, then back | 0.8: constant in the game's flyby routine |

## Control groups (Ctrl+0-9)

cOverViewImp keeps two cGroupMgrs of ten groups each. +0x14c holds ships
and +0x1c4 holds stations. Groups are numbered 0–9 (cGroup+8) and hold
entity handles.

- **Portraits of a group selection** (ShipIcon::Simulate 0x4f7470, the
  `infoMultiShipIcon_<n>` areas): a click selects only that ship
  (cOverViewImp::Select 0x51f600), Shift+click takes it out of the
  selection.
- **Keys** (mCheckGroupSelect 0x521110, Input.map group_select_0-9):
  - Ctrl+n binds the selection to group n (mBindGroup(n, !Shift)).
  - Ctrl+Shift+n adds the selection to group n instead.
  - n alone selects the group (mSelectGroup). Its ships are used, or its
    stations when it has no ships. Only living members are selected.
  - n again within 750 ms, or Shift+n, moves the camera
    (mFocusCameraOnShipGroup).
  - Ctrl+Minus (group_deselect) takes the selection out of every group.
- **mBindGroup** (0x520c40).
  - The first selected object picks the manager: a ship picks the ships,
    anything else the stations. It must be the user's team.
  - Replacing (ships only) empties group n first.
  - Each selected object leaves every group of both managers. It then
    joins group n; when adding, only while the group has fewer than 16.
  - It gets the group number (Craft+0x120). The Admiral's Log hears of it
    (AddShipToFleet → CraftData::EnterFleet, "Entered Fleet n").
- **The camera** (mFocusCameraOnShipGroup 0x520fb0) goes to the living
  ship of ship group n that is nearest the group's average position.
- **Drawing.** SelectionDisplay::mDrawGroups draws the group number of a
  selected craft ("%d"). The text is (0.8, 0.7, 0.2), on a blue-tinted
  square, beside its selection display.
- **opensa2.** src/tools/mapview/main.zig (groupKey, bindGroup, selectGroup,
  focusGroup, clearFromGroups).
  - In the viewer (not a game) the digits keep their build and
    special-weapon shortcuts.
  - The Admiral's Log's Fleets Involved column and "Entered Fleet" lines
    now fill in.

## Hotkeys (Input.map)

The install's `Input.map` binds keys to named actions: blocks of
`+ keyboard <key>` (held) and `- keyboard <key>` (not held) lines.
"Grey" keys are the cursor block; plain Home, End, PageUp, PageDown and
the arrows are the keypad. These actions are palette commands:
- **Orders and settings:** each command ODF's hotkey name in
  allcommands.odf `commandHotkeys`.
- **Build:** `bc_<odf>` for each item.
- **Special weapons:** `wc_<weapon odf>`.
- **Palette menus:** `toggle_build`, `toggle_orders`, `toggle_AI`,
  `toggle_formations` and `toggle_trade`.

Several actions can share a key. For instance, R is recrew and repair,
and P is rally and patrol; the one the selection has applies.

opensa2:
- **Loading.** Mapview reads the bindings with one key besides
  Ctrl/Shift/Alt.
- **Dispatch.** On a key press in a game, it tries the actions bound to
  that key in file order. The first one that is a usable button on any
  page of the selection's palette is pressed as if clicked.
- **Menu keys.** A menu's key on its open page goes back to the root
  row.
- **Other actions it handles:** objectives (Alt+O), reset_view (Ctrl+V),
  select_all (Ctrl+A) and toggle_tactical (Caps Lock).
- **Next-craft picks** (cOverViewImp, bound in Init 0x51e7f0 and handled
  at 0x525985):
  - `select_next_ship` ([) → SelectNextShip 0x5201c0: any craft of the
    player's.
  - `select_next_combat_ship` (]), `select_next_non_combat_ship` (,) and
    `select_next_construction_ship` (.) → SelectNextIdleShip 0x5205f0
    with eIdleShipTypes 0, 1 and 3. The Idle button (0x4ff0b0) uses type 4
    (any) and then points the camera at the craft
    (SetInterestEntity); the keys only select (Select does not move
    the camera).
  - `select_next_trade_station` (/) → SelectNextTradeStation 0x520580.
  - `focus_next_selected` (\\) → the camera to the next selected unit.

  SelectNextIdleShip walks Craft::craftList for the player's team
  (skipping brecycle). A craft counts when its GetCurrentCommand is none
  (or command 3), filtered per type: 0 combat, 1 non-combat
  (IsNonCombat, vt+0xd4), 3 non-combat with Entity flag 0x40 (a
  construction rig), 4 any. It starts after the craft it picked last for that type (kept at
  overview +0x24..+0x34), wraps to the first, and else re-picks the last.
  opensa2 keeps the last pick per kind. It counts only crafts that can
  move, as idle = no move, attack, job, duty or mining; a construction
  craft is one with build items. Only the Idle button moves the camera.
- **Targeted root commands.** harvest.odf (MINE, source `miner`, dest
  `has_resource`), colonize.odf (COLONIZE, `colony_ship` on a `planet`)
  and capture.odf (TRANSPORT_ATTACK, `assault` on `has_crew`, menu
  "normal") have no orders-menu entry, so they sit on the root row, each
  needing a target. opensa2 shows Harvest for miners and Colonize for
  colony ships (target cursors c_mining/c_nomining and
  c_colonize/c_nocolonize). Capture shows for assault ships (the ODF's
  `assault = 1`, class ability 0x100000), with c_capture/c_nocapture on
  enemy ships with crew (see Capture below). The colony
  pod is the colony ship's weapon1, so it no longer shows as a special
  weapon button.
- **Priority repair** (superRepair.odf, button b_superRepair, orders menu,
  hotkey `priorityRepair` Shift+R; GET_SUPER_REPAIR, AiCommand 0x35):
  - The ship goes for repairs like Repair.
  - The game's tooltip says it ignores all further orders until
    repaired. CraftProcess::IAmBusy is true for command 0x35, and
    Craft::AreSuperRepairing (0x4c9ab0) / GetIsActive test for it.
  - Where the original drops the other orders was not traced. In
    opensa2 the sim refuses them (World.orderLocked, also Stop) until the
    repair trip ends.
- **Camera keys** (cOverViewImp Init 0x51ea7a binds them; the field
  holding each control is the one stored after the next name is pushed):
  - `zoom_factor_minus`/`plus` (Ctrl+Grey Down/Up), held:
    mCheckCameraZoom (0x5247b0) passes 0.5 x frame time (x +1 out, -1
    in) plus the wheel to the camera's Zoom. ParabolicCamera::Zoom
    multiplies the height by 1 + amount (OVERVIEW_MIN/MAX_HEIGHT);
    TacticalCamera::Zoom multiplies its zoom by e^(1.5 x amount), within
    1..20.
  - `camera_rotate_minus`/`plus` (Ctrl+Grey Left/Right), held: Zoom's
    first argument gets them too, but neither camera reads it. They act in
    mCheckCameraPan, only in the tactical view (View_Record 1) with Ctrl
    held: +-0.15 x the keyboard scroll rate on the sideways scroll.
    TacticalCamera::Scroll turns that into a turn about the target (x 25
    x frame time x CINEMATIC_ROTATION_COEFFECIENT). Which way is plus is a
    guess.
  - `center_player` (Grey Home): the camera's interest to the map path
    `Camera_<user team>`. With Alt held in the path editor it adds a path
    point instead (not done).
  - `zoom_factor_reset` and `camera_rotate_reset` are in the controls
    table but nothing reads them.
  - `grid_toggle` (Alt+G): GridRenderState for the current view steps
    0 → 1 → 2 → 0 (0x525b1d). Mode 0 draws the map grid; mode 1 also
    draws mDrawPosts (a height post under every visible object); mode 2
    draws neither. Without mode 1, only the object under the mouse gets a
    post. The start modes are cfgSTRATEGIC_GRID_RENDER (overhead) and
    cfgTACTICAL_GRID_RENDER (tactical), from RTS_CFG.h.
- **Developer keys.** The `-Ddebug` overlay toggles moved to Ctrl+Shift.
  The quick save and load moved to Ctrl+Shift+F5 and Ctrl+Shift+F9. F11
  is fullscreen only outside a mission, where the F keys build things.

## Transport button and shields (Craft::StartTransport 0x4c7a90, StopTransport 0x4c7b30, TransporterSimulate 0x4c7d40)

- **Button.** StartTransport sets Craft +0x1be (transporting);
  Craft::GetIsActive shows the transport command active while it is set.
  Pressing it again calls StopTransport; it also clears when the target
  is gone, out of range, or (a friend) full.
- **Shields.** With `disableShieldsOnTransport` (CraftClass +0x1f4,
  default on) every party drops the transporter's shields (a Disable of
  type 3: shields dropped), for TRANSPORTER_ACTION_DELAY when the target
  is an enemy. Parties go every TRANSPORTER_DELAY, so the shields stay
  down while it transports.
- **Target.** An enemy target whose shields are down gets its
  shieldDelay again with each party, so they stay down too.

## Pitch when changing height (cSmoothControl)

- ServoDirection (0x4bc710) splits a direction into ServoYaw (atan2(x,
  z)) and ServoPitch (atan2(y, horizontal length); stored negated at
  +0x8c); mSimulate (0x4bcc10) turns the ship towards them with the
  trekPhysicsFile's rates: `pitchOmega`, `pitchAlpha`, and
  `pitchOmegaFractionAtRest` / `pitchAlphaFractionAtRest` when not
  moving; `pitchDefault` / `pitchDefaultSpeed` when there is no pitch to
  servo to (SmoothParameterSet::Load 0x4a93f6, +0x14..+0x34).
- opensa2 (World.updatePitch): towards atan2(height to go, horizontal
  distance, at least the ship's speed), at most 45 degrees (an
  assumption), at pitchOmega (else turnOmega), back to pitchDefault;
  mapview tilts the model by it.

## Several production facilities at once (opensa2 addition)

Not in the original: with several of the player's finished production
facilities of one type selected, the build menu and the rally point
work for all of them (mapview yardGroup). The rally point is set on
each; a build goes into the queue that finishes soonest (the build times
waiting, less the progress on the current item), and nothing happens
when every queue is full. Cancel and recrew stay single-selection.
