# Station placement

## The placement grid

Station_Placement (g_station_placement 0x738a60) is a byte grid of
STATION_PLACEMENT_GRID_SIZE cells over the terrain. Block_Placement
(0x494c10) marks the cells a rectangle covers. Path_Planner::Add_Rectangle
(0x40c7e0) and Add_Circle (0x40cb00) call it when their block margin
argument is above 0: a square that far around the object. That gives:

- stations and other buildings (CraftClass::AddToPathPlanners 0x4c0e40):
  their footprint (below) grown by their `footprintBuffer`;
- planets (Planet::InitializeGeometry 0x4b4e20): 1.1 times a radius;
- asteroid fields: `fieldRadius`;
- nebulae with `addToPathPlanner`: `effectRadius` (Nebula::InitializeGeometry);
- scrap-class objects such as the resource moons: their bounding size;
- black holes: nothing.

## Can a station go here?

GameObjectClass/CraftClass::CanPlaceHere (0x4cd950, 0x4c01b0) call
Is_Clear_For_Placement (0x494de0) with the footprint and `footprintBuffer`:
the footprint is the model's box at the point plus the ODF's `westBuffer`,
`eastBuffer`, `southBuffer` and `northBuffer` (CraftClass +0x21c, +0x218,
+0x224, +0x220; GetFootprint 0x4c0240). Grown by `footprintBuffer`, it must
stay MAP_EDGE_BUFFER inside the map and cover no blocked cell; it is then
also tested against objects in range.

## What the player sees

PlaceholderFeature (0x473810; sprites from gui_map.spr, additive):
RenderFootprints (0x473930) draws every blocked cell that is not fogged
with the `footprint` sprite, and the station's footprint with
`valid_build` or `invalid_build` (`planet_build` for planet bases).

While placing, cOverViewImp::Simulate (0x51ee90) gives the
PlaceholderFeature the item's class, the build position
(GetRealBuildPosition) and the construction ship's colour every frame,
so the station shows at the spot the same way as a chosen build site
(below): the footprint alone says whether it may go there.

## After the click: the build site

Construction ships are ConstructionRig craft. ConstructionRig::Render
(0x4af9b0) draws, for the user's own team while the next item is not yet
being built, PlaceholderFeature::sRenderInternal (0x473aa0) with the item's
class, the construction matrix (the chosen site) and the team colour: the
station's model as a PlaceHolderInstance, lit normally with the team colour
on its team-coloured parts, at half opacity (ComputeFadeOut 0x473c30: 0.5,
or half the distance fade), and a height post under it.

## opensa2

sim/placement.zig builds the grid (World.placementGrid) and tests
footprints (World.canPlace); object types carry their model box
(Sizes.size) and the buffers. mapview draws the explored blocked cells
near the camera and the footprint while a station is being placed, and
ignores clicks on blocked spots; chosen sites show the station half
see-through in the team colour until building starts (drawBuildSites). Not yet: the test against objects in
range (ships), and the grid's own
STATION_PLACEMENT_GRID_SIZE / MAP_EDGE_BUFFER from RTS_CFG (stock values
are used).

## Planet bases (orbital stations)

`classLabel = "p_mining"` makes a PlanetMiningBaseClass. The player
places it on the planet itself:

- mClickedOnAPlanet / CanPlaceHere (0x4aa0e0, 0x4a9cf0): craft within a
  300 box around the click; the first planet whose bounding radius + 85
  reaches the click (2D). CanPlaceHere needs the planet's resource class
  to allow it (metal) and no orbital station on it
  (ResourceInterface::GetOrbitalStation); the grid is not consulted.
  CanStillPlaceHere (0x4aa0a0) repeats the station check for the job.
- GetRealBuildPosition (0x4a9e10; args: point, out, builder): the click
  only picks the planet. The angle is from the planet's centre to the
  construction ship (its third argument; GetOrbitalOmega 0x4b6f70:
  atan2(dx, dz)), and the base goes bounding radius + 75 from the centre
  at that angle (GetOrbitalPosition 0x4b6f90), at the planet's height.
  cOverViewImp::Simulate (0x51ee90) calls it every frame with the mouse
  point and the selected construction ship and hands the result to the
  PlaceholderFeature, so the footprint and ghost sit at that fixed spot
  while the mouse is anywhere over the planet.
- OnFinalBuild (0x4b72e0) registers the base with the planet.
- PlanetMiningBase::Simulate (0x4b7090): angle += 2 pi / `orbitTime` x dt
  (class default 45 s; the ODF sets its own), facing along the angle
  (Build_Yaw_Matrix), position recomputed on the orbit.

opensa2: `ObjectType.planet_base`/`orbit_time`, `World.planetBaseSite`,
`Entity.orbit` / `Job.orbit` (save version 7), `World.updateOrbits`
(complete bases only: the original skips the orbit while a counter at
+0x258 is above 0, assumed to be construction). mapview places the
footprint and ghost at the orbit point; the AI clicks on the nearest
free metal planet.

## Known differences

- The build-site placeholder's colour does not match the original yet
  (playtest). sRenderInternal copies the given colour into Storm3D
  +0x34 before rendering; what that engine field does to the model's
  lighting is not worked out. We draw the normal lit model with the team
  colour on team-coloured parts at half opacity.

## Mining and extraction beams

Freighters' mining beams and orbital processing facilities' extraction
beams are both weapons whose ordnance has classLabel `minebm`
(MiningBeam). MiningBeam::Submit (0x57d1e0) draws the ordnance's
`shotGeometry` model from the weapon's hardpoint toward the target,
scaled (`radiusScale`, `radiusScale`, length / `lengthScale`; MiningBeam
ctor 0x57d000 reads lengthScale to +0x160 and radiusScale to +0x164),
pointed with BuildDirectionalMatrix. Simulate ends the beam at the
target's bounding sphere.

opensa2: `ObjectType.mine_beam` (`MineBeam`), `Entity.extracting`
(set by `World.updateOrbitals`), mapview `drawMineBeam`, drawn additive
for as long as the object mines, in the beam's rhythm: a beam every
`shotDelay` seconds (the weapon's) lasting the ordnance's `lifeSpan`,
so mostly on and briefly off.

## One freighter per moon

CraftProcess::DoMining (0x435b60): at the moon, a freighter whose moon
has another miner (ResourceInterface::GetMiner, +0xc) circles it 15
further out and waits. Otherwise it circles at mining range, fires its
mining weapon and becomes the moon's miner (SetMiner; SetMiner(0) when
the weapon does not fire). opensa2: `Entity.miner` (moons),
`Entity.mine_waiting`, `World.activeMiner`; the claim lapses when the
miner stops mining (full, ordered away, destroyed). `cfgFREIGHTERS_PER_MOON`
is for choosing moons (GetClosestSafeResource) and not used yet.

## A mining station's free freighter

MiningStation::OnFinalBuild (0x4b45d0) calls BuildFreighter (0x4b4500):
unless the class's `freighterName` is "Unknown", it constructs that
freighter at the station's docking matrix for the station's team,
registers it with the mission, puts it in the dock's queue and gives it
AiCommand 10 with the station; the station's crew drops by the
freighter's crew. Only on finishing construction: map-placed stations
get none. opensa2: `ObjectType.freighter_name`, `World.freeFreighter`
(the freighter goes to the nearest moon of its kind and docks at this
station); `loadMap` now links the type table so missions can make it.

The beam model (Wmbeam.SOD and wOrbitalBeam.SOD) runs along +z from its
origin, about `lengthScale` long, so the frame's z axis points at the
target; it is drawn in both the solid and the additive pass.

## Mining rates

MiningBeam::Simulate calls MineResources (0x57d4c0) every frame of a
beam's life, so resources come in only while the beam is on (lifeSpan of
every shotDelay). The multiplier is the miner's race `miningRateModifier`
(Race +0x488, default 1), times EASY_ / HARD_MINING_MODIFIER for the
player's team in single player. ResourceInterface::MineResource
(0x4d65f0, resource class: +0x10 `miningRate`, +0x18 `trickleAmount`,
+0x1c `trickleMiningRateFraction` x miningRate):

- nothing when nothing is left (unless infinite);
- above trickleAmount: miningRate x multiplier x dt, at most the hold's
  space and what is left, taken off;
- at or below trickleAmount: the amount stays at trickleAmount, and the
  trickle rate x multiplier x dt comes in.

Freighters pass their hold's space; a PlanetMiningBase passes its
class's `miningMultiplier` (PlanetMiningBaseClass +0x454, e.g. 0.5) into
the multiplier and no space limit, and its metal goes to the team
(Team::AddMetal). opensa2 used to give orbital stations (1 +
miningMultiplier) continuously, three times too fast for 0.5.

