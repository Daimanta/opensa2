# Warp

## Who may warp

cCraftControl::TryWarp (0x4caf80) sets the controller's warp request
(+0x10) only when its warp speed (+0xc) exceeds its impulse speed (+0x8),
g_allowWarp is set (script AllowWarp) and GameSetup::isAllowWarpSpeed.

## mPreWarpCheck (cHoverCraftControlBase, 0x4b3b30)

Run every frame by mWarpCheck (0x4b3ce0); the result is kept in +0x2c and a
false result drops a ship out of warp (warp_speed_out.wav). It is false
when any of these hold:

- the warp request flag is clear, or the warp state (+0x20) is 3 (leaving);
- the impulse speed is not below the speed limit (+0x1c) or the warp speed;
- the engines subsystem (craft+0x1e0, entry +0x30) is not operational or
  below 0.6 of its hit points;
- the ship is within a planet's (Planet::s_pPlanetList) or black hole's
  (BlackHole::blackholeList) GetWarpSuppressionRadius plus its own
  bounding-sphere radius (squared 3D distance, <=).

Warp-suppression radii: PlanetClass 0x4a9920 (model radius times
cfgPLANET_DEWARP_RADIUS_MULTIPLIER), BlackHoleClass 0x49d470 (model radius
times cfgBLACKHOLE_DEWARP_RADIUS_MULTIPLIER); other classes have none.

## Nebula speed limits

cHoverCraftControlBase::Simulate (0x4b3910) resets after each frame the
speed coefficient (+0x18) to 1 and the speed limit (+0x1c) to the larger of
impulse and warp speed. NebulaClass::EffectAction (0x49e4d0), for each
nebula a craft is in, then lowers them from the nebula's keys
(NebulaClass ctor 0x49dd90; defaults in brackets):

- `craft_max_speed_fraction` (+0x254, [0]): when > 0, the limit becomes
  impulse x fraction (if lower and >= 0), and the coefficient the fraction
  (if lower);
- otherwise `craft_speed_coefficient` (+0x24c, [0.5]) lowers the
  coefficient and `craft_speed_limit` (+0x250, [-1]) the limit when it is
  >= 0 and lower.

mWarpCheck caps both impulse and warp speed at the limit. A limit below
impulse speed also fails mPreWarpCheck, so nebulae with a speed fraction
(stock: Metreon Gas 0.7, Mutara 0.4, Fluidic 0.5) stop warp; the others
(limit -1) do not.

## opensa2

World.warpSuppressed implements the check (2D distances); the nebula limit
is Entity.nebula_speed_limit, applied to the ship's speed. The coefficient
is not used yet. The multipliers come from RTS_CFG.h through World.dewarp
(mapview sets them before the map loads); black holes without model size
data use their GravityRadius.

## Path planning (opensa2)

nav.Grid follows the original planner below: two cost maps (impulse and
warp) over the map's bounds plus 500 units, 100-unit cells, filled with
`DEFAULT_TERRAIN_VALUE`, `OFF_MAP_PATHING_COST` outside the bounds (less
the 100-unit margin ships are kept within) and each object's footprints
(nav.stampsFor) in map order. Later footprints overwrite earlier ones,
except that impassable cells stay impassable and off-map cells never get
cheaper (an asteroid belt reaching past the edge must not open a route
off the map). The values come from RTS_CFG.h (nav.PathConfig, read by
mapview).

A* uses the warp map when the mover may warp; a step costs its length times
the mean of the two cells' costs. The cell route is straightened where a
straight line over passable cells costs at most 10% more (the stepped
edges of square footprints).

Ships pass an intermediate waypoint once within their turning radius (at
most one cell), and slow down while turning so the turning circle fits the
distance left; before this they could circle a waypoint indefinitely.

Not yet modelled: wormhole links, station and derelict footprints,
`PathPlanning` (USE_PATH_PLANNING) and the quadtree's finer cells.

## The original's planner (Path_Planner)

Two quadtree planners (finest cell `HIGHEST_QUADTREE_GRID_RESOLUTION`):
g_path_planner (0x734b1c) and g_warpPathPlanner (0x734b20). Objects stamp
cost rectangles or circles into them as they are created
(Add_Rectangle 0x40c7e0, Add_Circle 0x40cb00; cost per cell, -1 =
impassable, default `DEFAULT_TERRAIN_VALUE`); the map is fully known.
CraftProcess::Move_To_Formation (0x436d00..) plans with the warp planner
when the controller's warp request (+0x10, cCraftControl::TryWarp) is set,
otherwise with the normal one (Plan_A_Path 0x40dbd0: A*, then
Cut_Corners_Of_Path and, with `PERFORM_RUBBER_BANDING`,
Full_Rubber_Banding). `USE_PATH_PLANNING` (script PathPlanning) turns it
off.

Footprints (both planners unless noted):

| Object | Shape, size | Cost |
|---|---|---|
| Planet (0x4b4e20) | square, radius x 1.1 | impassable |
| Planet, warp planner only | circle, warp-suppression radius + `cfg_WARP_INHIBITION_BUFFER` | `cfg_WARP_INHIBITION_COST` |
| Black hole (0x4a2d40) | square, `EventRadius` x `BLACKHOLE_PATHING_SAFETY_COEFFICIENT` | `BLACKHOLE_PATHING_COST` (impassable) |
| Nebula with `addToPathPlanner` (default 1; 0x4a4430) | square, `effectRadius` x `NEBULAE_PATHING_SAFETY_COEFFICIENT` | normal: the class's `pathing_cost` (default `DEFAULT_TERRAIN_VALUE`); warp: `cfg_WARP_INHIBITION_COST` |
| Asteroid field (Setup_Asteroid_Footprints 0x4a0aa0) | rectangles over the belt | `ASTEROID_BELT_PATHING_COST` (normal planner) |
| Scrap / derelict (0x4a5820) | square, bounding radius | `cfg_ALMOST_INTRAVERSIBLE` |
| Wormhole (0x4a6330) | square, + `WORMHOLE_FOOTPRINT_BUFFER` | `WORMHOLE_PATHING_COST` |
| Stations and buildings (CraftClass::AddToPathPlanners 0x4c0e40) | their footprint box | added while standing, removed when gone |
| Off the map | | `OFF_MAP_PATHING_COST` |

Wormhole pairs are linked into the A* graph (Add_Wormhole_Link 0x40c460,
from Wormhole::PostLoad / SetWormholePartner): a path can lead through a
wormhole, and Plan_A_Path hands back the wormhole to enter.

So in the warp planner a no-warp zone (and any pathing nebula) costs
four times open space (the stock values), rather than the impulse/warp
speed ratio; black holes are simply impassable there and in the normal
planner. Stock nebula `pathing_cost`s favour metaphasic nebulae (very
cheap) and avoid radioactive and Metreon (2000) and Fluidic (10000)
nebulae. Nebula_Map's "dangerous" test (damage or crew loss) is not used
for paths: only for AI random destinations (CraftProcess::
ChooseRandomLocationOnMap, Strategic_Map exploration) and queue
positions.

## Stations in the path planner

CraftClass::AddToPathPlanners (0x4c0e40; called when a construction
object gets its class, on load, and for Evolver footprints) adds the
station's footprint (model box plus west/east/south/north buffers) to
both planners with cfg_ALMOST_INTRAVERSIBLE (RTS_CFG). opensa2:
`nav.stampsFor` stamps immobile stations' footprints as rectangles
(`Stamp.half_z`); the world rebuilds the grid when the set of standing
stations changes (`stationSignature`). Derelict hulks are not stamped
(nothing found that adds them).

## Wormholes in path planning

Path_Planner keeps linked wormhole pairs in its A* graph
(Add_Wormhole_Link 0x40c460, Link_Wormhole_Pair_To_Graph 0x40f600: the
two mouths become neighbours at WORMHOLE_PATHING_COST, 500 by default;
not in the stock RTS_CFG). Plan_A_Path (0x40dbd0) hands back the
wormhole when the cheapest route uses one (Does_Path_Contain_Wormhole_Links).
The mission script's EnableWormholeTravel (0x452300) sets an AI team
flag (+0xa).

opensa2: a move order compares the direct route's cost with, for each
linked mouth, the cost to the mouth + WORMHOLE_PATHING_COST + the cost
from its partner to the goal (`World.wormholeRoute`, `nav.Grid.routeCost`);
when a wormhole wins the ship takes the wormhole trip and continues to
the goal from the exit (`Entity.after_wormhole`). One wormhole per route
(the original's graph could chain several). `World.wormhole_travel`
per team, from EnableWormholeTravel; on by default.

## Warp and wormhole visuals

- Craft::RenderInternal (0x4c86bd) sets up a WarpEffect (Init 0x59bf40)
  while Craft +0x244 is non-zero, with +0x248 and the velocity direction
  in model space; PreRenderMesh (0x59c0f0) moves the mesh's vertices
  along that direction, stretching the ship. cHoverCraftControlBase::
  mWarpCheck (0x4b3ce0) drives +0x244/+0x248 over a transition whose
  length it clamps to 0.1..3 s, and calls CreateWarpSpriteEffect /
  DestroyWarpSpriteEffect: WarpSpriteEffect::Render (0x59ca40) draws the
  "warp_sprite" sprite at the ship, 2.5 times its bounding radius.
- Wormhole::StuffCraft (0x4a6d90) queues the craft and gives it an enter
  command: it flies into the mouth before TransportCraft moves it.

opensa2: the sim flies a ship to the open mouth's centre before it
crosses. mapview (`collectMotionFx`, `motionShape`): ships stretch to
3x along their length over 0.6 s when they go to warp, stay stretched
while at warp and shrink back over 0.6 s when they come out,
with the warp_sprite flash; they shrink as they near an open mouth's
centre and grow out of the exit over 1 s. The original's vertex-level
stretch along the velocity and its exact timing curve are not copied.
