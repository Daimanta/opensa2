# Camera

The game has two play cameras (`gParabolicCamera`, `gTacticalCamera`) and
the cutscene camera (`ShotDirector`).

## Overhead camera (ParabolicCamera)

- The camera rides a parabola over its interest point: with height `h` and
  focus `p` (`OVERVIEW_PARABOLA_FOCUS`, 200) it sits `sqrt(p * h)` back
  horizontally and `h` up, looking at the point (`mUpdateMatrix`:
  `sqrt(h * p)`, then `atan2(h, sqrt(h * p))` for the pitch). Zooming
  therefore also tilts and pulls the view: close in it is low and
  shallow (h 10: about 13 degrees), far out almost top-down (h 2200:
  about 73 degrees).
- `Zoom(a, amount)` multiplies the height by `1 + amount`, clamped to
  `OVERVIEW_MIN_HEIGHT`..`OVERVIEW_MAX_HEIGHT` (10..2200); it starts at
  `OVERVIEW_INIT_HEIGHT` (1000). In another game mode (`GameSetup` mode 2)
  it adds `amount * 1000` instead.
- The wheel (`cOverViewImp::mCheckCameraZoom`) gives `delta * -0.001` per
  event: one notch (120) is -0.12, i.e. the height times 0.88 (in) or
  1.12 (out). Zoom keys add 0.5 per second.
- The heading (+0x58) is only set by the constructor, `ResetToDefault`
  (both `OVERVIEW_INIT_ROTATION`, 0) and `Load`: the overhead camera never
  turns in play. `Pan` moves the interest point, scaled by the height.
- `RTS_CFG.h` also has `ZOOM_SCROLL_COEFFICIENT` (zooming by dragging with
  both buttons) and `ROTATION_SCROLL_COEFFICIENT`.

## Scrolling

`cOverViewImp::mCheckCameraPan(mouse x, y, dt)`:

- Mouse within `SCROLL_BORDER_WIDTH` pixels of a screen edge: a push of
  (band depth reached) / width toward that edge, times the player's mouse
  scroll rate (default 1). Arrow keys: the keyboard rate (default 2) x 0.5.
- A shared speed starts at `INITIAL_SCROLL_SPEED` (1) when scrolling
  begins, is capped at `MAX_SCROLL_SPEED` (2) and grows by 1 per second
  while scrolling.
- `Pan(push x SCROLL_ACCELERATION x speed x dt)`; `ParabolicCamera::Pan`
  scales it by `SCROLL_COEFFICIENT / (|OVERVIEW_INIT_HEIGHT - h| +
  OVERVIEW_INIT_HEIGHT)` and moves the interest point along the camera's
  axes, clamped to the map. With the shipped values that is about 270
  units/s at the start height, rising to 540.
- Right-dragging scrolls too (`cOverViewImp::mMouseRightDrag`): the mouse
  movement in screen pixels (`cfgSCREEN_WIDTH/HEIGHT` / 65536 per input
  unit) x 2 x `FASTSCROLL_COEFFICIENT` (0.005) goes into `Pan` (x as is,
  y negated): the camera moves with the drag, about 0.9 units per pixel
  at the start height.

Mapview: edge, arrow-key and right-drag scrolling as above in games (the
arrow keys switch maps only in the viewer).

## Tactical camera

`TacticalCamera` orbits its interest at `zoom * 100` units with a heading
and pitch of its own; `Zoom` multiplies `zoom` by `exp(1.5 * amount)`,
clamped to 1..20, starting at `cfg_DEFAULT_TACTICAL_ZOOM` (10).

## opensa2

Mapview uses the overhead camera in games (skirmish, and campaign missions,
where it starts over the player's first unit): the
camera's distance and pitch follow the height every frame, the wheel
changes the height as above, and the heading stays fixed. The
map viewer (no start position) keeps the free orbit camera.

## Grid

`cfgSTRATEGIC_GRID_RENDER` (0: grid only, 1: grid and height bars, 2:
none) and `cfgTACTICAL_GRID_RENDER` choose what is drawn per camera;
`Terrain_Geometry::DrawGrid` draws it and `GridRenderState` switches it.

- It covers the map's bounds: the BZN header's two vec3 values after the
  file names (a2_fed02: (0, -1250, 0) to (14000, 2500, 8000)), and stops
  at the map's edge (playtest screenshot).
- Its lines are `ST3D_Colour_Dark_Orange` (0.149, 0.128, 0); on screen
  they look brighter (screenshot), so mapview keeps the hue at about
  (0.42, 0.36, 0).
- Square size 100 (`RTS_CFG.h`: 25 is "1/4 grid square size"); checked
  against the screenshot only roughly.

## After a cutscene (PresetView::PushCamera / PopCamera)

- **Save and restore.** The Cineractive constructor (0x64b630) pushes
  the player's camera (PresetView::PushCamera 0x53ec60). Its destructor,
  run by CineractiveEnd (0x64b5d0) whether the shot finished or was
  skipped, pops it again (PopCamera 0x53eca0).
- **Result.** After every cutscene the player gets the view they had
  before it. At mission start that is the standard overhead view.
- **opensa2.** mapview saves the orbit camera and overhead-view state
  when a cineractive starts and restores them when it ends.

## Fog of war (Scanner, Fog, Shroud)

- **Grids.** Scanner::InitializeGrids(128) (0x493e50) builds the grids.
  Each is a 128-cell grid over the terrain's larger side, with one u32
  team bitmask per cell.
  - Fog: cells some team's scanners cover now. It is cleared and
    rescanned every g_updateTime, 1 s.
  - Shroud: cells ever covered.
  - Cloak_Fog: cells that reveal cloaked ships.
- **Cell coordinates.** x = (pos.x − terrain min x) / cell; y = (terrain
  max z − pos.z) / cell.
- **Scanners.** Every game object has a scanner with the range set from
  `rangeScan`. ScanCircle (0x493250) sets 1 << team in every cell of
  that circle.
- **Visibility.** Scanner::Set_All_Entities_Visibility (0x493860) gives
  each object a mask:
  - It is the mask of the cell under it; an object wider than two cells
    takes the cells under its bounding sphere.
  - It is ANDed with the nebula-aware mask in hiding nebulae, and with
    Cloak_Fog when cloaked.
  - The object's own team is ORed in, and the mask is 0 off the map.
  - ODF `hidden` objects are skipped.
  - The fog grid is used when the game setup has fog, else the shroud
    grid; with neither, everything is visible.
- **Shared sight.** GetTeamsVisibleToUser returns the user team's mask
  (Team +0x24). Team::SimulateAll (0x495a40) rebuilds every team's mask
  each step from the current relations: a team counts when the lower of
  the two relations is 2 (allied), or through GiveView (giveViewRef).
  Alliances a mission script makes therefore share sight at once; fed01
  allies team 8 for its intro. (Team::SetRelation itself only stores the
  relation, and Compute_Teams_Visible_To 0x497100 does the same work.)
- **Ghosts.** Ghost::MakeMeSomeGhosties (0x472db0) leaves a ghost
  where an object that is not a craft goes out of sight. Stations,
  planets, nebulae and the like stay on screen as last seen; ships just
  vanish.
- **Radar.** RadarComponent::UpdateScanGridSprite (0x4e96c0) builds two
  128×128 layers. Cells in sight are clear. Others copy the texels of
  the HUD sprites minimapFogSprite (`map_fog`, material "fog": 0.3 is its
  transparency, so 70% opaque; constructor 0x6445c0) and
  minimapShroudSprite (`map_shroud`, material "alpha"), from the fog and
  shroud grids.
- **In the main view.** Terrain_Geometry::Render (0x593200) stretches the
  radar's `fogTexture` and `shroudTexture` over the map as a plane at the
  grid's height, up to the map's edge. The order is sky, grid, fog
  (material "fog"), shroud (material "alphathreshold", opaque), without
  depth test or writes; all objects are drawn after it. Only with
  View_Record 0 (the overhead view). With View_Record 1 a `Shroud` object
  is drawn instead if the player's profile asks for it (+0x45); opensa2
  does not draw that one.
- **CanUserSee.** GameObject::CanUserSee (0x4d5060) draws an object
  when its visibility mask meets the teams visible to the user. The
  exceptions are a profile debug switch, replay mode and ODF `hidden`,
  and cutscenes.
  - The Cineractive constructor (0x64b630) sets View_Record to 2. In
    that mode CanUserSee shows every object except a fully cloaked one
    (its cloak device, GameObject+0x108, in state 2). So there is no fog
    of war in cutscenes.
  - Scanner::FullSweep skips the shroud scan while View_Record is 2,
    so a cutscene explores nothing.
- **Distance culling.** GameObjectInstance::DistanceCull (0x4d5bb0)
  hides objects far from the camera. This is what limits cutscenes.
  - The distance is cfgOBJECT_CULLING_DISTANCE (0x6fcac0). ART_CFG.h
    sets it to 2800. SetObjectCullingDistance changes it, and
    RestoreObjectCullingDistance puts the default back. fed01 uses 2000
    during its intro.
  - Height counts a quarter when measuring the distance to the camera.
  - Craft instances (ships, stations, planets: IsCraftInstance) wider
    than 200 get radius × distance × 0.01 instead.
  - ComputeFadeOut (0x4d5a20) fades an object over the last stretch,
    from cfgFADE_OUT_START_FRACTION (0.9) of the distance.
  - In normal play (View_Record 0), instances flagged
    dontRenderInStrategicView skip the test.
  - Recordings of fed01 agree. Near the gas giant only the giant shows.
    The nebulae, the asteroid field and the sun beyond 2000 don't.
- **Cutscenes in opensa2.** opensa2 shows everything but cloaked ships
  during a cineractive, and culls by distance as above (models pop out;
  sprites fade). It applies the culling only in cutscenes so far. It
  tracks sight but explores nothing and keeps no new ghosts.
- **ClearShroud.** It zeroes the shroud grid, so the map is unexplored
  again. (fed01 does not call it: a trace of its intro, skipped or
  played out, shows no ClearShroud.)
- **Before the first tick.** Program::GameProcess runs the script before
  the world, so the opening cineractive has started before any scan
  explores. opensa2 explores nothing (minimap or ghosts) until a
  mission's first tick. Before that, fed01's Enterprise group still
  stands at its intro spot (about 260, 6650, far from the base), and
  the first frames explored around it.
- **opensa2.** The sim's own-team `seen_own` masks decide ships.
  - Sight is shared with the teams allied with team 1 at the time.
  - mapview remembers objects other than ships once seen (ghosts), using
    the minimap grid so that seeing any part of a planet counts.
  - It hides everything else, including unexplored nebulae, from the 3D
    view and from picking.
  - The minimap layers are resampled from the two sprites; the fog is
    70% opaque.
